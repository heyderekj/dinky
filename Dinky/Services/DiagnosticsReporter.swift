import AppKit
import Combine
import Foundation
import MetricKit

// MARK: - Crash report model

/// Shown after an unclean exit and/or when MetricKit delivers crash diagnostics.
struct CrashReport: Identifiable, Equatable {
    let id = UUID()
    var subtitle: String
    var metricKitSummary: String?
}

// MARK: - Reporter

/// Crash sentinel + MetricKit subscriber + pre-filled `mailto:` / GitHub issue URLs.
@MainActor
final class DiagnosticsReporter: NSObject, ObservableObject {
    static let shared = DiagnosticsReporter()

    @Published var pendingCrashReport: CrashReport?

    private var monitoringStarted = false
    private var metricKitSubscribed = false

    private static let sentinelName = ".crash_sentinel"
    private static let diagnosticsFileName = "diagnostics.json"
    private static let crashReportingEnabledKey = "crashReportingEnabled"

    private var appSupportDinkyURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Dinky", isDirectory: true)
    }

    private var sentinelURL: URL {
        appSupportDinkyURL.appendingPathComponent(Self.sentinelName)
    }

    private var diagnosticsJSONURL: URL {
        appSupportDinkyURL.appendingPathComponent(Self.diagnosticsFileName)
    }

    func startMonitoring() {
        guard !monitoringStarted else { return }
        monitoringStarted = true

        try? FileManager.default.createDirectory(at: appSupportDinkyURL, withIntermediateDirectories: true)

        // Debug builds leave the sentinel alone entirely. Stopping a run in Xcode kills the app
        // without a clean quit, and Debug and Release share this folder, so a sentinel written by
        // a Debug run used to show up as a "crash" the next time the installed app opened.
        #if !DEBUG
        if let launchedAt = previousSessionStart() {
            // macOS writes a crash report for every real crash, and sometimes a hang report when
            // a frozen app is force quit. Attach it when there is one. Without one, still ask:
            // a freeze that ended in Force Quit is worth hearing about, and only the person knows.
            let subtitle: String
            let summary: String?
            if let log = CrashLogFinder.newestLog(since: launchedAt) {
                subtitle = String(localized: "The previous session ended unexpectedly. Nothing is uploaded automatically — choose an option below if you’d like to share details.", comment: "Post-crash prompt subtitle after unclean quit.")
                summary = log.summary
            } else {
                subtitle = String(localized: "Dinky didn’t quit normally last time, and macOS didn’t record a crash. If it froze and you had to force quit it, tell us what you were doing. Nothing is uploaded automatically.", comment: "Post-crash prompt subtitle after unclean quit with no macOS crash report.")
                summary = nil
            }
            pendingCrashReport = CrashReport(subtitle: subtitle, metricKitSummary: summary)
        }
        writeSentinel()
        #endif

        applyCrashReportingPreference()
    }

    /// When the session that left the sentinel started, or `nil` if the last quit was clean.
    /// Older builds wrote an empty file; its creation date is the launch time.
    private func previousSessionStart() -> Date? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sentinelURL.path) else { return nil }
        if let data = try? Data(contentsOf: sentinelURL),
           let info = try? JSONDecoder().decode(SentinelInfo.self, from: data) {
            return info.launchedAt
        }
        let attrs = try? fm.attributesOfItem(atPath: sentinelURL.path)
        return (attrs?[.creationDate] as? Date) ?? Date().addingTimeInterval(-7 * 86_400)
    }

    private func writeSentinel() {
        let info = SentinelInfo(launchedAt: Date())
        let data = (try? JSONEncoder().encode(info)) ?? Data()
        FileManager.default.createFile(atPath: sentinelURL.path, contents: data, attributes: nil)
    }

    private struct SentinelInfo: Codable {
        var launchedAt: Date
    }

    func clearSentinel() {
        try? FileManager.default.removeItem(at: sentinelURL)
    }

    func dismissPendingReport() {
        pendingCrashReport = nil
    }

    /// Whether the in-app opt-in for MetricKit crash diagnostics is on. Reads `UserDefaults`
    /// directly so this reporter doesn't depend on the `DinkyPreferences` instance lifecycle.
    var isCrashReportingEnabled: Bool {
        UserDefaults.standard.bool(forKey: Self.crashReportingEnabledKey)
    }

    /// Subscribe / unsubscribe from MetricKit to match the user's in-app opt-in.
    /// Safe to call repeatedly — the actual `add`/`remove` only fires when state changes.
    func applyCrashReportingPreference() {
        let shouldSubscribe = isCrashReportingEnabled
        if shouldSubscribe, !metricKitSubscribed {
            MXMetricManager.shared.add(self)
            metricKitSubscribed = true
        } else if !shouldSubscribe, metricKitSubscribed {
            MXMetricManager.shared.remove(self)
            metricKitSubscribed = false
        }
    }

    // MARK: - Post-crash URLs

    private static let urlBodyThreshold = 1800

    func postCrashEmailURL(for report: CrashReport) -> URL {
        let crashExtra = Self.crashExtraBody(for: report)
        let fullBody = Self.diagnosticContextBlock() + crashExtra
        let extraBody: String
        if fullBody.count > Self.urlBodyThreshold {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(fullBody, forType: .string)
            extraBody = String(localized: "Full crash details copied to your clipboard — paste here.\n\n", comment: "Email body fallback when crash text is too long for a URL.")
        } else {
            extraBody = crashExtra
        }
        return Self.emailURL(subject: String(localized: "Crash report — Dinky", comment: "Email subject for crash report."), extraBody: extraBody)
    }

    func postCrashGitHubURL(for report: CrashReport) -> URL {
        let crashExtra = Self.crashExtraBody(for: report)
        let fullBody = Self.diagnosticContextBlock() + "## What happened\n\n" + crashExtra + "\n\n## Steps to reproduce\n\n1. \n\n"
        let extraBody: String
        if fullBody.count > Self.urlBodyThreshold {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(fullBody, forType: .string)
            extraBody = String(localized: "Full crash details copied to your clipboard — paste here.\n\n", comment: "GitHub issue body fallback when crash text is too long for a URL.")
        } else {
            extraBody = crashExtra
        }
        return Self.githubIssueURL(title: String(localized: "Crash — Dinky", comment: "GitHub issue title for crash report."), extraBody: extraBody)
    }

    private static func crashExtraBody(for report: CrashReport) -> String {
        if let s = report.metricKitSummary, !s.isEmpty {
            return "## Apple diagnostic summary\n\n\(s)\n\n"
        }
        return String(localized: "Previous session ended without a normal quit, and macOS recorded no crash report for it (a force quit, restart or power loss leaves none). If Dinky froze, what were you doing when it did?\n\n", comment: "Crash body note when no macOS crash report or MetricKit summary is available.")
    }

    // MARK: - Shared diagnostic text + URL builders

    /// Shared context for mail and GitHub pre-fill (version, OS, date).
    static func diagnosticContextBlock() -> String {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osString = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        let date = ISO8601DateFormatter().string(from: Date())
        return """
        App: Dinky v\(ver) (build \(build))
        macOS: \(osString)
        Date: \(date)
        \(watchSettingsSummary())


        """
    }

    /// Watch-folder and originals settings, without any paths — the usual suspects when "a file
    /// disappeared" or "nothing happened".
    static func watchSettingsSummary(_ d: UserDefaults = .standard) -> String {
        func dirExists(_ path: String) -> Bool {
            var isDir: ObjCBool = false
            return !path.isEmpty && FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
        let globalOn = d.bool(forKey: "folderWatchEnabled")
        let globalFound = dirExists(d.string(forKey: "watchedFolderPath") ?? "")
        let presets = (d.data(forKey: "savedPresetsData"))
            .flatMap { try? JSONDecoder().decode([CompressionPreset].self, from: $0) } ?? []
        let presetWatches = presets.filter { $0.watchFolderEnabled && $0.watchFolderModeRaw == "unique" }
        let presetFound = presetWatches.filter { dirExists($0.watchFolderPath) }.count
        let general = OriginalsAction(rawValue: d.string(forKey: "originalsAction") ?? "") ?? .keep
        let watchPolicy = WatchOriginalsPolicy(storedRawValue: d.string(forKey: "watchOriginalsAction"))
        let activePreset = !(d.string(forKey: "activePresetID") ?? "").isEmpty
        let minSavings = d.object(forKey: "minimumSavingsPercent") as? Int ?? 2
        return """
        Watch: global \(globalOn ? "on" : "off")\(globalOn ? (globalFound ? " (folder found)" : " (folder NOT found)") : ""), \
        preset folders \(presetWatches.count) (\(presetFound) found)
        Originals: general \(general.rawValue), watch \(watchPolicy.storedRawValue) → \(watchPolicy.resolved(general: general).rawValue)
        Active preset: \(activePreset ? "yes" : "no"), manual mode: \(d.bool(forKey: "manualMode") ? "on" : "off"), min savings: \(minSavings)%
        """
    }

    /// Pre-filled email to support. `extraBody` is appended after the diagnostic block.
    static func emailURL(subject: String, extraBody: String = "") -> URL {
        let body = diagnosticContextBlock() + extraBody
        guard var components = URLComponents(string: "mailto:\(S.supportEmail)") else {
            return URL(string: "mailto:\(S.supportEmail)")!
        }
        components.queryItems = [
            URLQueryItem(name: "subject", value: subject),
            URLQueryItem(name: "body", value: body),
        ]
        return components.url ?? URL(string: "mailto:\(S.supportEmail)")!
    }

    /// Pre-filled new GitHub issue. `extraBody` is appended after a short template.
    static func githubIssueURL(title: String, extraBody: String = "") -> URL {
        let body =
            diagnosticContextBlock()
            + "## What happened\n\n"
            + extraBody
            + "\n\n## Steps to reproduce\n\n1. \n\n"
        var components = URLComponents(string: "https://github.com/heyderekj/dinky/issues/new")!
        components.queryItems = [
            URLQueryItem(name: "title", value: title),
            URLQueryItem(name: "body", value: body),
        ]
        return components.url ?? URL(string: "https://github.com/heyderekj/dinky/issues/new")!
    }

    // MARK: - MetricKit payloads

    private func ingestDiagnosticPayloads(_ payloads: [MXDiagnosticPayload]) {
        savePayloadsJSON(payloads)

        var crashSummaries: [String] = []
        for payload in payloads {
            guard let crashes = payload.crashDiagnostics else { continue }
            for c in crashes {
                crashSummaries.append(summarizeCrashDiagnostic(c))
            }
        }
        guard !crashSummaries.isEmpty else { return }

        let combined = crashSummaries.joined(separator: "\n\n---\n\n")

        if var report = pendingCrashReport {
            report.metricKitSummary = combined
            pendingCrashReport = report
        } else {
            pendingCrashReport = CrashReport(
                subtitle: String(localized: "Crash diagnostics from Apple are available for this device. Nothing was sent automatically — use the buttons below if you want to share them.", comment: "Post-crash prompt when MetricKit data arrives."),
                metricKitSummary: combined
            )
        }
    }

    private func summarizeCrashDiagnostic(_ diagnostic: MXCrashDiagnostic) -> String {
        let data = diagnostic.callStackTree.jsonRepresentation()
        if let s = String(data: data, encoding: .utf8) {
            let truncated = String(s.prefix(8000))
            return String(localized: "Call stack tree (JSON, truncated):\n\(truncated)", comment: "MetricKit crash export header plus JSON; keep newline.")
        }
        return String(describing: diagnostic)
    }

    private func savePayloadsJSON(_ payloads: [MXDiagnosticPayload]) {
        var root: [[String: Any]] = []
        let fmt = ISO8601DateFormatter()
        for p in payloads {
            var dict: [String: Any] = [
                "timeStampBegin": fmt.string(from: p.timeStampBegin),
                "timeStampEnd": fmt.string(from: p.timeStampEnd),
            ]
            if let crashes = p.crashDiagnostics {
                dict["crashDiagnosticsCount"] = crashes.count
            }
            root.append(dict)
        }
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) else {
            return
        }
        try? data.write(to: diagnosticsJSONURL, options: .atomic)
    }
}

