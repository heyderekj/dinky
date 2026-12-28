import SwiftUI
import Combine
import DinkyCoreShared
import UniformTypeIdentifiers
import UserNotifications
import Darwin
import AppKit
import PDFKit
import AVFoundation
import CoreMedia
import QuickLook

// MARK: - AsyncSemaphore

private actor AsyncSemaphore {
    private var count: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []
    init(limit: Int) { count = limit }
    func wait() async {
        if count > 0 { count -= 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func signal() {
        if waiters.isEmpty { count += 1 } else { waiters.removeFirst().resume() }
    }
}

/// Resumes a continuation with whichever answer comes first; later ones are refused.
private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    init(_ continuation: CheckedContinuation<T, Never>) { self.continuation = continuation }
    /// `false` when an earlier answer already won.
    @discardableResult
    func resume(_ value: T) -> Bool {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: value)
        return c != nil
    }
}

@MainActor
final class ContentViewModel: ObservableObject {
    @Published var items: [ImageItem] = []
    @Published var isProcessing = false
    @Published var phase: DropZonePhase = .idle
    @Published var pendingBatchSummary: CompressionBatchSummary?
    /// Undo UI for the batch sheet (false when opened from History).
    @Published var pendingBatchSummarySupportsUndo: Bool = true
    /// Latest completed batch snapshot for **Last Batch Summary…** (menu / shortcut); cleared with **Clear All** or when no done rows remain.
    @Published var lastBatchSummary: CompressionBatchSummary?
    /// When true, `scheduleAutoClearAfterBatch` runs after the batch summary sheet is dismissed.
    private var pendingAutoClearAfterBatchSummary = false
    @Published var undoErrorMessage: String?
    /// A short message for the bottom bar (e.g. files that were dropped but can't be compressed).
    @Published private(set) var notice: String?
    private var noticeTask: Task<Void, Never>?

    func showNotice(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }
    /// Web pages whose images are waiting to be shown, first one first.
    @Published var pagesToScan: [PageImagesRequest] = []
    /// True after the user stopped a run early; shows **Continue** to resume pending files.
    @Published var compressionInterrupted: Bool = false
    /// When manual mode is off, shows **Compress Now** after Undo from the batch sheet (undo does not auto-start a run).
    @Published var needsExplicitCompressAfterUndo: Bool = false
    private var compressionTask: Task<Void, Never>?
    /// The batch `compressionTask` belongs to, so one that was cleared can't touch the next when it winds down.
    private var currentBatch: UUID?
    private var compressionStartTime: Date = .now
    /// Work deferred by `runWhenIdle` until the current batch (if any) finishes.
    private var idleWorkQueue: [() -> Void] = []

    /// Limits parallel `URLDownloader` work when many links are dropped at once.
    private static let remoteDownloadSemaphore = AsyncSemaphore(limit: 4)

    var selectedFormat: CompressionFormat
    var prefs: DinkyPreferences

    /// Owned here (not by `ContentView`) so watching survives the main window being hidden or
    /// never shown at all — e.g. "Hide from Dock" + "Open at Login" headless launches.
    private let folderWatcher = FolderWatcher()
    private var lastWatchedPaths: [String] = []
    private var lastWatchSettings: WatchSettingsSignature?
    /// Latest routing table; ready files are routed with this, not the one from when watching started.
    private var watchRegistry: WatchPipelineRegistry?
    /// Retries while a watch folder is turned on but can't be found (drive not mounted yet).
    private var unresolvedWatchRetry: Timer?
    private var ingestLedger = WatchIngestLedger()
    private var prefsObservation: AnyCancellable?
    private var systemObservations: Set<AnyCancellable> = []

    /// Destinations Dinky is about to write, so the watcher can ignore its own results. A watch
    /// folder is usually also the output folder, and without this the result is re-ingested and
    /// recompressed, appending a suffix every pass (`shot-dinky-dinky-dinky.webp`).
    private var selfWrittenOutputs: [String: Date] = [:]
    /// Long enough that a catch-up scan on the next launch still recognises last session's output.
    private static let selfWrittenTTL: TimeInterval = 60 * 60 * 24 * 7

    func noteSelfWrittenOutput(_ url: URL) {
        selfWrittenOutputs[Self.outputKey(url)] = Date()
        scheduleSelfWrittenPersist()
    }

    private var selfWrittenPersistTask: Task<Void, Never>?