// MARK: - MXMetricManagerSubscriber

extension DiagnosticsReporter: MXMetricManagerSubscriber {
    nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
        Task { @MainActor in
            self.ingestDiagnosticPayloads(payloads)
        }
    }
}

// MARK: - macOS crash reports

/// Finds the crash or hang report macOS wrote for Dinky and boils it down to what a bug report
/// needs: the exception, and the top of the thread that crashed. Read locally; nothing is sent.
enum CrashLogFinder {
    struct Found {
        var url: URL
        var summary: String
    }

    static var reportFolders: [URL] {
        let logs = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        return [logs, logs.appendingPathComponent("Retired", isDirectory: true)]
    }

    /// The newest Dinky report written at or after `date` (a minute of slack for clock rounding).
    static func newestLog(since date: Date, in folders: [URL] = reportFolders) -> Found? {
        let fm = FileManager.default
        let cutoff = date.addingTimeInterval(-60)
        var best: (url: URL, date: Date)?
        for folder in folders {
            guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { continue }
            for name in names where isDinkyReport(name) {
                let url = folder.appendingPathComponent(name)
                guard let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate, modified >= cutoff else { continue }
                if best == nil || modified > best!.date { best = (url, modified) }
            }
        }
        guard let best else { return nil }
        return Found(url: best.url, summary: summarize(fileAt: best.url))
    }

    /// `Dinky-2026-12-07-142407.ips`, `Dinky_2026-12-07-142407_Mac.hang`, older `.crash` files.
    static func isDinkyReport(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        guard ["ips", "crash", "hang", "spin"].contains(ext) else { return false }
        return name.hasPrefix("Dinky-") || name.hasPrefix("Dinky_")
    }

    static func summarize(fileAt url: URL) -> String {
        let name = url.lastPathComponent
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return "macOS report: \(name) (couldn't be read)"
        }
        return summarize(ipsText: text, fileName: name)
    }

    /// An `.ips` file is a one-line JSON header followed by a JSON body. Anything else (older
    /// `.crash`, `.hang`) is plain text: keep its first lines.
    static func summarize(ipsText text: String, fileName: String) -> String {
        var lines = ["macOS report: \(fileName)"]
        let parts = text.split(separator: "\n", maxSplits: 1).map(String.init)
        guard parts.count == 2,
              let header = try? JSONSerialization.jsonObject(with: Data(parts[0].utf8)) as? [String: Any],
              let body = try? JSONSerialization.jsonObject(with: Data(parts[1].utf8)) as? [String: Any]
        else {
            lines.append(String(text.prefix(3000)))
            return lines.joined(separator: "\n")
        }
        if let version = header["app_version"] as? String { lines.append("Version: \(version)") }
        if let time = header["timestamp"] as? String { lines.append("Time: \(time)") }
        if let os = header["os_version"] as? String { lines.append("OS: \(os)") }
        if let exc = body["exception"] as? [String: Any] {
            let parts = ["type", "signal", "subtype"].compactMap { exc[$0] as? String }
            if !parts.isEmpty { lines.append("Exception: \(parts.joined(separator: " · "))") }
        }
        if let term = body["termination"] as? [String: Any] {
            let parts = [term["namespace"] as? String, term["indicator"] as? String].compactMap { $0 }
            if !parts.isEmpty { lines.append("Termination: \(parts.joined(separator: " · "))") }
        }
        if let asi = body["asi"] as? [String: Any] {
            for (_, value) in asi { if let msgs = value as? [String] { lines += msgs.map { "Message: \($0)" } } }
        }
        let images = (body["usedImages"] as? [[String: Any]]) ?? []
        if let threads = body["threads"] as? [[String: Any]] {
            let faulting = body["faultingThread"] as? Int
            let thread = faulting.flatMap { threads.indices.contains($0) ? threads[$0] : nil }
                ?? threads.first { ($0["triggered"] as? Bool) == true }
            if let thread, let frames = thread["frames"] as? [[String: Any]] {
                lines.append("Crashed thread\(faulting.map { " \($0)" } ?? ""):")
                for (i, frame) in frames.prefix(20).enumerated() {
                    let imageIndex = frame["imageIndex"] as? Int
                    let image = imageIndex.flatMap { images.indices.contains($0) ? images[$0]["name"] as? String : nil } ?? "?"
                    let symbol = frame["symbol"] as? String
                    let offset = (frame["symbolLocation"] as? Int) ?? (frame["imageOffset"] as? Int) ?? 0
                    lines.append("\(i)  \(image)  \(symbol.map { "\($0) + \(offset)" } ?? "0x" + String(offset, radix: 16))")
                }
            }
        }
        return lines.joined(separator: "\n")
    }
}