    /// Written twice per output file, so batch the pruning and the JSON write: once things go
    /// quiet for a moment, and on quit.
    private func scheduleSelfWrittenPersist() {
        guard selfWrittenPersistTask == nil else { return }
        selfWrittenPersistTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.flushSelfWrittenOutputs()
        }
    }

    func flushSelfWrittenOutputs() {
        selfWrittenPersistTask?.cancel()
        selfWrittenPersistTask = nil
        pruneSelfWrittenOutputs()
        persistSelfWrittenOutputs()
    }

    private func isSelfWrittenOutput(_ url: URL) -> Bool {
        guard let writtenAt = selfWrittenOutputs[Self.outputKey(url)] else { return false }
        return Date().timeIntervalSince(writtenAt) < Self.selfWrittenTTL
    }

    private func pruneSelfWrittenOutputs() {
        let now = Date()
        selfWrittenOutputs = selfWrittenOutputs.filter { now.timeIntervalSince($0.value) < Self.selfWrittenTTL }
        if selfWrittenOutputs.count > 500 {
            let newest = selfWrittenOutputs.sorted { $0.value > $1.value }.prefix(500)
            selfWrittenOutputs = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
    }

    private func persistSelfWrittenOutputs() {
        let raw = selfWrittenOutputs.mapValues { $0.timeIntervalSinceReferenceDate }
        prefs.selfWrittenOutputsData = (try? JSONEncoder().encode(raw)) ?? Data()
    }

    private func loadSelfWrittenOutputs() {
        guard let raw = try? JSONDecoder().decode([String: Double].self, from: prefs.selfWrittenOutputsData) else { return }
        selfWrittenOutputs = raw.mapValues { Date(timeIntervalSinceReferenceDate: $0) }
        pruneSelfWrittenOutputs()
    }

    /// Resolves the folder, not the file: symlink resolution differs for a file that doesn't exist
    /// yet (noted before writing) and one that does (seen by the watcher), e.g. `/private/tmp`.
    private static func outputKey(_ url: URL) -> String {
        let dir = url.standardizedFileURL.deletingLastPathComponent().resolvingSymlinksInPath().path
        return (dir as NSString).appendingPathComponent(url.lastPathComponent)
    }

    /// Queues media that landed in a watched folder while Dinky wasn't running — FSEvents only
    /// reports changes from the moment the stream starts, so those files would otherwise sit
    /// there forever.
    private func catchUpScanWatchedFolders(_ roots: [String]) {
        let previousScan = prefs.lastWatchCatchUpScan
        advanceCatchUpMarker()
        guard previousScan > 0 else { return }
        let cutoff = Date(timeIntervalSinceReferenceDate: previousScan)

        var pending: [URL] = []
        for root in roots {
            let rootURL = URL(fileURLWithPath: root)
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey, .addedToDirectoryDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
            ) else { continue }
            for url in entries {
                guard MediaTypeDetector.detect(url) != nil, !isSelfWrittenOutput(url) else { continue }
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                      let arrived = FolderWatcher.arrivalDate(of: url),
                      arrived > cutoff else { continue }
                pending.append(url)
            }
        }
        guard !pending.isEmpty else { return }
        watchLog.notice("Catch-up found \(pending.count, privacy: .public) file(s) that arrived while Dinky wasn't watching")
        folderWatcher.enqueue(pending)
        advanceCatchUpMarker()
    }

    /// Moves the catch-up marker to now — or to just before the oldest file still settling, so a
    /// copy in progress at quit is picked up on the next launch instead of skipped.
    private func advanceCatchUpMarker() {
        let now = Date()
        let marker = folderWatcher.oldestPendingSince.map { min(now, $0.addingTimeInterval(-60)) } ?? now
        prefs.lastWatchCatchUpScan = marker.timeIntervalSinceReferenceDate
    }

    /// Files that finished arriving in a watched folder.
    private func ingestReadyWatchFiles(_ urls: [URL]) {
        advanceCatchUpMarker()
        let now = Date()
        let backupRoot = prefs.originalsBackupDestinationURL().path
        let registry = watchRegistry ?? WatchPipelineRegistry(prefs: prefs)
        for url in urls {
            let name = url.lastPathComponent
            if isSelfWrittenOutput(url) {
                watchLog.debug("Skipped \(name, privacy: .private(mask: .hash)): Dinky's own output")
                continue
            }
            // Originals backed up into a watched folder would otherwise come straight back in.
            if WatchPaths.path(url.path, isUnder: backupRoot) {
                watchLog.info("Skipped \(name, privacy: .private(mask: .hash)): inside the originals Backup folder")
                continue
            }
            let fingerprint = FileFingerprint(url: url)
            if ingestLedger.alreadyIngested(url.path, fingerprint: fingerprint, now: now) {
                watchLog.debug("Skipped \(name, privacy: .private(mask: .hash)): already handled")
                continue
            }
            ingestLedger.record(url.path, fingerprint: fingerprint, now: now)
            route(url, through: registry)
        }
    }

    /// The global folder uses whatever the main window uses — the selected preset when it covers the
    /// file type, otherwise the sidebar settings. A preset's own folder uses that preset.
    private func route(_ url: URL, through registry: WatchPipelineRegistry) {
        let name = url.lastPathComponent
        switch registry.pipeline(for: url) {
        case .global:
            watchLog.info("Queued \(name, privacy: .private(mask: .hash)) from the global folder (active preset: \(self.activePresetID(for: url) != nil, privacy: .public))")
            addAndCompressWithActivePreset([url], fromWatchFolder: true)
        case .preset(let id):
            let preset = prefs.savedPresets.first(where: { $0.id == id })
            let media = MediaTypeDetector.detect(url)
            if let p = preset, let m = media, p.applies(to: m) {
                watchLog.info("Queued \(name, privacy: .private(mask: .hash)) from a preset folder")
                addAndCompress([url], presetID: id, fromWatchFolder: true)
            } else {
                watchLog.info("Queued \(name, privacy: .private(mask: .hash)) from a preset folder that doesn't cover this type; using the main window's settings")
                addAndCompressWithActivePreset([url], fromWatchFolder: true)
            }
        }
    }

    /// The only preferences the watcher cares about. Compared before touching the registry so
    /// unrelated preference edits don't re-resolve every security-scoped bookmark.
    private struct WatchSettingsSignature: Equatable {
        let globalEnabled: Bool
        let globalPath: String
        let globalBookmark: Data
        let presets: [String]

        init(prefs: DinkyPreferences) {
            globalEnabled = prefs.folderWatchEnabled
            globalPath = prefs.watchedFolderPath
            globalBookmark = prefs.watchedFolderBookmark
            presets = prefs.savedPresets.map {
                "\($0.id)|\($0.watchFolderEnabled)|\($0.watchFolderModeRaw)|\($0.watchFolderPath)"
            }
        }
    }

    init(prefs: DinkyPreferences) {
        self.prefs = prefs
        self.selectedFormat = prefs.defaultFormat
        loadSelfWrittenOutputs()
        folderWatcher.onReadyFiles = { [weak self] urls in self?.ingestReadyWatchFiles(urls) }
        folderWatcher.shouldIgnore = { [weak self] url in self?.isSelfWrittenOutput(url) ?? false }
        reconcileBookmarksAndUpdateFolderWatcher()
        prefsObservation = prefs.objectWillChange.sink { [weak self] _ in
            // `objectWillChange` fires before the new value is written; defer a tick so
            // `updateFolderWatcher()` reads the post-change preferences.
            DispatchQueue.main.async { self?.updateFolderWatcher() }
        }
        observeSystemEventsForWatchFolders()
    }

    /// Owned here rather than by the window so a hidden (menu-bar-only) launch reacts too. A drive
    /// or share mounting after login makes its watch folder available; after sleep FSEvents may
    /// have missed changes made by other Macs on a share, so restart and catch up.
    private func observeSystemEventsForWatchFolders() {
        let ws = NSWorkspace.shared.notificationCenter
        ws.publisher(for: NSWorkspace.didMountNotification)
            .merge(with: ws.publisher(for: NSWorkspace.didUnmountNotification))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshWatchFolders(force: true, reason: "a volume was mounted or unmounted") }
            .store(in: &systemObservations)
        ws.publisher(for: NSWorkspace.didWakeNotification)
            .delay(for: .seconds(3), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.refreshWatchFolders(force: true, reason: "woke from sleep") }
            .store(in: &systemObservations)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.refreshOnActivation() }
            .store(in: &systemObservations)
    }

    private var lastActivationRefresh: Date = .distantPast

    /// Switching to Dinky is frequent; re-resolving every folder bookmark each time isn't needed
    /// unless a watch folder is still missing. Otherwise at most every few minutes.
    private func refreshOnActivation() {
        let missing = (watchRegistry?.unresolvedCount ?? 0) > 0
        guard missing || Date().timeIntervalSince(lastActivationRefresh) > 300 else { return }
        lastActivationRefresh = Date()
        refreshWatchFolders(force: false, reason: "app became active")
    }

    private func refreshWatchFolders(force: Bool, reason: String) {
        prefs.reconcileFolderBookmarksIfNeeded()
        updateFolderWatcher(force: force, recheckUnresolved: true, reason: reason)
    }

    /// Re-anchors moved/renamed watch folders, then syncs the watcher. Kept out of
    /// `updateFolderWatcher()` because reconciling *writes* to preferences, and the
    /// preferences observer would feed those writes straight back in as another update.
    func reconcileBookmarksAndUpdateFolderWatcher() {
        prefs.reconcileFolderBookmarksIfNeeded()
        updateFolderWatcher()
    }

    /// Rebuilds the watch-folder routing table from current preferences and (re)starts FSEvents
    /// monitoring only when the resolved set of watched directories actually changed.
    ///
    /// - Parameters:
    ///   - force: Restart the stream and catch up even if nothing changed (after mount / wake).
    ///   - recheckUnresolved: Look again at folders that couldn't be found last time.
    func updateFolderWatcher(force: Bool = false, recheckUnresolved: Bool = false, reason: String = "settings changed") {
        let signature = WatchSettingsSignature(prefs: prefs)
        let hasUnresolved = (watchRegistry?.unresolvedCount ?? 0) > 0
        guard force || signature != lastWatchSettings || (recheckUnresolved && hasUnresolved) else { return }
        lastWatchSettings = signature
        let reg = WatchPipelineRegistry(prefs: prefs)
        watchRegistry = reg
        scheduleUnresolvedWatchRetry(reg.unresolvedCount > 0)
        if reg.unresolvedCount > 0 {
            watchLog.notice("\(reg.unresolvedCount, privacy: .public) watch folder(s) turned on but not available; will retry")
        }
        let paths = reg.watchedRootPaths
        guard !paths.isEmpty else {
            if !lastWatchedPaths.isEmpty {
                folderWatcher.stop()
                lastWatchedPaths = []
                watchLog.notice("Stopped watching (\(reason, privacy: .public))")
            }
            return
        }
        guard force || paths != lastWatchedPaths else { return }
        lastWatchedPaths = paths
        watchLog.notice("Starting watcher (\(reason, privacy: .public))")
        folderWatcher.start(paths: paths)
        catchUpScanWatchedFolders(paths)
    }

    private func scheduleUnresolvedWatchRetry(_ needed: Bool) {
        guard needed else {
            unresolvedWatchRetry?.invalidate()
            unresolvedWatchRetry = nil
            return
        }
        guard unresolvedWatchRetry == nil else { return }
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshWatchFolders(force: false, reason: "retrying unavailable watch folder") }
        }
        RunLoop.main.add(timer, forMode: .common)
        unresolvedWatchRetry = timer
    }

    /// Hardware video encoders are limited; parallel `AVAssetExportSession`s usually hurt throughput.
    static let concurrentVideoExportLimit: Int = {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        guard size > 1 else { return 1 }
        var buf = [CChar](repeating: 0, count: size)
        let err = sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0)
        guard err == 0 else { return 1 }
        let brand = String(cString: buf)
        if brand.contains("Pro") || brand.contains("Max") || brand.contains("Ultra") {
            return 2
        }
        return 1
    }()

    var isEmpty: Bool { items.isEmpty }

    var presentMediaTypes: Set<MediaType> {
        Set(items.map { $0.mediaType })
    }

    /// Returns the IDs of the rows it added, so a caller like the floating dropzone can follow them.
    @discardableResult
    func addAndCompress(_ urls: [URL], force: Bool = false, presetID: UUID? = nil, fromWatchFolder: Bool = false, fromDropzone: Bool = false) -> [UUID] {
        enqueue(urls, force: force, fromWatchFolder: fromWatchFolder, fromDropzone: fromDropzone) { _ in presetID }
    }

    /// Adds files using the preset selected in the main window (when it covers the file's type), read
    /// fresh from Settings — so editing that preset applies to the next drop, not just to the copy
    /// taken when it was selected.
    @discardableResult
    func addAndCompressWithActivePreset(_ urls: [URL], force: Bool = false, fromWatchFolder: Bool = false, fromDropzone: Bool = false) -> [UUID] {
        enqueue(urls, force: force, fromWatchFolder: fromWatchFolder, fromDropzone: fromDropzone) { self.activePresetID(for: $0) }
    }

    /// Queues images already downloaded from a web page. Like any downloaded link, results go to
    /// Downloads when saving "next to the original", and the temporary source is cleaned up.
    func addDownloadedImages(_ files: [URL], request: PageImagesRequest) {
        let preset = request.presetID.flatMap { id in prefs.savedPresets.first(where: { $0.id == id }) }
        let presetID = preset?.applies(to: .image) == true ? preset?.id : nil
        enqueue(files, force: request.force, fromWatchFolder: false, fromURLDownload: true) { _ in presetID }
    }

    func activePresetID(for url: URL) -> UUID? {
        ActivePresetResolver.presetID(
            activePresetID: prefs.activePresetID,
            savedPresets: prefs.savedPresets,
            mediaType: MediaTypeDetector.detect(url)
        )
    }

    /// Queues files. A file whose row is still waiting or working is ignored; one whose row already
    /// finished (done, no gain, skipped, failed) gets a fresh row so dropping it again tries again.
    /// A watch folder only retries when the file actually changed, not on a repeat event.
    @discardableResult
    private func enqueue(
        _ urls: [URL],
        force: Bool,
        fromWatchFolder: Bool,
        fromDropzone: Bool = false,
        fromURLDownload: Bool = false,
        presetFor: (URL) -> UUID?
    ) -> [UUID] {
        var seen = Set<String>()
        var replaced = Set<UUID>()
        var newURLs: [URL] = []
        // One pass instead of a linear search per dropped file.
        let existingByPath = Dictionary(items.map { ($0.sourceURL.path, $0) }, uniquingKeysWith: { _, latest in latest })
        for url in urls {
            let p = url.path
            guard seen.insert(p).inserted else { continue }
            if let existing = existingByPath[p] {
                guard existing.status.isTerminal else { continue }
                if fromWatchFolder, existing.sourceFingerprint == FileFingerprint(url: url) { continue }
                replaced.insert(existing.id)
            }
            newURLs.append(url)
        }
        guard !newURLs.isEmpty else { return [] }
        // Not `remove(_:)`: that cleans up temp sources, and the new row reuses this file.
        if !replaced.isEmpty { items.removeAll { replaced.contains($0.id) } }
        // Smallest files first within this drop — quick wins land early, the big ones stack up at
        // the bottom. Earlier rows keep their place instead of reshuffling on every drop.
        let new = newURLs.map { url in
            let item = CompressionItem(sourceURL: url, presetID: presetFor(url))
            item.sourceFingerprint = FileFingerprint(url: url)
            return item
        }.sorted { $0.originalSize < $1.originalSize }
        if force { new.forEach { $0.forceCompress = true } }
        if fromWatchFolder { new.forEach { $0.ingestedFromWatchFolder = true } }
        if fromURLDownload { new.forEach { $0.isURLDownloadSource = true } }
        if fromDropzone { new.forEach { $0.ingestedFromDropzone = true } }
        items.append(contentsOf: new)
        classifyInBackground(new.filter { $0.mediaType == .image })
        // A dropzone drop is its own "go" — it has no Compress Now button to wait for.
        if !prefs.manualMode || fromDropzone { compress() }
        return new.map(\.id)
    }

    // MARK: - Content classification

    /// Classifies queued images one at a time off the main thread, so rows can show their output
    /// format without classifying while they render. Compression reuses the result.
    private func classifyInBackground(_ targets: [CompressionItem]) {
        guard !targets.isEmpty else { return }
        Task { [weak self] in
            for item in targets where item.detectedContentType == nil {
                guard self != nil, case .pending = item.status else { continue }
                _ = await self?.classification(for: item)
            }
        }
    }

    /// The item's classification, computed off the main thread the first time it's needed.
    private func classification(for item: CompressionItem) async -> ContentType {
        if let known = item.detectedContentType { return known }
        let url = item.sourceURL
        let ct = await Task.detached(priority: .userInitiated) { ContentClassifier.classify(url) }.value
        item.detectedContentType = ct
        return ct
    }

    func compressItems(_ targets: [CompressionItem], format: CompressionFormat) {
        for item in targets {
            item.formatOverride = format
        }
        compress()
    }

    func recompress(_ item: CompressionItem, as format: CompressionFormat) {
        item.formatOverride = format
        item.forceCompress = true
        item.undoSnapshot = nil
        item.status = .pending
        compress()
    }

    func effectivePDFOutputMode(for item: CompressionItem) -> PDFOutputMode {
        let p = item.presetID.flatMap { id in prefs.savedPresets.first(where: { $0.id == id }) }
        return p.map { PDFOutputMode(rawValue: $0.pdfOutputModeRaw) ?? .flattenPages } ?? prefs.pdfOutputMode
    }

    func queuePDFCompressAtQuality(_ targets: [CompressionItem], quality: PDFQuality) {
        for item in targets where item.mediaType == .pdf && effectivePDFOutputMode(for: item) == .flattenPages {
            item.pdfQualityOverride = quality
        }
        compress()
    }

    func recompressPDF(_ item: CompressionItem, quality: PDFQuality) {
        item.pdfQualityOverride = quality
        item.forceCompress = true
        item.undoSnapshot = nil
        item.status = .pending
        compress()
    }

    /// After a PDF zero-gain result: one-shot flatten at smallest tier (overrides preserve / sidebar mode for this item only).
    func retryPDFFlattenSmallest(_ item: CompressionItem) {
        guard item.mediaType == .pdf else { return }
        item.pdfOutputModeOverride = .flattenPages
        item.pdfQualityOverride = .smallest
        item.undoSnapshot = nil
        item.status = .pending
        compress()
    }

    /// After preserve PDF zero-gain: one-shot experimental qpdf pass; does not change flatten vs preserve.
    func retryPDFPreserveExperimental(_ item: CompressionItem, mode: PDFPreserveExperimentalMode) {
        guard item.mediaType == .pdf else { return }
        item.pdfPreserveExperimentalOverride = mode
        item.undoSnapshot = nil
        item.status = .pending
        compress()
    }

    func queueVideoCompress(_ targets: [CompressionItem], quality: VideoQuality, codec: VideoCodecFamily) {
        for item in targets where item.mediaType == .video {
            item.videoRecompressOverride = (quality, codec)
        }
        compress()
    }

    func recompressVideo(_ item: CompressionItem, quality: VideoQuality, codec: VideoCodecFamily) {
        item.videoRecompressOverride = (quality, codec)
        item.forceCompress = true
        item.undoSnapshot = nil
        item.status = .pending
        compress()
    }

    func forceCompress(_ item: CompressionItem) {
        item.forceCompress = true
        item.undoSnapshot = nil
        item.status = .pending
        compress()
    }

    /// The main window's undo manager, so Edit › Undo (⌘Z) can undo the last batch.
    weak var undoManager: UndoManager?

    private func registerUndo(for items: [CompressionItem]) {
        guard let undoManager, !items.isEmpty else { return }
        undoManager.registerUndo(withTarget: self) { vm in
            for item in items.reversed() where item.undoSnapshot != nil {
                vm.undoCompression(item)
            }
        }
        undoManager.setActionName(items.count == 1
            ? String(localized: "Compression", comment: "Edit menu: Undo Compression (one file).")
            : String(localized: "Compressions", comment: "Edit menu: Undo Compressions (several files)."))
    }

    func undoCompression(_ item: CompressionItem) {
        guard let snap = item.undoSnapshot else { return }
        do {
            try CompressionUndo.undo(snapshot: snap)
            item.undoSnapshot = nil
            item.status = .pending
            refreshPendingBatchSummaryIfNeeded()
            syncExplicitCompressCueAfterUndo()
        } catch {
            undoErrorMessage = error.localizedDescription
        }
    }

    /// After undo from the batch sheet, pending work does not auto-run when manual mode is off — surface **Compress Now**.
    private func syncExplicitCompressCueAfterUndo() {
        guard !prefs.manualMode else { return }
        let hasPending = items.contains { if case .pending = $0.status { return true }; return false }
        if hasPending { needsExplicitCompressAfterUndo = true }
    }

    /// Rebuilds file rows and byte totals from the current queue while preserving batch metadata and stable summary id.
    private func reconciledBatchSummary(from existing: CompressionBatchSummary) -> CompressionBatchSummary {
        let items = batchItems(ids: existing.itemIDs.map(Set.init))
        let fileRows = BatchSummaryListRow.rows(from: items)
        let doneCount = items.filter { if case .done = $0.status { return true }; return false }.count
        let skippedCount = items.filter { if case .skipped = $0.status { return true }; return false }.count
        let undoableDoneCount = items.filter { i in
            guard case .done = i.status else { return false }
            return i.undoSnapshot != nil
        }.count
        let savedBytes = items.reduce(Int64(0)) { $0 + $1.savedBytes }
        let pdfOCRAppliedCount = items.filter { i in
            guard i.mediaType == .pdf, case .done = i.status else { return false }
            return i.lastPdfCompressionOCRApplied
        }.count
        let outputFolderURL = fileRows.compactMap { row -> URL? in
            if case .compressed(let r) = row { return URL(fileURLWithPath: r.outputPath).deletingLastPathComponent() }
            return nil
        }.first ?? existing.outputFolderURL
        return CompressionBatchSummary(
            id: existing.id,
            savedBytes: savedBytes,
            doneCount: doneCount,
            elapsed: existing.elapsed,
            openedFolder: existing.openedFolder,
            skippedCount: skippedCount,
            outputFolderURL: outputFolderURL,
            fileRows: fileRows,
            undoableDoneCount: undoableDoneCount,
            pdfOCRAppliedCount: pdfOCRAppliedCount,
            itemIDs: existing.itemIDs
        )
    }

    /// Queue rows that belong to one batch (all rows when `ids` is nil — summaries from older versions).
    private func batchItems(ids: Set<UUID>?) -> [CompressionItem] {
        BatchScope.items(items, in: ids, id: \.id)
    }

    /// Keeps the batch summary sheet in sync after a single-item undo (stable summary `id` preserves the open sheet).
    private func refreshPendingBatchSummaryIfNeeded() {
        guard let existing = pendingBatchSummary else { return }
        let updated = reconciledBatchSummary(from: existing)
        pendingBatchSummary = updated
        lastBatchSummary = updated
    }

    /// Presents the last completed batch summary again (menu / shortcut), reconciling undo state with the current queue.
    func showLastBatchSummary() {
        guard let base = lastBatchSummary else { return }
        let updated = reconciledBatchSummary(from: base)
        lastBatchSummary = updated
        pendingBatchSummary = updated
        pendingBatchSummarySupportsUndo = true
    }

    /// Opens a saved snapshot from History (read-only; no undo).
    func presentHistoricalBatchSummary(_ summary: CompressionBatchSummary) {
        pendingBatchSummary = summary
        pendingBatchSummarySupportsUndo = false
    }

    /// Undoes the shown batch's completed items that still have an undo snapshot (reverse queue order).
    func undoAllCompressibleDone() {
        // Only the batch the summary sheet is showing — its "Undo All" count covers just those rows.
        let summary = pendingBatchSummary ?? lastBatchSummary
        let targets = batchItems(ids: summary?.itemIDs.map(Set.init)).filter { item in
            guard case .done = item.status else { return false }
            return item.undoSnapshot != nil
        }
        for item in targets.reversed() {
            guard let snap = item.undoSnapshot else { continue }
            do {
                try CompressionUndo.undo(snapshot: snap)
                item.undoSnapshot = nil
                item.status = .pending
            } catch {
                undoErrorMessage = error.localizedDescription
                return
            }
        }
        if !items.contains(where: { if case .done = $0.status { return true }; return false }) {
            lastBatchSummary = nil
        } else if let s = lastBatchSummary {
            lastBatchSummary = reconciledBatchSummary(from: s)
        }
        if !items.isEmpty, items.allSatisfy({ if case .pending = $0.status { return true }; return false }) {
            phase = .idle
        }
        syncExplicitCompressCueAfterUndo()
    }

    func onBatchSummaryDismissed() {
        guard pendingAutoClearAfterBatchSummary else { return }
        pendingAutoClearAfterBatchSummary = false
        scheduleAutoClearAfterBatch()
    }

    func clear() {
        compressionTask?.cancel()
        compressionTask = nil
        currentBatch = nil
        cleanupPasteTemps(for: items)
        items = []
        phase = .idle
        isProcessing = false
        drainIdleWorkQueue()
        compressionInterrupted = false
        lastBatchSummary = nil
        pendingBatchSummarySupportsUndo = true
        needsExplicitCompressAfterUndo = false
    }

    /// Cancels the in-flight batch. Remaining queued work stays **pending**; use **Continue** to resume.
    func stopCompression() {
        compressionTask?.cancel()
    }

    func remove(_ item: CompressionItem) {
        item.downloadTask?.cancel()
        item.downloadTask = nil
        cleanupPasteTemps(for: [item])
        items.removeAll { $0.id == item.id }
        if items.isEmpty { phase = .idle }
    }

    /// Download remote `http(s)` media URLs (max 4 concurrent), then queue for compression.
    @discardableResult
    func queueRemoteDownload(urls: [URL], force: Bool, presetID: UUID? = nil, fromDropzone: Bool = false) -> [UUID] {
        var ids: [UUID] = []
        for url in urls {
            let placeholder = FileManager.default.temporaryDirectory
                .appendingPathComponent("dinky_dl_placeholder_\(UUID().uuidString)")
            let item = CompressionItem(sourceURL: placeholder, presetID: presetID, mediaType: .image)
            item.pendingRemoteURL = url
            item.isURLDownloadSource = true
            item.status = .downloading(progress: 0, bytesReceived: 0, totalBytes: nil, displayHost: url.host ?? "…")
            if force { item.forceCompress = true }
            if fromDropzone { item.ingestedFromDropzone = true }
            items.append(item)
            ids.append(item.id)

            let host = url.host ?? "…"
            item.downloadTask = Task { [weak self] in
                guard let self else { return }
                await Self.remoteDownloadSemaphore.wait()
                do {
                    let local = try await URLDownloader.download(url) { progress, total in
                        Task { @MainActor in
                            guard let it = self.items.first(where: { $0.id == item.id }) else { return }
                            let received: Int64
                            if let t = total, t > 0 {
                                received = Int64((Double(t) * progress).rounded(.down))
                            } else {
                                received = 0
                            }
                            it.status = .downloading(
                                progress: progress,
                                bytesReceived: received,
                                totalBytes: total,
                                displayHost: host
                            )
                        }
                    }
                    await MainActor.run {
                        guard let idx = self.items.firstIndex(where: { $0.id == item.id }) else { return }
                        let row = self.items[idx]
                        row.sourceURL = local
                        row.mediaType = MediaTypeDetector.detect(local) ?? .image
                        // The preset was picked before the file type was known.
                        if let id = row.presetID,
                           let p = self.prefs.savedPresets.first(where: { $0.id == id }),
                           !p.applies(to: row.mediaType) {
                            row.presetID = nil
                        }
                        if row.mediaType == .pdf {
                            row.loadPageCount()
                        }
                        row.pendingRemoteURL = nil
                        row.downloadTask = nil
                        row.status = .pending
                        if !self.prefs.manualMode || row.ingestedFromDropzone { self.compress() }
                    }
                } catch is CancellationError {
                    await MainActor.run { self.remove(item) }
                } catch URLDownloaderError.htmlPage where !fromDropzone {
                    // A page, not a file: swap the row for a list of the page's images.
                    await MainActor.run {
                        guard self.items.contains(where: { $0.id == item.id }) else { return }
                        self.remove(item)
                        self.pagesToScan.append(PageImagesRequest(pageURL: url, force: force, presetID: presetID))
                        DockPresenceManager.showMainWindow()
                    }
                } catch {
                    await MainActor.run {
                        guard let idx = self.items.firstIndex(where: { $0.id == item.id }) else { return }
                        self.items[idx].status = .failed(Self.userFacingDownloadFailure(error))
                        self.items[idx].downloadTask = nil
                    }
                }
                await Self.remoteDownloadSemaphore.signal()
            }
        }
        // Re-sort by placeholder size (0) — keep order
        return ids
    }

    private static func userFacingDownloadFailure(_ error: Error) -> Error {
        if let le = error as? LocalizedError, let d = le.errorDescription, !d.isEmpty {
            return NSError(domain: "Dinky", code: 0, userInfo: [NSLocalizedDescriptionKey: d])
        }
        return error
    }

    /// Removes selected items except those currently compressing (matches row context menu rules).
    func removeSelection(with ids: Set<UUID>) {
        let toRemove = items.filter { item in
            guard ids.contains(item.id) else { return false }
            if case .processing = item.status { return false }
            return true
        }
        for item in toRemove { remove(item) }
    }

    private func cleanupPasteTemps(for targets: [CompressionItem]) {
        let tmp = FileManager.default.temporaryDirectory.path
        for item in targets {
            if item.sourceURL.path.hasPrefix(tmp) {
                try? FileManager.default.removeItem(at: item.sourceURL)
                // Pasted images live in their own `dinky_paste_…` folder.
                let parent = item.sourceURL.deletingLastPathComponent()
                if parent.lastPathComponent.hasPrefix("dinky_paste_") {
                    try? FileManager.default.removeItem(at: parent)
                }
            }
        }
    }

    // MARK: - Compress

    /// Runs `work` immediately if no batch is running, otherwise holds it until the current one
    /// (drag-and-drop or Watch Folder — both go through `compress()`) finishes or is cleared.
    func runWhenIdle(_ work: @escaping () -> Void) {
        if isProcessing {
            idleWorkQueue.append(work)
        } else {
            work()
        }
    }

    private func drainIdleWorkQueue() {
        guard !idleWorkQueue.isEmpty else { return }
        let queued = idleWorkQueue
        idleWorkQueue.removeAll()
        queued.forEach { $0() }
    }

    /// Called once a batch's own completion handling (summary, sound, auto-clear) has fully run,
    /// on every exit path. Items can arrive mid-batch — a second Watch Folder event, a drop while
    /// one was already running — and `compress()` no-ops while `isProcessing` is already true, so
    /// without this they'd sit `.pending` forever. Picks the queue back up when that happens;
    /// only once nothing is left pending do we count the app as idle for `runWhenIdle`.
    /// After Stop, waiting files stay put until Continue.
    private func finishBatchCompletion() {
        let hasPending = !compressionInterrupted && items.contains { if case .pending = $0.status { return true }; return false }
        if hasPending {
            compress()
        } else {
            drainIdleWorkQueue()
        }
    }

    /// Watch-ingested items use the Watch originals setting, which follows Settings → Original Files
    /// unless the user picked something else for watch folders.
    private func effectiveOriginalsAction(for item: CompressionItem) -> OriginalsAction {
        item.ingestedFromWatchFolder ? prefs.effectiveWatchOriginalsAction : prefs.originalsAction
    }

    private func effectiveOriginalsBackupFolder(for item: CompressionItem) -> URL? {
        effectiveOriginalsAction(for: item) == .backup ? prefs.originalsBackupDestinationURL() : nil
    }

    func compress() {
        guard !isProcessing else { return }
        compressionInterrupted = false
        needsExplicitCompressAfterUndo = false
        var pending = items.filter { if case .pending = $0.status { return true }; return false }
        if prefs.batchLargestFirst {
            pending.sort { $0.originalSize > $1.originalSize }
        }
        // Nothing to do — don't flicker the drop zone into a `.done` "All done!"
        // screen when the user fires Compress Now with an empty queue.
        guard !pending.isEmpty else { return }
        isProcessing = true
        phase = .processing
        compressionStartTime = .now

        let batchPreset = batchSharedPreset(from: pending)
        // Only this batch's rows count toward its summary, history and lifetime savings — the queue
        // can still hold rows from earlier batches.
        let batchIDs = pending.map(\.id)

        let batch = UUID()
        currentBatch = batch
        compressionTask = Task { [weak self] in
            guard let self else { return }
            await withTaskGroup(of: Void.self) { group in
                let mediaSem = AsyncSemaphore(limit: self.prefs.concurrentCompressionLimit)
                let videoSem = AsyncSemaphore(limit: Self.concurrentVideoExportLimit)
                for item in pending {
                    let mediaType = item.mediaType
                    // Each job waits for its own lane inside its task. Waiting here, before
                    // `addTask`, made a second video hold up every image, PDF and audio file
                    // behind it even with free slots.
                    group.addTask { [weak self] in
                        switch mediaType {
                        case .video:
                            await videoSem.wait()
                        case .image, .pdf, .audio:
                            await mediaSem.wait()
                        }
                        defer {
                            switch mediaType {
                            case .video:
                                Task { await videoSem.signal() }
                            case .image, .pdf, .audio:
                                Task { await mediaSem.signal() }
                            }
                        }
                        await self?.compressItem(item)
                    }
                }
            }
            let batchCancelled = Task.isCancelled
            await MainActor.run {
                guard self.currentBatch == batch else { return }
                self.compressionTask = nil
                self.isProcessing = false
                // Runs after every statement below, on every exit path (including the early
                // `return`s) — see `finishBatchCompletion()`. Deliberately not called eagerly
                // here: doing so before `self.phase` is set below would let a just-continued
                // batch's `.processing` phase get overwritten back to `.done`.
                defer { self.finishBatchCompletion() }
                if self.items.isEmpty {
                    self.phase = .idle
                    self.compressionInterrupted = false
                    return
                }
                if batchCancelled {
                    for i in self.items.indices {
                        if case .processing = self.items[i].status {
                            self.items[i].status = .pending
                        }
                    }
                    let hasFinishedWork = self.items.contains { item in
                        switch item.status {
                        case .done, .skipped, .zeroGain, .failed: return true
                        default: return false
                        }
                    }
                    self.phase = hasFinishedWork ? .done : .idle
                    self.compressionInterrupted = true
                    return
                }
                self.compressionInterrupted = false
                // If the queue was emptied mid-run (Clear All, autoClear race, etc.),
                // don't strand the empty drop zone in `.done` — fall back to idle.
                self.phase = self.items.isEmpty ? .idle : .done
                let batchItems = self.batchItems(ids: Set(batchIDs))
                let batchSaved = batchItems.reduce(Int64(0)) { $0 + $1.savedBytes }
                self.prefs.lifetimeSavedBytes += batchSaved
                self.registerUndo(for: batchItems.filter { $0.undoSnapshot != nil })

                let doneCount = batchItems.filter { if case .done = $0.status { return true }; return false }.count

                let elapsed = Date.now.timeIntervalSince(self.compressionStartTime)
                let doneItems = batchItems.compactMap { item -> URL? in
                    if case .done(let url, _, _) = item.status { return url } else { return nil }
                }
                let outputFolderURL = doneItems.first?.deletingLastPathComponent()

                // The floating dropzone shows its own results, so a batch that came only from
                // there doesn't also open the summary sheet on the main window, or Finder.
                let fromDropzoneOnly = batchItems.allSatisfy(\.ingestedFromDropzone)
                let openFolder = (batchPreset?.openFolderWhenDone ?? self.prefs.openFolderWhenDone) && !fromDropzoneOnly
                // Select the new files in Finder rather than just opening their folder.
                if openFolder, !doneItems.isEmpty {
                    NSWorkspace.shared.activateFileViewerSelecting(doneItems)
                }

                let hasTerminalForSummary = batchItems.contains { item in
                    switch item.status {
                    case .done, .skipped, .zeroGain, .failed: return true
                    default: return false
                    }
                }

                // With the summary turned off (the default for new installs) it still appears when
                // something failed, so a failure never goes unnoticed.
                let hadFailure = batchItems.contains { if case .failed = $0.status { return true }; return false }
                let showsSummarySheet = (self.prefs.showBatchSummaryDialog || hadFailure) && !fromDropzoneOnly

                if hasTerminalForSummary {
                    let skippedCount = batchItems.filter { if case .skipped = $0.status { return true }; return false }.count
                    let openedFolder = openFolder && outputFolderURL != nil
                    let fileRows = BatchSummaryListRow.rows(from: batchItems)
                    let summaryOutputFolder = fileRows.compactMap { row -> URL? in
                        if case .compressed(let r) = row {
                            return URL(fileURLWithPath: r.outputPath).deletingLastPathComponent()
                        }
                        return nil
                    }.first ?? outputFolderURL
                    let undoableDoneCount = batchItems.filter { i in
                        guard case .done = i.status else { return false }
                        return i.undoSnapshot != nil
                    }.count
                    let pdfOCRAppliedCount = batchItems.filter { i in
                        guard i.mediaType == .pdf, case .done = i.status else { return false }
                        return i.lastPdfCompressionOCRApplied
                    }.count
                    let summary = CompressionBatchSummary(
                        id: UUID(),
                        savedBytes: batchSaved,
                        doneCount: doneCount,
                        elapsed: elapsed,
                        openedFolder: openedFolder,
                        skippedCount: skippedCount,
                        outputFolderURL: summaryOutputFolder,
                        fileRows: fileRows,
                        undoableDoneCount: undoableDoneCount,
                        pdfOCRAppliedCount: pdfOCRAppliedCount,
                        itemIDs: batchIDs
                    )
                    self.lastBatchSummary = summary
                    let batchSummaryData = try? JSONEncoder().encode(summary)
                    let formats = Array(Set(batchItems.compactMap { item -> String? in
                        guard case .done = item.status else { return nil }
                        switch item.mediaType {
                        case .image: return (item.formatOverride ?? self.selectedFormat).displayName
                        case .pdf:   return "PDF"
                        case .video: return "Video"
                        case .audio: return "Audio"
                        }
                    })).sorted()
                    let record = SessionRecord(
                        id: UUID(),
                        timestamp: .now,
                        fileCount: fileRows.count,
                        totalBytesSaved: batchSaved,
                        formats: formats,
                        batchSummaryData: batchSummaryData
                    )
                    var history = self.prefs.sessionHistory
                    history.insert(record, at: 0)
                    self.prefs.sessionHistory = Array(history.prefix(50))

                    if showsSummarySheet {
                        self.pendingBatchSummary = summary
                        self.pendingBatchSummarySupportsUndo = true
                    }
                }

                if self.prefs.playSoundEffects { self.playCompletionSound(savedBytes: batchSaved) }

                let notify = batchPreset?.notifyWhenDone ?? self.prefs.notifyWhenDone
                if notify {
                    self.sendNotification(count: doneItems.count, seconds: elapsed)
                }

                if self.prefs.autoClearWhenDone, doneItems.isEmpty == false {
                    if showsSummarySheet, hasTerminalForSummary {
                        self.pendingAutoClearAfterBatchSummary = true
                    } else {
                        self.scheduleAutoClearAfterBatch()
                    }
                }
            }
        }
    }

    /// Removes successfully-finished rows after a short delay so the user has a moment to glance at the results.
    /// Failed/skipped/downloading rows are intentionally kept so they remain actionable.
    private func scheduleAutoClearAfterBatch() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self else { return }
            // A new batch may have started in the meantime; bail rather than yanking rows mid-process.
            guard !self.isProcessing else { return }
            let toRemove = self.items.filter {
                if case .done = $0.status { return true }
                return false
            }
            guard toRemove.isEmpty == false else { return }
            for item in toRemove { self.remove(item) }
            if self.items.isEmpty { self.phase = .idle }
        }
    }

    /// When every pending item shares the same `presetID`, use that preset for batch-level options (notifications / open folder).
    private func batchSharedPreset(from items: [CompressionItem]) -> CompressionPreset? {
        guard let firstId = items.first?.presetID else { return nil }
        guard items.allSatisfy({ $0.presetID == firstId }) else { return nil }
        return prefs.savedPresets.first(where: { $0.id == firstId })
    }

    private func activePreset(for item: CompressionItem) -> CompressionPreset? {
        item.presetID.flatMap { id in prefs.savedPresets.first(where: { $0.id == id }) }
    }

    private func compressionGoals(for item: CompressionItem) -> CompressionGoals {
        if let p = activePreset(for: item) {
            return CompressionGoals(
                maxWidth: p.maxWidthEnabled ? p.maxWidth : nil,
                maxFileSizeKB: p.maxFileSizeEnabled ? FinderSize.limitKB(savedKB: p.maxFileSizeKB) : nil,
                scalePercent: p.resizePercentEnabled ? p.resizePercent : nil
            )
        }
        return CompressionGoals(
            maxWidth: prefs.maxWidthEnabled ? prefs.maxWidth : nil,
            maxFileSizeKB: prefs.maxFileSizeEnabled ? FinderSize.limitKB(savedKB: prefs.maxFileSizeKB) : nil,
            scalePercent: prefs.resizePercentEnabled ? prefs.resizePercent : nil
        )
    }

    private func collisionNamingStyle(for item: CompressionItem) -> CollisionNamingStyle {
        if let p = activePreset(for: item) {
            return CollisionNamingStyle(rawValue: p.collisionNamingStyleRaw) ?? .finderDuplicate
        }
        return prefs.collisionNamingStyle
    }

    private func collisionCustomPattern(for item: CompressionItem) -> String {
        if let p = activePreset(for: item) {
            return p.collisionCustomPattern
        }
        return prefs.collisionCustomPattern
    }

    private func compressItem(_ item: CompressionItem) async {
        if Task.isCancelled { return }
        let goals = compressionGoals(for: item)
        switch item.mediaType {
        case .image:
            await compressImageItem(item, goals: goals)
        case .pdf:
            await compressPDFItem(item)
        case .video:
            await compressVideoItem(item)
        case .audio:
            await compressAudioItem(item)
        }
        if item.ingestedFromWatchFolder {
            logWatchOutcome(item)
        }
    }

    private func logWatchOutcome(_ item: CompressionItem) {
        let name = item.filename
        let originals = effectiveOriginalsAction(for: item).rawValue
        switch item.status {
        case .done(_, let orig, let out):
            let moved = item.undoSnapshot?.originalRecoveryURL != nil
            watchLog.info("Done \(name, privacy: .private(mask: .hash)): \(orig, privacy: .public) → \(out, privacy: .public) bytes, resized: \(item.imageResize != nil, privacy: .public), originals \(originals, privacy: .public), original moved: \(moved, privacy: .public)")
        case .zeroGain:
            watchLog.info("No gain for \(name, privacy: .private(mask: .hash)); original left in place")
        case .skipped:
            watchLog.info("Skipped \(name, privacy: .private(mask: .hash)) (below minimum savings); original left in place")
        case .failed(let error):
            watchLog.error("Failed \(name, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .public)")
        default:
            break
        }
    }

    private func compressImageItem(_ item: CompressionItem, goals: CompressionGoals) async {
        let sourceSnapshot = item.sourceURL
        let wasForced = await MainActor.run { () -> Bool in
            let f = item.forceCompress
            item.forceCompress = false
            return f
        }
        let preset = activePreset(for: item)
        let autoFmt = preset?.autoFormat ?? prefs.autoFormat
        let smartQ = preset?.smartQuality ?? prefs.smartQuality
        let hint = preset?.contentTypeHintRaw ?? prefs.contentTypeHintRaw
        let strip = preset?.stripMetadata ?? prefs.stripMetadata
        let chroma = ChromaSubsampling(rawValue: preset?.chromaSubsamplingRaw ?? prefs.chromaSubsamplingRaw) ?? .auto
        let webpLL = preset?.webpLossless ?? prefs.webpLossless
        let pngMode = PNGOutputMode(rawValue: preset?.pngOutputModeRaw ?? prefs.pngOutputModeRaw) ?? .lossless

        var classifiedForResolver: ContentType? = nil
        var preclassifiedForSmartQ: ContentType? = nil
        if autoFmt, item.formatOverride == nil {
            let ct = await classification(for: item)
            classifiedForResolver = ct
            if smartQ { preclassifiedForSmartQ = ct }
        } else if smartQ {
            let ct = await classification(for: item)
            classifiedForResolver = ct
            preclassifiedForSmartQ = ct
        }

        let format = ImageCompressionFormatResolver.resolvedFormat(
            sourceURL: item.sourceURL,
            formatOverride: item.formatOverride,
            preset: preset,
            globalAutoFormat: prefs.autoFormat,
            globalSelectedFormat: selectedFormat,
            classifiedContent: classifiedForResolver
        )

        await MainActor.run {
            item.usedFirstFrameOnly = false
            item.imageResize = nil
            item.status = .processing
            item.compressionProgress = 0
        }
        defer { item.compressionProgress = nil }
        let urlDL = item.isURLDownloadSource
        let outputURL: URL = {
            if let pr = preset { return pr.outputURL(for: item.sourceURL, format: format, globalPrefs: prefs, isFromURLDownload: urlDL) }
            return prefs.outputURL(for: item.sourceURL, format: format, isFromURLDownload: urlDL)
        }()
        noteSelfWrittenOutput(outputURL)
        let replaceOrigin = (preset.map { FilenameHandling(rawValue: $0.filenameHandlingRaw) } ?? prefs.filenameHandling) == .replaceOrigin
        CompressionTiming.logReproContext(
            media: "image",
            smartQuality: smartQ,
            extra: "autoFormat=\(autoFmt) format=\(format.rawValue) concurrent=\(prefs.concurrentCompressionLimit) maxWidth=\(goals.maxWidth != nil) scale=\(goals.scalePercent != nil) maxFileSizeKB=\(goals.maxFileSizeKB != nil)"
        )
        let progressHandler: @Sendable (Float) -> Void = { p in
            Task { @MainActor in
                item.compressionProgress = Double(p)
            }
        }
        // Encode into a private folder and pick the final name only when moving the result into
        // place: two files in one batch can want the same output name (photo.jpg and photo.png →
        // photo-dinky.webp), and checking for a free name up front let both write to the same file.
        let stagingDir = await Self.makeStagingDirectory(near: outputURL)
        defer { try? FileManager.default.removeItem(at: stagingDir) }
        do {
            let result = try await CompressionService.shared.compress(
                source: item.sourceURL,
                format: format,
                goals: goals,
                stripMetadata: strip,
                outputURL: stagingDir.appendingPathComponent(outputURL.lastPathComponent),
                smartQuality: smartQ,
                contentTypeHint: hint,
                preclassifiedContent: preclassifiedForSmartQ,
                parallelCompressionLimit: prefs.concurrentCompressionLimit,
                collisionNamingStyle: collisionNamingStyle(for: item),
                collisionCustomPattern: collisionCustomPattern(for: item),
                chromaSubsampling: chroma,
                webpLossless: webpLL,
                pngOutputMode: pngMode,
                progressHandler: progressHandler
            )
            item.usedFirstFrameOnly = result.usedFirstFrameOnly
            item.detectedContentType = result.detectedContentType
            let outcome = CompressionOutcomeDecider.decide(
                originalBytes: result.originalSize,
                outputBytes: result.outputSize,
                minimumSavingsPercent: prefs.minimumSavingsPercent,
                forced: wasForced,
                didResize: result.imageResize != nil
            )
            switch outcome {
            case .zeroGain:
                try? FileManager.default.removeItem(at: result.outputURL)
                item.status = .zeroGain(attemptedSize: result.outputSize)
            case .skipped(let savedPercent):
                try? FileManager.default.removeItem(at: result.outputURL)
                item.status = .skipped(savedPercent: savedPercent, threshold: prefs.minimumSavingsPercent)
            case .keep:
                let fin = try await finalizeKeptOutput(
                    item, produced: result.outputURL, stagedDestination: outputURL
                )
                item.imageResize = result.imageResize
                item.status = .done(outputURL: fin.outputURL,
                                    originalSize: result.originalSize,
                                    outputSize: result.outputSize)
                item.undoSnapshot = CompressionUndoSnapshot(
                    sourceURL: sourceSnapshot,
                    outputURL: fin.outputURL,
                    originalRecoveryURL: fin.originalRecoveryURL,
                    replaceOriginal: replaceOrigin,
                    isURLDownloadSource: urlDL
                )
            }
        } catch {
            item.status = .failed(error)
        }
    }

    /// A private folder on the same volume as `destination` when the system offers one, so moving
    /// the result into place is a rename. Staging in the boot volume's temp folder meant writing
    /// every result to an external drive or share twice. Falls back to the temp folder.
    ///
    /// Asked off the main thread, and given up on after a moment: on iCloud Drive, file-provider
    /// folders (Dropbox, Google Drive, OneDrive) and network shares the system can take a long
    /// time to answer, and asking from the main thread froze the whole window (issue #57).
    private static func makeStagingDirectory(near destination: URL) async -> URL {
        let folder = destination.deletingLastPathComponent()
        let nearby: URL? = await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                let dir = try? FileManager.default.url(
                    for: .itemReplacementDirectory,
                    in: .userDomainMask,
                    appropriateFor: folder,
                    create: true
                )
                // Too late: the temp folder is already in use, so don't leave this one behind.
                if !once.resume(dir), let dir { try? FileManager.default.removeItem(at: dir) }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 2) {
                once.resume(nil)
            }
        }
        if let nearby { return nearby }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dinky_out_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Puts a kept result in place and applies the originals setting. Only called once a result has
    /// been judged worth keeping, so a discarded one never costs the user their original. Timestamps
    /// and Finder comments come from the original wherever it ended up (Trash, Backup, or in place).
    private func finalizeKeptOutput(
        _ item: CompressionItem,
        produced: URL,
        stagedDestination: URL?
    ) async throws -> OutputFinalizer.Result {
        let source = item.sourceURL
        let action = effectiveOriginalsAction(for: item)
        let backup = effectiveOriginalsBackupFolder(for: item)
        let urlDL = item.isURLDownloadSource
        let style = collisionNamingStyle(for: item)
        let pattern = collisionCustomPattern(for: item)
        // Off the main actor: moving a temp file to another volume copies it.
        let fin = try await Task.detached {
            try OutputFinalizer.finalize(
                source: source,
                produced: produced,
                stagedDestination: stagedDestination,
                action: action,
                backupFolder: backup,
                isURLDownloadSource: urlDL,
                collisionStyle: style,
                customPattern: pattern
            )
        }.value
        noteSelfWrittenOutput(fin.outputURL)
        let original = fin.originalRecoveryURL ?? source
        if prefs.preserveTimestamps {
            copyTimestamp(from: original, to: fin.outputURL)
        }
        copyFinderCommentsIfSettingsAllow(from: original, to: fin.outputURL)
        return fin
    }

    private func compressPDFItem(_ item: CompressionItem) async {
        await MainActor.run {
            item.forceCompress = false
        }
        let (pdfOverride, pdfModeOverride, pdfExperimentalOverride) = await MainActor.run { () -> (PDFQuality?, PDFOutputMode?, PDFPreserveExperimentalMode?) in
            let q = item.pdfQualityOverride
            item.pdfQualityOverride = nil
            let m = item.pdfOutputModeOverride
            item.pdfOutputModeOverride = nil
            let e = item.pdfPreserveExperimentalOverride
            item.pdfPreserveExperimentalOverride = nil
            return (q, m, e)
        }
        let preset = activePreset(for: item)
        let urlDL = item.isURLDownloadSource
        await MainActor.run {
            item.status = .processing
            item.compressionProgress = 0
            item.zeroGainPDFOutputMode = nil
            if item.pageCount == nil { item.loadPageCount() }
        }
        var ocrTempURL: URL?
        defer {
            item.compressionProgress = nil
            item.compressionStageLabel = nil
            if let t = ocrTempURL { try? FileManager.default.removeItem(at: t) }
        }
        let intendedOutput: URL = {
            if let pr = preset { return pr.outputURL(for: item.sourceURL, mediaType: .pdf, globalPrefs: prefs, isFromURLDownload: urlDL) }
            return prefs.outputURL(for: item.sourceURL, mediaType: .pdf, isFromURLDownload: urlDL)
        }()
        noteSelfWrittenOutput(intendedOutput)
        let pdfFallback = preset.map { PDFQuality(rawValue: $0.pdfQualityRaw) ?? .medium } ?? prefs.pdfQuality
        let sourceURL = item.sourceURL
        let outputMode = pdfModeOverride ?? preset.map { PDFOutputMode(rawValue: $0.pdfOutputModeRaw) ?? .flattenPages } ?? prefs.pdfOutputMode
        let smartQ = preset?.smartQuality ?? prefs.smartQuality
        var monoLikelihoodForFlatten: Double = 0
        let pdfQuality: PDFQuality
        let autoMonoScans = preset?.pdfAutoGrayscaleMonoScans ?? prefs.pdfAutoGrayscaleMonoScans
        if let o = pdfOverride, outputMode == .flattenPages {
            pdfQuality = o
        } else if outputMode == .flattenPages, smartQ {
            let tInfer = CFAbsoluteTimeGetCurrent()
            let (q, mono) = await Task.detached {
                PDFSmartQuality.inferFlattenQualityAndMono(
                    url: sourceURL,
                    fallback: pdfFallback,
                    autoGrayscaleMonoScans: autoMonoScans
                )
            }.value
            pdfQuality = q
            monoLikelihoodForFlatten = mono
            CompressionTiming.logPhase("pdf.smartQuality.infer", startedAt: tInfer)
        } else {
            pdfQuality = pdfFallback
        }

        let pdfOCREnabled = preset?.pdfEnableOCR ?? prefs.pdfEnableOCR
        let pdfOCRLangs = preset?.pdfOCRLanguages ?? prefs.pdfOCRLanguages
        var sourceForCompression = sourceURL
        // Flattening redraws the original's pages and puts this text back on them; without it the scan
        // came out unsearchable.
        var searchableText: PDFSearchableText?

        await MainActor.run {
            item.lastPdfCompressionOCROptIn = pdfOCREnabled
            item.lastPdfCompressionOCRApplied = false
            item.pdfOCRFailed = false
        }

        if pdfOCREnabled {
            let likelihood = await Task.detached {
                PDFDocumentSampler.sample(url: sourceURL)?.scanLikelihood ?? 0
            }.value
            if likelihood >= PDFScanDetection.ocrLikelihoodThreshold {
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("dinky_ocr_\(UUID().uuidString).pdf")
                do {
                    searchableText = try await PDFOCRService.makeSearchableCopy(
                        sourceURL: sourceURL,
                        outputURL: tmp,
                        languages: pdfOCRLangs,
                        progressHandler: { done, total in
                            Task { @MainActor in
                                item.compressionStageLabel = String.localizedStringWithFormat(
                                    String(localized: "OCR page %lld of %lld", comment: "PDF OCR progress; page X of Y."),
                                    Int64(min(done + 1, total)), Int64(total)
                                )
                                let frac = Double(done) / Double(max(total, 1))
                                item.compressionProgress = frac * 0.2
                            }
                        }
                    )
                    ocrTempURL = tmp
                    sourceForCompression = tmp
                    await MainActor.run { item.lastPdfCompressionOCRApplied = true }
                } catch {
                    try? FileManager.default.removeItem(at: tmp)
                    // Stopped: leave the row as it is, and the end of the batch puts it back in the queue.
                    if Task.isCancelled { return }
                    // Compress the original without searchable text when OCR fails; the row says so.
                    await MainActor.run {
                        item.pdfOCRFailed = true
                        item.compressionStageLabel = nil
                        item.compressionProgress = 0
                    }
                }
            }
        }

        let preserveQpdfSteps: [PDFPreserveQpdfStep]
        if outputMode != .preserveStructure {
            preserveQpdfSteps = [.base]
        } else if let o = pdfExperimentalOverride {
            preserveQpdfSteps = [PDFPreserveQpdfStep.from(experimental: o)]
        } else {
            let exp = preset.map { PDFPreserveExperimentalMode(rawValue: $0.pdfPreserveExperimentalRaw) ?? .none }
                ?? prefs.pdfPreserveExperimental
            // Samples and renders pages of the PDF; keep that off the main thread.
            let source = sourceForCompression
            preserveQpdfSteps = await Task.detached {
                PDFPreserveQpdfStepsResolver.steps(sourceURL: source, preserveExperimental: exp, smartQuality: smartQ)
            }.value
        }

        CompressionTiming.logReproContext(
            media: "pdf",
            smartQuality: smartQ,
            extra: "mode=\(outputMode.rawValue) flatten=\(outputMode == .flattenPages)"
        )

        let collisionStyle = collisionNamingStyle(for: item)
        let finalURL = OutputPathUniqueness.uniqueOutputURL(
            desired: intendedOutput,
            sourceURL: sourceURL,
            style: collisionStyle,
            customPattern: collisionCustomPattern(for: item)
        )
        // Every attempt is written to its own temp file and only the kept one is moved into place,
        // so attempts that lose never leave stray files next to the original.
        var attemptURLs: [URL] = []
        defer { for u in attemptURLs { try? FileManager.default.removeItem(at: u) } }
        func nextAttemptURL() -> URL {
            let u = FileManager.default.temporaryDirectory
                .appendingPathComponent("dinky_pdf_\(UUID().uuidString).pdf")
            attemptURLs.append(u)
            return u
        }
        func sizeOf(_ url: URL) -> Int64? {
            (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map { Int64($0) }
        }
        let replaceOrigin = (preset.map { FilenameHandling(rawValue: $0.filenameHandlingRaw) } ?? prefs.filenameHandling) == .replaceOrigin
        let strip = preset?.stripMetadata ?? prefs.stripMetadata
        let grayscalePref = preset?.pdfGrayscale ?? prefs.pdfGrayscale
        let pdfMaxFSEnabled = preset?.pdfMaxFileSizeEnabled ?? prefs.pdfMaxFileSizeEnabled
        let pdfTargetBytes: Int64? = pdfMaxFSEnabled
            ? FinderSize.limitBytes(savedKB: preset?.pdfMaxFileSizeKB ?? prefs.pdfMaxFileSizeKB)
            : nil
        let pdfResolutionDownsampling = outputMode == .preserveStructure
            && (preset?.pdfResolutionDownsampling ?? prefs.pdfResolutionDownsampling)
        let effectiveGrayscale: Bool = {
            guard outputMode == .flattenPages else { return grayscalePref }
            if grayscalePref { return true }
            if smartQ, autoMonoScans, monoLikelihoodForFlatten >= 0.5 { return true }
            return false
        }()

        let ocrPhaseFraction: Double = (ocrTempURL != nil) ? 0.2 : 0
        let pdfProgress: @Sendable (Float) -> Void = { p in
            Task { @MainActor in
                item.compressionStageLabel = nil
                item.compressionProgress = ocrPhaseFraction + Double(p) * (1.0 - ocrPhaseFraction)
            }
        }
        // Only a size target steps flatten below the chosen quality, and never past Smallest (72 DPI):
        // chasing "any smaller file" turned text PDFs into unreadable blur.
        let qualityAttempts: [PDFQuality] = outputMode == .flattenPages && pdfTargetBytes != nil
            ? PDFQuality.flattenQualityFallbackChain(startingAt: pdfQuality)
            : [pdfQuality]

        do {
            var chosenResult: CompressionResult?
            var chosenOutSize: Int64 = 0
            var lastAttemptedOutSize: Int64 = 0

            for q in qualityAttempts {
                let attemptURL = nextAttemptURL()
                let result = try await CompressionService.shared.compressPDF(
                    source: outputMode == .flattenPages ? sourceURL : sourceForCompression,
                    outputMode: outputMode,
                    quality: q,
                    grayscale: effectiveGrayscale,
                    stripMetadata: strip,
                    outputURL: attemptURL,
                    searchableText: outputMode == .flattenPages ? searchableText : nil,
                    preserveQpdfSteps: preserveQpdfSteps,
                    targetBytes: pdfTargetBytes,
                    resolutionDownsampling: pdfResolutionDownsampling,
                    collisionNamingStyle: collisionStyle,
                    collisionCustomPattern: collisionCustomPattern(for: item),
                    progressHandler: pdfProgress
                )
                if result.outputURL != attemptURL { attemptURLs.append(result.outputURL) }
                let outSize = sizeOf(result.outputURL) ?? result.outputSize
                lastAttemptedOutSize = outSize
                if outSize >= result.originalSize {
                    continue
                }
                // Any smaller output counts for PDF — “Skip if savings below” is for images/video only (PDF wins are often small but real on preserve, or meaningful on flatten).
                if chosenResult == nil || outSize < chosenOutSize {
                    chosenResult = result
                    chosenOutSize = outSize
                }
                // Without a size target, first improvement is good enough.
                // With a target, keep stepping down quality until we're under it.
                let targetMet = pdfTargetBytes.map { outSize <= $0 } ?? true
                if targetMet { break }
            }

            if chosenResult == nil, outputMode == .flattenPages {
                // Rasterizing can't beat this file at a readable quality (text and vector PDFs are
                // already small), so keep its text and just tidy the structure instead.
                do {
                    let attemptURL = nextAttemptURL()
                    let pr = try await CompressionService.shared.compressPDF(
                        source: sourceForCompression,
                        outputMode: .preserveStructure,
                        quality: pdfQuality,
                        grayscale: false,
                        stripMetadata: strip,
                        outputURL: attemptURL,
                        collisionNamingStyle: collisionStyle,
                        collisionCustomPattern: collisionCustomPattern(for: item),
                        progressHandler: pdfProgress
                    )
                    if pr.outputURL != attemptURL { attemptURLs.append(pr.outputURL) }
                    let outSize = sizeOf(pr.outputURL) ?? pr.outputSize
                    lastAttemptedOutSize = outSize
                    // The searchable copy is bigger than the scan it came from, so compare with the scan.
                    if outSize < (sizeOf(sourceURL) ?? pr.originalSize) {
                        chosenResult = pr
                        chosenOutSize = outSize
                    }
                } catch {
                    // Not smaller either — falls through to zero-gain and the original is kept.
                }
            }

            guard let result = chosenResult else {
                let originalBytesForLog: Int64 = (try? item.sourceURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map { Int64($0) }
                    ?? ((try? FileManager.default.attributesOfItem(atPath: item.sourceURL.path)[.size] as? NSNumber)?.int64Value ?? 0)
                PDFCompressionMetrics.logRejectedOutput(
                    outputMode: outputMode,
                    originalBytes: max(originalBytesForLog, 1),
                    attemptedBytes: lastAttemptedOutSize,
                    reason: "zero_gain_no_smaller_output"
                )
                item.zeroGainPDFOutputMode = outputMode
                item.status = .zeroGain(attemptedSize: lastAttemptedOutSize)
                return
            }

            // Read before the original may be moved. With OCR, `result.originalSize` can be the searchable copy's.
            let scanSize = sizeOf(sourceURL)
            let fin = try await finalizeKeptOutput(
                item,
                produced: result.outputURL,
                stagedDestination: finalURL
            )
            let outSize = sizeOf(fin.outputURL) ?? chosenOutSize
            item.status = .done(outputURL: fin.outputURL,
                                originalSize: scanSize ?? result.originalSize,
                                outputSize: outSize)
            item.undoSnapshot = CompressionUndoSnapshot(
                sourceURL: sourceURL,
                outputURL: fin.outputURL,
                originalRecoveryURL: fin.originalRecoveryURL,
                replaceOriginal: replaceOrigin,
                isURLDownloadSource: urlDL
            )
        } catch let pdfErr as PDFCompressionError {
            if case .rewriteNotSmallerThanOriginal(let attempted) = pdfErr {
                await MainActor.run {
                    item.zeroGainPDFOutputMode = outputMode
                    item.status = .zeroGain(attemptedSize: attempted)
                }
            } else {
                await MainActor.run { item.status = .failed(pdfErr) }
            }
        } catch {
            await MainActor.run { item.status = .failed(error) }
        }
    }

    private func compressVideoItem(_ item: CompressionItem) async {
        let wasForced = await MainActor.run { () -> Bool in
            let f = item.forceCompress
            item.forceCompress = false
            return f
        }
        let videoOverride = await MainActor.run { () -> (quality: VideoQuality, codec: VideoCodecFamily)? in
            let o = item.videoRecompressOverride
            item.videoRecompressOverride = nil
            return o
        }
        let preset = activePreset(for: item)
        let urlDL = item.isURLDownloadSource
        await MainActor.run {
            item.status = .processing
            item.compressionProgress = 0
        }
        defer { item.compressionProgress = nil }
        let intendedOutput: URL = {
            if let pr = preset { return pr.outputURL(for: item.sourceURL, mediaType: .video, globalPrefs: prefs, isFromURLDownload: urlDL) }
            return prefs.outputURL(for: item.sourceURL, mediaType: .video, isFromURLDownload: urlDL)
        }()
        noteSelfWrittenOutput(intendedOutput)
        let videoFallback = preset.map { VideoQuality.resolve($0.videoQualityRaw) } ?? prefs.videoQuality
        let sourceURL = item.sourceURL
        let asset = VideoCompressor.makeURLAsset(url: sourceURL)
        let smartQ = preset?.smartQuality ?? prefs.smartQuality
        let removeAudio = preset?.videoRemoveAudio ?? prefs.videoRemoveAudio
        let codec: VideoCodecFamily
        let videoQuality: VideoQuality
        // When Smart Quality is on we also classify the clip (screen recording / camera / generic)
        // so the tier picker can adjust per content type and the results row can show what we saw.
        var smartContentType: VideoContentType? = nil
        var hdrFromSmartQuality = false
        if let o = videoOverride {
            videoQuality = o.quality
            codec = o.codec
        } else {
            codec = preset.map { VideoCodecFamily(rawValue: $0.videoCodecFamilyRaw) ?? .h264 } ?? prefs.videoCodecFamily
            if smartQ {
                let decision = await VideoSmartQuality.decide(asset: asset, fallback: videoFallback)
                videoQuality = decision.quality
                smartContentType = decision.contentType
                hdrFromSmartQuality = decision.isHDR
            } else {
                videoQuality = videoFallback
            }
        }

        // Classification + duration (and HDR when Smart Quality ran) before encoding so rows still show chips if export fails.
        let durationSeconds: Double?
        do {
            let d = try await asset.load(.duration)
            let secs = CMTimeGetSeconds(d)
            durationSeconds = secs.isFinite && secs > 0 ? secs : nil
        } catch {
            durationSeconds = nil
        }
        await MainActor.run {
            item.detectedVideoContentType = smartContentType
            if smartQ {
                item.videoIsHDR = hdrFromSmartQuality
            }
            if let s = durationSeconds {
                item.videoDuration = s
            }
        }

        // Max resolution cap applies whenever enabled — Smart Quality still picks Balanced / High; the cap limits export preset height.
        let capEnabled = preset?.videoMaxResolutionEnabled ?? prefs.videoMaxResolutionEnabled
        let capLines = preset?.videoMaxResolutionLines ?? prefs.videoMaxResolutionLines
        let resolutionCap: Int? = capEnabled ? capLines : nil
        let fpsCapOn = preset?.videoMaxFPSEnabled ?? prefs.videoMaxFPSEnabled
        let fpsCapStored = VideoFPSCapPreset.normalizeStored(preset?.videoMaxFPS ?? prefs.videoMaxFPS)
        let sizeLimitOn = preset?.videoMaxFileSizeEnabled ?? prefs.videoMaxFileSizeEnabled
        let sizeLimitMB: Int? = sizeLimitOn ? (preset?.videoMaxFileSizeMB ?? prefs.videoMaxFileSizeMB) : nil
        CompressionTiming.logReproContext(
            media: "video",
            smartQuality: smartQ,
            extra: "cap=\(resolutionCap.map(String.init) ?? "off") fpsCap=\(fpsCapOn ? String(fpsCapStored) : "off") codec=\(codec.rawValue)"
        )

        let collisionStyle = collisionNamingStyle(for: item)
        let finalURL = OutputPathUniqueness.uniqueOutputURL(
            desired: intendedOutput,
            sourceURL: sourceURL,
            style: collisionStyle,
            customPattern: collisionCustomPattern(for: item)
        )
        // Always a private temp file; `finalizeKeptOutput` picks the free name when it moves it in,
        // so two jobs wanting the same output name can't write into one file.
        let workDir = await Self.makeStagingDirectory(near: finalURL)
        let workURL = workDir
            .appendingPathComponent("dinky_vid_\(UUID().uuidString)")
            .appendingPathExtension(finalURL.pathExtension.isEmpty ? "mp4" : finalURL.pathExtension)
        // Removes a discarded or failed encode; a kept one has already been moved into place.
        defer { try? FileManager.default.removeItem(at: workDir) }
        let replaceOrigin = (preset.map { FilenameHandling(rawValue: $0.filenameHandlingRaw) } ?? prefs.filenameHandling) == .replaceOrigin

        let progressHandler: @Sendable (Float) -> Void = { p in
            Task { @MainActor in
                item.compressionProgress = Double(p)
            }
        }

        do {
            let result = try await CompressionService.shared.compressVideo(
                asset: asset,
                source: item.sourceURL,
                quality: videoQuality,
                codec: codec,
                removeAudio: removeAudio,
                maxResolutionLines: resolutionCap,
                maxFPSEnabled: fpsCapOn,
                storedMaxFPS: fpsCapStored,
                maxFileSizeMB: sizeLimitMB,
                outputURL: workURL,
                videoContentType: smartContentType,
                progressHandler: progressHandler
            )
            // Judge the result before anything happens to the original.
            let outSize = (try? result.outputURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map { Int64($0) }
                ?? result.outputSize
            item.videoDuration = result.videoDuration
            item.detectedVideoContentType = result.videoContentType
            item.videoIsHDR = result.videoIsHDR
            item.missedVideoSizeLimitMB = result.videoMissedSizeLimit ? sizeLimitMB : nil
            // A 10.2 MB video brought under a 10 MB limit is the point, however little it saved.
            let broughtUnderLimit = sizeLimitMB.map {
                let limit = VideoSizeLimit.bytes(fromMB: $0)
                return result.originalSize > limit && outSize <= limit
            } ?? false
            let outcome = CompressionOutcomeDecider.decide(
                originalBytes: result.originalSize,
                outputBytes: outSize,
                minimumSavingsPercent: prefs.minimumSavingsPercent,
                forced: wasForced || broughtUnderLimit
            )
            switch outcome {
            case .zeroGain:
                try? FileManager.default.removeItem(at: result.outputURL)
                item.status = .zeroGain(attemptedSize: outSize)
            case .skipped(let savedPercent):
                try? FileManager.default.removeItem(at: result.outputURL)
                item.status = .skipped(savedPercent: savedPercent, threshold: prefs.minimumSavingsPercent)
            case .keep:
                let fin = try await finalizeKeptOutput(
                    item,
                    produced: result.outputURL,
                    stagedDestination: finalURL
                )
                item.status = .done(outputURL: fin.outputURL,
                                    originalSize: result.originalSize,
                                    outputSize: outSize)
                item.undoSnapshot = CompressionUndoSnapshot(
                    sourceURL: sourceURL,
                    outputURL: fin.outputURL,
                    originalRecoveryURL: fin.originalRecoveryURL,
                    replaceOriginal: replaceOrigin,
                    isURLDownloadSource: urlDL
                )
            }
        } catch VideoCompressionError.alreadyOptimized {
            await MainActor.run {
                item.status = .skipped(savedPercent: nil, threshold: self.prefs.minimumSavingsPercent)
            }
        } catch {
            await MainActor.run { item.status = .failed(error) }
        }
    }

    private func compressAudioItem(_ item: CompressionItem) async {
        let wasForced = await MainActor.run { () -> Bool in
            let f = item.forceCompress
            item.forceCompress = false
            return f
        }
        let preset = activePreset(for: item)
        let urlDL = item.isURLDownloadSource
        await MainActor.run {
            item.status = .processing
            item.compressionProgress = 0
        }
        defer { item.compressionProgress = nil }

        let fallbackFormat = AudioConversionFormat(rawValue: preset?.audioFormatRaw ?? "") ?? prefs.audioConversionFormat
        let fallbackTier = AudioConversionQualityTier.resolve(preset?.audioQualityTierRaw ?? prefs.audioQualityTierRaw)
        let smartQ = preset?.smartQuality ?? prefs.smartQuality

        let sourceURL = item.sourceURL
        let asset = AudioCompressor.makeURLAsset(url: sourceURL)

        var targetFormat = fallbackFormat
        var qualityTier = fallbackTier
        if smartQ {
            let decision = await AudioSmartQuality.decide(asset: asset, userFormat: fallbackFormat, userTier: fallbackTier)
            targetFormat = decision.format
            qualityTier = decision.tier
        }
        if !wasForced, let info = await AudioSmartQuality.sourceInfo(asset: asset),
           AudioSmartQuality.isLossyReencodeWithoutRealSavings(info, format: targetFormat, tier: qualityTier) {
            await MainActor.run {
                item.status = .skipped(savedPercent: nil, threshold: self.prefs.minimumSavingsPercent)
            }
            return
        }

        var intendedOutput: URL = {
            if let pr = preset {
                return pr.outputURL(for: item.sourceURL, mediaType: .audio, globalPrefs: prefs, isFromURLDownload: urlDL)
            }
            return prefs.outputURL(for: item.sourceURL, mediaType: .audio, isFromURLDownload: urlDL)
        }()
        noteSelfWrittenOutput(intendedOutput)
        // Smart Quality may pick a different container than the preset’s stored `audioFormatRaw`.
        let outDir = intendedOutput.deletingLastPathComponent()
        let outStem = intendedOutput.deletingPathExtension().lastPathComponent
        intendedOutput = outDir.appendingPathComponent(outStem).appendingPathExtension(targetFormat.fileExtension)

        let collisionStyle = collisionNamingStyle(for: item)
        let finalURL = OutputPathUniqueness.uniqueOutputURL(
            desired: intendedOutput,
            sourceURL: sourceURL,
            style: collisionStyle,
            customPattern: collisionCustomPattern(for: item)
        )
        // Always a private temp file (see video): `music.mp3` and `music.m4a` both become
        // `music-dinky.m4a`, and converting both at once into that one path corrupted or failed them.
        let workDir = await Self.makeStagingDirectory(near: finalURL)
        let workURL = workDir
            .appendingPathComponent("dinky_aud_\(UUID().uuidString)")
            .appendingPathExtension(targetFormat.fileExtension)
        // Removes a discarded or failed encode; a kept one has already been moved into place.
        defer { try? FileManager.default.removeItem(at: workDir) }

        let replaceOrigin = (preset.map { FilenameHandling(rawValue: $0.filenameHandlingRaw) } ?? prefs.filenameHandling)
            == .replaceOrigin

        let progressHandler: @Sendable (Float) -> Void = { p in
            Task { @MainActor in
                item.compressionProgress = Double(p)
            }
        }

        do {
            let result = try await CompressionService.shared.compressAudio(
                source: item.sourceURL,
                targetFormat: targetFormat,
                qualityTier: qualityTier,
                outputURL: workURL,
                progressHandler: progressHandler
            )
            // Judge the result before anything happens to the original.
            let outSize = (try? result.outputURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map { Int64($0) }
                ?? result.outputSize
            if let d = result.audioDurationSeconds {
                item.videoDuration = d
            }
            let outcome = CompressionOutcomeDecider.decide(
                originalBytes: result.originalSize,
                outputBytes: outSize,
                minimumSavingsPercent: prefs.minimumSavingsPercent,
                forced: wasForced
            )
            switch outcome {
            case .zeroGain:
                try? FileManager.default.removeItem(at: result.outputURL)
                item.status = .zeroGain(attemptedSize: outSize)
            case .skipped(let savedPercent):
                try? FileManager.default.removeItem(at: result.outputURL)
                item.status = .skipped(savedPercent: savedPercent, threshold: prefs.minimumSavingsPercent)
            case .keep:
                let fin = try await finalizeKeptOutput(
                    item,
                    produced: result.outputURL,
                    stagedDestination: finalURL
                )
                item.status = .done(outputURL: fin.outputURL,
                                    originalSize: result.originalSize,
                                    outputSize: outSize)
                item.undoSnapshot = CompressionUndoSnapshot(
                    sourceURL: sourceURL,
                    outputURL: fin.outputURL,
                    originalRecoveryURL: fin.originalRecoveryURL,
                    replaceOriginal: replaceOrigin,
                    isURLDownloadSource: urlDL
                )
            }
        } catch {
            await MainActor.run { item.status = .failed(error) }
        }
    }

    private func copyTimestamp(from source: URL, to dest: URL) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: source.path),
              let date = attrs[.modificationDate] as? Date else { return }
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: dest.path)
    }

    private func copyFinderCommentsIfSettingsAllow(from source: URL, to destination: URL) {
        guard prefs.preserveFinderComments else { return }
        FinderCommentsCopier.copyFinderComment(from: source, to: destination)
    }

    private func sendNotification(count: Int, seconds: Double) {
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                postNotification(count: count, seconds: seconds)
            case .notDetermined:
                let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
                if granted { postNotification(count: count, seconds: seconds) }
            default:
                break
            }
        }
    }

    private func postNotification(count: Int, seconds: Double) {
        let types = presentMediaTypes
        let noun = types.count > 1 ? "files" : (types.first == .pdf ? "PDFs" : (types.first == .video ? "videos" : "images"))
        let body: String
        switch (count, seconds) {
        case (0, _):          body = "Done. Nothing got smaller though."
        case (1, ..<3):       body = "1 \(noun == "files" ? "file" : String(noun.dropLast())), considerably dinky-er."
        case (1, _):          body = "1 \(noun == "files" ? "file" : String(noun.dropLast())). Took a sec, worth it."
        case (2...5, ..<5):   body = "\(count) \(noun). Done before you blinked."
        case (2...5, _):      body = "\(count) \(noun), all shrunk down."
        case (6...20, ..<10): body = "\(count) \(noun) compressed. The internet will thank you."
        case (6...20, _):     body = "\(count) \(noun). Your stuff just got faster."
        default:              body = "\(count) \(noun). That's a lot — all smaller now."
        }
        let content = UNMutableNotificationContent()
        content.title = "Dinky"
        content.body = body
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { error in
            if let error { print("[Dinky] notification error: \(error)") }
        }
    }

    private func playCompletionSound(savedBytes: Int64) {
        let name: String
        switch savedBytes {
        case ..<102_400:   name = "Tink"  // < 100 KB
        case ..<1_048_576: name = "Pop"   // < 1 MB
        case ..<5_242_880: name = "Glass" // < 5 MB
        default:           name = "Hero"  // 5 MB+
        }
        NSSound(named: name)?.play()
    }
}

// MARK: - Root view

struct ContentView: View {
    @EnvironmentObject var prefs: DinkyPreferences
    @EnvironmentObject var updater: UpdateChecker
    @ObservedObject private var diagnostics = DiagnosticsReporter.shared
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var vm: ContentViewModel
    @State private var sidebarVisible = false
    @State private var isDropTargeted  = false
    @State private var idleLoop        = 0
    @State private var selectedIDs: Set<UUID> = []
    @State private var quickLookURL: URL?
    @Environment(\.undoManager) private var undoManager

    /// The selected rows' files: the result when there is one, otherwise the original.
    private var selectedFileURLs: [URL] {
        vm.items.filter { selectedIDs.contains($0.id) }.compactMap { item in
            if case .downloading = item.status { return nil }
            return item.outputURL ?? item.sourceURL
        }
    }

    static func copyToPasteboard(_ urls: [URL]) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls as [NSURL])
    }
    @State private var showingHistory  = false
    @AppStorage("manualModeHintDismissed") private var manualModeHintDismissed = false
    @AppStorage("reviewPromptBelowUpdateDismissed") private var reviewPromptBelowUpdateDismissed = false
    /// Stacked over the batch summary sheet when the user opens skipped / zero-gain / error detail from the summary list.
    @State private var batchSummaryFollowUp: BatchSummaryFollowUpSheet?
    /// First-run (or “always confirm”) sheet before user-initiated files enter the queue.
    @State private var pendingCompressionConfirmation: PendingCompressionConfirmation?

    private enum BatchSummaryFollowUpSheet: Identifiable {
        case zeroGain(itemId: UUID, filename: String, originalSize: Int64, attemptedSize: Int64, isPDF: Bool, pdfOutputMode: PDFOutputMode?)
        case failed(itemId: UUID, filename: String, error: Error)

        var id: UUID {
            switch self {
            case .zeroGain(let itemId, _, _, _, _, _): return itemId
            case .failed(let itemId, _, _): return itemId
            }
        }
    }

    init(prefs: DinkyPreferences, vm: ContentViewModel) {
        self.vm = vm
        // Sync vm's prefs reference on init so it reads the shared UserDefaults instance
        vm.prefs = prefs
    }

    private var pendingItemCount: Int {
        vm.items.filter { if case .pending = $0.status { return true }; return false }.count
    }

    /// Primary CTA for manual mode — matches File ▸ Compress Now (hidden while **Continue** is shown).
    private var showCompressNowCTA: Bool {
        (prefs.manualMode || vm.needsExplicitCompressAfterUndo)
            && pendingItemCount > 0
            && !vm.isProcessing
            && !vm.compressionInterrupted
    }

    /// After **Stop**, resume the remaining pending files (auto or manual).
    private var showContinueCTA: Bool {
        vm.compressionInterrupted && pendingItemCount > 0 && !vm.isProcessing
    }

    private func toggleSidebarVisible() {
        withAnimation(.spring(duration: 0.35)) {
            sidebarVisible.toggle()
        }
    }

    // Merge hover state with the vm phase so DropZoneView stays purely visual
    private var dropPhase: DropZonePhase {
        if isDropTargeted { return .hovering }
        return vm.phase
    }

    /// macOS: preferences live in a `Window` scene (not `Settings`) for unified title bar chrome.
    private func revealPreferences(_ tab: PreferencesTab) {
        UserDefaults.standard.set(tab.rawValue, forKey: PreferencesTab.pendingTabUserDefaultsKey)
        NotificationCenter.default.post(name: .dinkySelectPreferencesTab, object: tab.rawValue)
        openWindow(id: DinkyMacPreferencesWindow.sceneID)
    }

    private func handlePasteFromUser() {
        guard let imp = ClipboardImporter.importFromClipboard() else {
            showPasteAlert(title: S.pasteEmptyTitle, message: S.pasteEmptyMessage)
            return
        }
        switch imp {
        case .localFiles(let urls):
            let queued = Set(vm.items.filter { !$0.status.isTerminal }.map(\.sourceURL.path))
            let fresh = urls.filter { !queued.contains($0.path) }
            guard !fresh.isEmpty else {
                showPasteAlert(title: S.pasteDuplicateTitle, message: S.pasteDuplicateMessage)
                return
            }
            userInitiatedAdd(localURLs: fresh, remoteURLs: [], force: false, presetID: nil)
        case .remoteURL(let url):
            if vm.items.contains(where: { $0.pendingRemoteURL == url }) {
                showPasteAlert(title: S.pasteDuplicateTitle, message: S.pasteDuplicateMessage)
                return
            }
            userInitiatedAdd(localURLs: [], remoteURLs: [url], force: false, presetID: nil)
        }
    }

    private func shouldShowCompressionConfirmation() -> Bool {
        prefs.confirmBeforeEveryCompression
    }

    /// Drop, Open, Dock/Services, Clipboard — not watch folder.
    private func userInitiatedAdd(localURLs: [URL], remoteURLs: [URL], force: Bool, presetID: UUID?) {
        let hasWork = !localURLs.isEmpty || !remoteURLs.isEmpty
        guard hasWork else { return }
        guard shouldShowCompressionConfirmation() else {
            if !localURLs.isEmpty {
                if let presetID {
                    vm.addAndCompress(localURLs, force: force, presetID: presetID)
                } else {
                    vm.addAndCompressWithActivePreset(localURLs, force: force)
                }
            }
            if !remoteURLs.isEmpty {
                vm.queueRemoteDownload(
                    urls: remoteURLs,
                    force: force,
                    presetID: UUID(uuidString: prefs.activePresetID)
                )
            }
            return
        }
        pendingCompressionConfirmation = PendingCompressionConfirmation(
            localURLs: localURLs,
            remoteURLs: remoteURLs,
            force: force,
            presetID: presetID
        )
    }

    private func showPasteAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "OK", comment: "Alert dismiss button."))
        alert.runModal()
    }

    /// Dismisses SwiftUI presentations before `NSApp.reply(toApplicationShouldTerminate:)`.
    private func prepareForQuit() {
        showingHistory = false
        vm.pendingBatchSummary = nil
        batchSummaryFollowUp = nil
        pendingCompressionConfirmation = nil
        vm.pagesToScan = []
        vm.undoErrorMessage = nil
        diagnostics.pendingCrashReport = nil
    }

    /// The first waiting page. Closing its sheet moves on to the next.
    private var pageToScan: Binding<PageImagesRequest?> {
        Binding(
            get: { vm.pagesToScan.first },
            set: { if $0 == nil, !vm.pagesToScan.isEmpty { vm.pagesToScan.removeFirst() } }
        )
    }

    private var isUndoErrorAlertPresented: Binding<Bool> {
        Binding(
            get: { vm.undoErrorMessage != nil },
            set: { if !$0 { vm.undoErrorMessage = nil } }
        )
    }

    private func openBatchSummaryZeroGainDetail(for id: UUID) {
        if let item = vm.items.first(where: { $0.id == id }),
           case .zeroGain(let attempted) = item.status {
            batchSummaryFollowUp = .zeroGain(
                itemId: id,
                filename: item.filename,
                originalSize: item.originalSize,
                attemptedSize: attempted,
                isPDF: item.mediaType == .pdf,
                pdfOutputMode: item.zeroGainPDFOutputMode
            )
            return
        }
        if let row = vm.pendingBatchSummary?.fileRows.first(where: { $0.id == id }),
           case .zeroGain(_, let fn, _, let orig, let att, let isPDF, let raw) = row {
            batchSummaryFollowUp = .zeroGain(
                itemId: id,
                filename: fn,
                originalSize: orig,
                attemptedSize: att,
                isPDF: isPDF,
                pdfOutputMode: raw.flatMap { PDFOutputMode(rawValue: $0) }
            )
        }
    }

    private func openBatchSummaryFailedDetail(for id: UUID) {
        if let item = vm.items.first(where: { $0.id == id }),
           case .failed(let err) = item.status {
            batchSummaryFollowUp = .failed(itemId: id, filename: item.filename, error: err)
            return
        }
        if let row = vm.pendingBatchSummary?.fileRows.first(where: { $0.id == id }),
           case .failed(_, let fn, _, let desc) = row {
            let err = NSError(domain: "Dinky", code: 0, userInfo: [NSLocalizedDescriptionKey: desc])
            batchSummaryFollowUp = .failed(itemId: id, filename: fn, error: err)
        }
    }

    @ViewBuilder
    private func batchSummaryFollowUpSheetContent(_ follow: BatchSummaryFollowUpSheet) -> some View {
        switch follow {
        case .zeroGain(let itemId, let filename, let orig, let att, let isPDF, let mode):
            CompressionZeroGainDetailView(
                filename: filename,
                originalSize: orig,
                attemptedSize: att,
                isPDF: isPDF,
                pdfOutputMode: mode,
                onTryFlattenSmallest: (isPDF && (mode == .preserveStructure || mode == nil)) ? {
                    batchSummaryFollowUp = nil
                    if let item = vm.items.first(where: { $0.id == itemId }) {
                        vm.retryPDFFlattenSmallest(item)
                    }
                } : nil,
                onTryPreserveExperimental: (isPDF && (mode == .preserveStructure || mode == nil)) ? { exp in
                    batchSummaryFollowUp = nil
                    if let item = vm.items.first(where: { $0.id == itemId }) {
                        vm.retryPDFPreserveExperimental(item, mode: exp)
                    }
                } : nil
            )
        case .failed(_, let filename, let error):
            CompressionErrorDetailView(filename: filename, error: error)
        }
    }

    private var manualModeHintBanner: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "hand.tap")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(String(localized: "Manual mode: files stay queued until you tap Compress Now in the toolbar or bottom bar, right-click a row, or use File ▸ Compress Now (\(prefs.shortcut(for: .compressNow).displayString)).", comment: "Manual mode banner; argument is shortcut."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(String(localized: "Got it", comment: "Dismiss manual mode hint.")) {
                manualModeHintDismissed = true
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            Button(String(localized: "Settings…", comment: "Open Settings from banner.")) {
                revealPreferences(.waysToCompress)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .adaptiveGlass(in: RoundedRectangle(cornerRadius: 0, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(localized: "Manual mode is on. Files stay queued until you compress them with Compress Now in the toolbar or bottom bar, the row menu, or File menu Compress Now, \(prefs.shortcut(for: .compressNow).displayString).", comment: "VoiceOver: manual mode banner."))
    }

    /// Split from `body` so the Swift compiler can type-check the main window without timing out.
    private var mainWindowChrome: some View {
        ZStack(alignment: .leading) {
            VStack(spacing: 0) {
                if updater.shouldShow(dismissedVersion: prefs.dismissedUpdateVersion) {
                    VStack(spacing: 8) {
                        UpdateBanner(
                            updater: updater,
                            itemCount: vm.items.count,
                            isProcessing: vm.isProcessing,
                            deferUntilIdle: { work in vm.runWhenIdle(work) }
                        )
                            .environmentObject(prefs)
                        if !reviewPromptBelowUpdateDismissed {
                            ReviewPromptBanner {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    reviewPromptBelowUpdateDismissed = true
                                }
                            }
                        }
                    }
                }
                if prefs.manualMode && !manualModeHintDismissed {
                    manualModeHintBanner
                }
                if vm.isEmpty {
                    DropZoneView(phase: dropPhase, onOpenPanel: openPanel, onPaste: handlePasteFromUser, onLoop: { idleLoop += 1 })
                } else {
                    resultsList
                }
                bottomBar
            }
            .animation(.easeInOut(duration: 0.25), value: updater.availableVersion)
            .onDrop(of: [.fileURL, .url], isTargeted: $isDropTargeted, perform: handleDrop)

            if sidebarVisible && !vm.isProcessing {
                GeometryReader { geo in
                    VStack {
                        SidebarView(
                            selectedFormat: Binding(
                                get: { vm.selectedFormat },
                                set: {
                                    vm.selectedFormat = $0
                                    prefs.defaultFormat = $0
                                }
                            ),
                            openPreferences: revealPreferences
                        )
                        .environmentObject(prefs)
                        .frame(maxHeight: geo.size.height - 60)
                        Spacer()
                    }
                    .padding(12)
                }
                .transition(.asymmetric(
                    insertion: .move(edge: .leading).combined(with: .opacity),
                    removal:   .move(edge: .leading).combined(with: .opacity)
                ))
            }
        }
        .frame(minWidth: 440, minHeight: 440)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    toggleSidebarVisible()
                } label: {
                    Label(String(localized: "Format & options", comment: "Toolbar: show or hide compression sidebar."), systemImage: "sidebar.left")
                        .symbolVariant(sidebarVisible ? .fill : .none)
                }
                .help(sidebarVisible ? String(localized: "Hide format, quality, and output options", comment: "Toolbar tooltip.") : String(localized: "Show format, quality, and output options", comment: "Toolbar tooltip."))
                .accessibilityLabel(sidebarVisible ? String(localized: "Hide format sidebar", comment: "VoiceOver.") : String(localized: "Show format sidebar", comment: "VoiceOver."))
            }
            if showCompressNowCTA {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        vm.compress()
                    } label: {
                        Label(String(localized: "Compress Now", comment: "Toolbar: run queued compression."), systemImage: "arrow.triangle.2.circlepath")
                    }
                    .help(String(localized: "Run compression on queued files (\(prefs.shortcut(for: .compressNow).displayString))", comment: "Toolbar: Compress Now help; argument is shortcut."))
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dinkyPrepareQuit)) { _ in prepareForQuit() }
    }

    var body: some View {
        mainWindowChrome
        .onReceive(NotificationCenter.default.publisher(for: .dinkyOpenPanel)) { _ in openPanel() }
        .onReceive(NotificationCenter.default.publisher(for: .dinkyOpenFiles)) { note in
            guard let urls = note.object as? [URL] else { return }
            userInitiatedAdd(localURLs: urls, remoteURLs: [], force: false, presetID: nil)
        }
        .onReceive(NotificationCenter.default.publisher(for: .dinkyPasteClipboard)) { _ in
            handlePasteFromUser()
        }
        // Plain ⌘V (Edit › Paste) works too, not just the Clipboard Compress shortcut. Text fields
        // in the sidebar still get their own paste first.
        .onPasteCommand(of: [.fileURL, .png, .tiff, .url, .plainText]) { _ in
            handlePasteFromUser()
        }
        .onAppear { vm.undoManager = undoManager }
        .onChange(of: undoManager) { _, manager in vm.undoManager = manager }
        .onReceive(NotificationCenter.default.publisher(for: .dinkyClearAll)) { _ in
            vm.clear()
            selectedIDs = []
        }
        .onReceive(NotificationCenter.default.publisher(for: .dinkyToggleSidebar)) { _ in
            toggleSidebarVisible()
        }
        .onReceive(NotificationCenter.default.publisher(for: .dinkyDeleteSelectedRows)) { _ in
            vm.removeSelection(with: selectedIDs)
        }
        .onReceive(NotificationCenter.default.publisher(for: .dinkyStartCompression)) { _ in
            vm.compress()
        }
        .onReceive(NotificationCenter.default.publisher(for: .dinkyShowHistory)) { _ in
            showingHistory = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .dinkyShowLastBatchSummary)) { _ in
            vm.showLastBatchSummary()
        }
        .sheet(isPresented: $showingHistory) {
            HistorySheet(
                onOpenSessionSummary: { record in
                    guard let data = record.batchSummaryData,
                          let summary = try? JSONDecoder().decode(CompressionBatchSummary.self, from: data)
                    else { return }
                    showingHistory = false
                    vm.presentHistoricalBatchSummary(summary)
                }
            )
            .environmentObject(prefs)
        }
        .sheet(item: $vm.pendingBatchSummary) { summary in
            BatchCompletionSummarySheet(
                summary: summary,
                supportsUndo: vm.pendingBatchSummarySupportsUndo,
                openPreferences: revealPreferences,
                onUndoAll: { vm.undoAllCompressibleDone() },
                onUndoItem: { id in
                    if let item = vm.items.first(where: { $0.id == id }) {
                        vm.undoCompression(item)
                    }
                },
                onQueueCompress: { id in
                    if let item = vm.items.first(where: { $0.id == id }) {
                        vm.forceCompress(item)
                    }
                },
                onOpenZeroGainDetail: { openBatchSummaryZeroGainDetail(for: $0) },
                onOpenFailedDetail: { openBatchSummaryFailedDetail(for: $0) },
                onPDFFlattenSmallest: { id in
                    if let item = vm.items.first(where: { $0.id == id }) {
                        vm.retryPDFFlattenSmallest(item)
                    }
                },
                onPDFPreserveExperimental: { id, mode in
                    if let item = vm.items.first(where: { $0.id == id }) {
                        vm.retryPDFPreserveExperimental(item, mode: mode)
                    }
                }
            )
        }
        .sheet(item: $batchSummaryFollowUp) { follow in
            batchSummaryFollowUpSheetContent(follow)
        }
        .sheet(item: $pendingCompressionConfirmation) { pending in
            CompressionConfirmationSheet(
                selectedFormat: Binding(
                    get: { vm.selectedFormat },
                    set: { vm.selectedFormat = $0 }
                ),
                localURLs: pending.localURLs,
                remoteURLs: pending.remoteURLs,
                openPreferences: revealPreferences,
                onCancel: { pendingCompressionConfirmation = nil },
                onContinue: {
                    let batchPresetID = UUID(uuidString: prefs.activePresetID)
                    if !pending.localURLs.isEmpty {
                        vm.addAndCompressWithActivePreset(pending.localURLs, force: pending.force)
                    }
                    if !pending.remoteURLs.isEmpty {
                        vm.queueRemoteDownload(urls: pending.remoteURLs, force: pending.force, presetID: batchPresetID)
                    }
                    pendingCompressionConfirmation = nil
                }
            )
            .environmentObject(prefs)
        }
        .sheet(item: pageToScan) { request in
            PageImagesSheet(request: request) { vm.addDownloadedImages($0, request: request) }
        }
        .onChange(of: vm.pendingBatchSummary?.id) { _, newId in
            if newId == nil {
                vm.onBatchSummaryDismissed()
            }
        }
        .alert(
            String(localized: "Couldn’t undo", comment: "Undo error alert title."),
            isPresented: isUndoErrorAlertPresented
        ) {
            Button(String(localized: "OK", comment: "Alert dismiss.")) {
                vm.undoErrorMessage = nil
            }
        } message: {
            Text(vm.undoErrorMessage ?? "")
        }
        .onReceive(NotificationCenter.default.publisher(for: .dinkyCheckUpdates)) { _ in
            Task {
                let result = await updater.check(manual: true)
                presentManualUpdateResult(result, updater: updater)
            }
        }
        .onAppear {
            URLDownloader.sweepOldDownloads()
            prefs.reconcileSidebarSectionsForSimpleModeIfNeeded()
            vm.reconcileBookmarksAndUpdateFolderWatcher()
            // Next turn, so this view's notification observers are attached before queued
            // open-files / paste work posts to them.
            DispatchQueue.main.async { DockPresenceManager.mainWindowDidAppear() }
        }
        .task {
            await updater.check()
        }
        .sheet(item: $diagnostics.pendingCrashReport) { report in
            PostCrashReportSheet(report: report, diagnostics: diagnostics)
        }
    }

    // MARK: - Results list

    private var resultsList: some View {
        List(vm.items, id: \.id, selection: $selectedIDs) { item in
            ResultsRowView(
                item: item,
                selectedFormat: vm.selectedFormat,
                showBottomDivider: item.id != vm.items.last?.id,
                onForceCompress: { vm.forceCompress(item) },
                onCancelDownload: { vm.remove(item) },
                onPDFFlattenSmallestRetry: { vm.retryPDFFlattenSmallest(item) },
                onPDFPreserveExperimentalRetry: { vm.retryPDFPreserveExperimental(item, mode: $0) }
            )
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .onTapGesture(count: 2) {
                    if case .downloading = item.status { return }
                    let url = item.outputURL ?? item.sourceURL
                    NSWorkspace.shared.open(url)
                }
                .onDrag {
                    if case .downloading = item.status { return NSItemProvider() }
                    let url = item.outputURL ?? item.sourceURL
                    return NSItemProvider(contentsOf: url) ?? NSItemProvider()
                }
                .contextMenu {
                    if case .processing = item.status {
                        EmptyView()
                    } else if case .downloading = item.status {
                        Button {
                            vm.remove(item)
                        } label: {
                            Label(String(localized: "Cancel Download", comment: "Context menu."), systemImage: "xmark.circle")
                        }
                    } else if case .pending = item.status {
                        let targets = selectedIDs.contains(item.id)
                            ? vm.items.filter { selectedIDs.contains($0.id) }
                            : [item]
                        if item.mediaType == .image {
                            Button { vm.compressItems(targets, format: .webp) } label: {
                                Label(String(localized: "Compress as WebP", comment: "Context menu."), systemImage: "photo")
                            }
                            Button { vm.compressItems(targets, format: .avif) } label: {
                                Label(String(localized: "Compress as AVIF", comment: "Context menu."), systemImage: "photo")
                            }
                            Button { vm.compressItems(targets, format: .png) } label: {
                                Label(String(localized: "Compress as PNG", comment: "Context menu."), systemImage: "photo")
                            }
                            Button { vm.compressItems(targets, format: .heic) } label: {
                                Label(String(localized: "Compress as HEIC", comment: "Context menu."), systemImage: "photo")
                            }
                            Button { vm.compressItems(targets, format: .jpeg) } label: {
                                Label(String(localized: "Compress as JPEG", comment: "Context menu."), systemImage: "photo")
                            }
                            Divider()
                        }
                        if item.mediaType == .pdf, vm.effectivePDFOutputMode(for: item) == .flattenPages {
                            Button { vm.queuePDFCompressAtQuality(targets, quality: .low) } label: {
                                Label(String(localized: "Compress PDF at Low", comment: "Context menu PDF quality."), systemImage: "doc")
                            }
                            Button { vm.queuePDFCompressAtQuality(targets, quality: .medium) } label: {
                                Label(String(localized: "Compress PDF at Medium", comment: "Context menu PDF quality."), systemImage: "doc")
                            }
                            Button { vm.queuePDFCompressAtQuality(targets, quality: .high) } label: {
                                Label(String(localized: "Compress PDF at High", comment: "Context menu PDF quality."), systemImage: "doc")
                            }
                            Divider()
                        }
                        if item.mediaType == .video {
                            Menu {
                                Button(VideoQuality.medium.displayName) { vm.queueVideoCompress(targets, quality: .medium, codec: .h264) }
                                Button(VideoQuality.high.displayName)   { vm.queueVideoCompress(targets, quality: .high,   codec: .h264) }
                            } label: {
                                Label(String(localized: "Compress H.264", comment: "Video codec menu."), systemImage: "film")
                            }
                            Menu {
                                Button(VideoQuality.medium.displayName) { vm.queueVideoCompress(targets, quality: .medium, codec: .hevc) }
                                Button(VideoQuality.high.displayName)   { vm.queueVideoCompress(targets, quality: .high,   codec: .hevc) }
                            } label: {
                                Label(String(localized: "Compress H.265 (HEVC)", comment: "Video codec menu."), systemImage: "film")
                            }
                            Divider()
                        }
                    } else {
                        let finished: [CompressionItem] = selectedIDs.contains(item.id)
                            ? vm.items.filter { selectedIDs.contains($0.id) && $0.status.isTerminal }
                            : [item]
                        let outputs = finished.compactMap(\.outputURL)
                        if !outputs.isEmpty {
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting(outputs)
                            } label: {
                                Label(String(localized: "Show in Finder", comment: "Button to reveal output in Finder."), systemImage: "folder")
                            }
                            Button {
                                Self.copyToPasteboard(outputs)
                            } label: {
                                Label(String(localized: "Copy", comment: "Context menu: copy compressed files to the clipboard."), systemImage: "doc.on.doc")
                            }
                            Divider()
                        }
                        let undoTargets: [CompressionItem] = {
                            if selectedIDs.contains(item.id) {
                                return vm.items.filter { selectedIDs.contains($0.id) && $0.undoSnapshot != nil }
                            }
                            return item.undoSnapshot != nil ? [item] : []
                        }()
                        if !undoTargets.isEmpty {
                            Button {
                                for t in undoTargets.reversed() {
                                    vm.undoCompression(t)
                                }
                            } label: {
                                if undoTargets.count == 1 {
                                    Label(String(localized: "Undo compression", comment: "Context menu: revert one compression."), systemImage: "arrow.uturn.backward")
                                } else {
                                    Label(String.localizedStringWithFormat(
                                        String(localized: "Undo %lld compressions", comment: "Context menu: revert multiple compressions."),
                                        Int64(undoTargets.count)
                                    ), systemImage: "arrow.uturn.backward")
                                }
                            }
                            Divider()
                        }
                        if case .skipped = item.status {
                            Button { vm.forceCompress(item) } label: {
                                Label(String(localized: "Compress Anyway", comment: "Context menu."), systemImage: "arrow.clockwise")
                            }
                            Divider()
                        }
                        if item.mediaType == .image {
                            Button { finished.filter { $0.mediaType == .image }.forEach { vm.recompress($0, as: .webp) } } label: {
                                Label(String(localized: "Re-compress as WebP", comment: "Context menu."), systemImage: "photo")
                            }
                            Button { finished.filter { $0.mediaType == .image }.forEach { vm.recompress($0, as: .avif) } } label: {
                                Label(String(localized: "Re-compress as AVIF", comment: "Context menu."), systemImage: "photo")
                            }
                            Button { finished.filter { $0.mediaType == .image }.forEach { vm.recompress($0, as: .png) } } label: {
                                Label(String(localized: "Re-compress as PNG", comment: "Context menu."), systemImage: "photo")
                            }
                            Button { finished.filter { $0.mediaType == .image }.forEach { vm.recompress($0, as: .heic) } } label: {
                                Label(String(localized: "Re-compress as HEIC", comment: "Context menu."), systemImage: "photo")
                            }
                            Button { finished.filter { $0.mediaType == .image }.forEach { vm.recompress($0, as: .jpeg) } } label: {
                                Label(String(localized: "Re-compress as JPEG", comment: "Context menu."), systemImage: "photo")
                            }
                            Divider()
                        }
                        if item.mediaType == .pdf, vm.effectivePDFOutputMode(for: item) == .flattenPages {
                            Button { finished.filter { $0.mediaType == .pdf }.forEach { vm.recompressPDF($0, quality: .low) } } label: {
                                Label(String(localized: "Re-compress PDF at Low", comment: "Context menu."), systemImage: "doc")
                            }
                            Button { finished.filter { $0.mediaType == .pdf }.forEach { vm.recompressPDF($0, quality: .medium) } } label: {
                                Label(String(localized: "Re-compress PDF at Medium", comment: "Context menu."), systemImage: "doc")
                            }
                            Button { finished.filter { $0.mediaType == .pdf }.forEach { vm.recompressPDF($0, quality: .high) } } label: {
                                Label(String(localized: "Re-compress PDF at High", comment: "Context menu."), systemImage: "doc")
                            }
                            Divider()
                        }
                        if item.mediaType == .video {
                            Menu {
                                Button(VideoQuality.medium.displayName) { finished.filter { $0.mediaType == .video }.forEach { vm.recompressVideo($0, quality: .medium, codec: .h264) } }
                                Button(VideoQuality.high.displayName)   { finished.filter { $0.mediaType == .video }.forEach { vm.recompressVideo($0, quality: .high,   codec: .h264) } }
                            } label: {
                                Label(String(localized: "Re-compress H.264", comment: "Video codec menu."), systemImage: "film")
                            }
                            Menu {
                                Button(VideoQuality.medium.displayName) { finished.filter { $0.mediaType == .video }.forEach { vm.recompressVideo($0, quality: .medium, codec: .hevc) } }
                                Button(VideoQuality.high.displayName)   { finished.filter { $0.mediaType == .video }.forEach { vm.recompressVideo($0, quality: .high,   codec: .hevc) } }
                            } label: {
                                Label(String(localized: "Re-compress H.265 (HEVC)", comment: "Video codec menu."), systemImage: "film")
                            }
                            Divider()
                        }
                    }
                    Button {
                        vm.remove(item)
                    } label: {
                        Label(String(localized: "Remove", comment: "Context menu: remove row."), systemImage: "trash")
                    }
                    Divider()
                    Button(role: .destructive) {
                        vm.clear()
                    } label: {
                        Label(String(localized: "Clear All", comment: "Context menu: clear list."), systemImage: "trash.fill")
                    }
                }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        // ⌘C copies the selected results as files, ready to paste into Finder, Mail, Figma…
        .onCopyCommand {
            selectedFileURLs.compactMap { NSItemProvider(contentsOf: $0) }
        }
        // Space opens Quick Look on the selection, like Finder.
        .onKeyPress(.space) {
            guard let first = selectedFileURLs.first else { return .ignored }
            quickLookURL = first
            return .handled
        }
        .quickLookPreview($quickLookURL, in: selectedFileURLs)
        .onChange(of: vm.isEmpty) { _, isEmpty in
            if isEmpty { selectedIDs = [] }
        }
        .onChange(of: vm.items.map(\.id)) { _, _ in
            let valid = Set(vm.items.map(\.id))
            selectedIDs = selectedIDs.filter(valid.contains)
        }
    }

    // MARK: - Bottom bar

    private var bottomBar: some View {
        HStack(alignment: .center, spacing: 12) {
            if showCompressNowCTA {
                Button {
                    vm.compress()
                } label: {
                    Text(String(localized: "Compress Now (\(prefs.shortcut(for: .compressNow).displayString))", comment: "Bottom bar: run queue; argument is shortcut."))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .help(String(localized: "Run compression on queued files", comment: "Bottom bar button help."))
            }

            if showContinueCTA {
                Button {
                    vm.compress()
                } label: {
                    Text(String(localized: "Continue", comment: "Bottom bar: resume queue after Stop."))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .help(String(localized: "Resume compressing files that are still waiting.", comment: "Bottom bar: Continue help."))
            }

            Text(statusText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(vm.isEmpty ? .center : .leading)
                .frame(maxWidth: .infinity, alignment: vm.isEmpty ? .center : .leading)
                .animation(.easeInOut, value: vm.phase)
                .animation(.easeInOut, value: vm.notice)

            if vm.isProcessing {
                Button {
                    vm.stopCompression()
                } label: {
                    Text(String(localized: "Stop", comment: "Bottom bar: cancel in-flight compression."))
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
                .help(String(localized: "Stop after current work winds down; remaining files stay queued. Use Continue to resume.", comment: "Bottom bar: Stop help."))
            }

            if !vm.isEmpty {
                Button(String(localized: "Clear All", comment: "Bottom bar: clear list.")) { vm.clear() }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .adaptiveGlass(in: RoundedRectangle(cornerRadius: 0, style: .continuous))
    }

    private var statusText: String {
        if let notice = vm.notice { return notice }
        switch vm.phase {
        case .idle:       return S.dropIdle(loop: idleLoop)
        case .hovering:   return S.dropHover
        case .processing: return vm.items.count >= 10 ? S.processBig : S.processBatch
        case .done:
            let skipped = vm.items.filter {
                if case .skipped  = $0.status { return true }
                if case .zeroGain = $0.status { return true }
                return false
            }.count
            let done = vm.items.filter { if case .done = $0.status { return true }; return false }.count
            let failed = vm.items.contains { if case .failed = $0.status { return true }; return false }
            if failed { return S.doneWithFailures }
            return (skipped > 0 && done > 0) ? S.doneMixed : S.doneGood
        }
    }

    // MARK: - Drop handling (reliable macOS URL extraction)

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let force = NSEvent.modifierFlags.contains(.option)
        DroppedItemsReader.read(providers) { collected, remoteURLs, unsupported in
            if !unsupported.isEmpty { vm.showNotice(S.skippedUnsupported(unsupported)) }
            if collected.isEmpty, remoteURLs.isEmpty { return }
            userInitiatedAdd(localURLs: collected, remoteURLs: remoteURLs, force: force, presetID: nil)
        }
        return true
    }

    // MARK: - Open panel

    private func openPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories    = true
        panel.allowedContentTypes     = [.jpeg, .png, .webP, .heic, .heif, .image, .pdf, .mpeg4Movie, .quickTimeMovie, .movie, .audio]
        if panel.runModal() == .OK {
            // A chosen folder becomes the files inside it, same as dropping one.
            let files = panel.urls.flatMap(DroppedItemsReader.expandAndFilter)
            userInitiatedAdd(localURLs: files, remoteURLs: [], force: false, presetID: nil)
        }
    }
}

// MARK: - Manual update check alerts

/// Shows a short native dialog in response to the user explicitly picking
/// `Dinky › Check for Updates…`. Automatic launch-time checks stay silent.
@MainActor
private func presentManualUpdateResult(_ result: UpdateChecker.CheckResult,
                                       updater: UpdateChecker) {
    let alert = NSAlert()
    alert.alertStyle = .informational

    switch result {
    case .updateAvailable(let version):
        alert.messageText = "A newer dinky has dropped."
        alert.informativeText = String(localized: "Version \(version) is out. You’re on \(currentAppVersion()). Want it?", comment: "Manual update alert; arguments are new and current version.")
        alert.addButton(withTitle: String(localized: "Install Update", comment: "Manual update alert."))
        alert.addButton(withTitle: String(localized: "What’s new", comment: "Manual update alert."))
        alert.addButton(withTitle: String(localized: "Maybe later", comment: "Manual update alert."))

        // If the user already kicked off an install (e.g. hit Install Update twice),
        // don't stack another Task on top — downloadAndInstall guards against this too,
        // but skipping the alert avoids the confusing "keep popping up" appearance.
        guard case .idle = updater.installState else { return }
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            Task { await updater.downloadAndInstall() }
        } else if response == .alertSecondButtonReturn, let url = updater.releaseURL {
            NSWorkspace.shared.open(url)
        }

    case .updateAvailableMissingAsset(let version):
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Update is published but not installable yet.", comment: "Manual update: release exists but missing downloadable asset.")
        alert.informativeText = String(localized: "Version \(version) is on GitHub, but this release doesn't include a zip or DMG yet. Try again in a minute, or open the release page.", comment: "Manual update: missing release assets; argument is version.")
        alert.addButton(withTitle: String(localized: "What’s new", comment: "Manual update alert: open release page."))
        alert.addButton(withTitle: String(localized: "OK", comment: "Alert dismiss."))
        if alert.runModal() == .alertFirstButtonReturn, let url = updater.releaseURL {
            NSWorkspace.shared.open(url)
        }

    case .upToDate:
        alert.messageText = String(localized: "All caught up.", comment: "Manual update: no update available.")
        alert.informativeText = String(localized: "You’re on Dinky \(currentAppVersion()) — the latest and dinkyest.", comment: "Manual update: up to date; argument is version.")
        alert.addButton(withTitle: String(localized: "Nice", comment: "Dismiss up-to-date alert."))
        alert.runModal()

    case .failed:
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Couldn’t phone home.", comment: "Manual update: network error title.")
        alert.informativeText = String(localized: "Dinky couldn’t reach GitHub. Probably the internet. Try again in a sec?", comment: "Manual update: network error detail.")
        alert.addButton(withTitle: String(localized: "OK", comment: "Alert dismiss."))
        alert.runModal()
    }
}

private func currentAppVersion() -> String {
    Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
}
