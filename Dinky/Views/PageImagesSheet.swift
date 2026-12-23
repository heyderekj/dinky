import DinkyCoreShared
import SwiftUI

@MainActor
final class PageImagesModel: ObservableObject {
    enum Phase: Equatable {
        case reading
        case downloading(done: Int, total: Int)
        case finished
        case failed(String)
    }

    /// Images this heavy start out ticked: they're the ones worth shrinking.
    static let heavyBytes: Int64 = 100_000

    @Published private(set) var phase: Phase = .reading
    /// Heaviest first.
    @Published private(set) var images: [PageImage] = []
    @Published var selected: Set<Int> = []

    private let folder = URLDownloader.downloadsScratchDirectory()
        .appendingPathComponent("page-\(UUID().uuidString)", isDirectory: true)

    var totalBytes: Int64 { images.reduce(0) { $0 + $1.bytes } }

    func load(_ page: URL) async {
        do {
            let found = try await PageImageFinder.imageURLs(onPage: page)
            var done = 0
            phase = .downloading(done: 0, total: found.images.count)
            await PageImageFinder.download(found.images, page: found.page, into: folder) { [weak self] image in
                guard let self else { return }
                done += 1
                self.phase = .downloading(done: done, total: found.images.count)
                if let image { self.insert(image) }
            }
            guard !Task.isCancelled else { return }
            phase = .finished
        } catch {
            guard !Task.isCancelled else { return }
            phase = .failed(error.localizedDescription)
        }
    }

    private func insert(_ image: PageImage) {
        // One row per picture: its heaviest size is the one worth starting from.
        if let old = images.firstIndex(where: { $0.variantKey == image.variantKey }) {
            let lighter = images[old].bytes < image.bytes ? images.remove(at: old) : image
            try? FileManager.default.removeItem(at: lighter.fileURL)
            if lighter.id == image.id { return }
            if selected.remove(lighter.id) != nil { selected.insert(image.id) }
        }
        let at = images.firstIndex { $0.bytes < image.bytes } ?? images.endIndex
        images.insert(image, at: at)
        if image.bytes >= Self.heavyBytes { selected.insert(image.id) }
    }

    /// The ticked files. Everything else that was downloaded is deleted.
    func takeSelection() -> [URL] {
        for image in images where !selected.contains(image.id) {
            try? FileManager.default.removeItem(at: image.fileURL)
        }
        return images.filter { selected.contains($0.id) }.map(\.fileURL)
    }

    func discard() {
        try? FileManager.default.removeItem(at: folder)
    }
}

/// A web page's images, heaviest first, to pick which to compress.
struct PageImagesSheet: View {
    let request: PageImagesRequest
    let onCompress: ([URL]) -> Void

    @StateObject private var model = PageImagesModel()
    @Environment(\.dismiss) private var dismiss
    @State private var handedOver = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(width: 520, height: 460)
        .background(.ultraThinMaterial)
        .task { await model.load(request.pageURL) }
        .onDisappear { if !handedOver { model.discard() } }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(String.localizedStringWithFormat(
                    String(localized: "Images on %@", comment: "Web page images sheet title; argument is the site, e.g. example.com."),
                    request.pageURL.host() ?? request.pageURL.absoluteString
                ))
                .font(.headline)
                .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer()
            if !model.images.isEmpty {
                let allSelected = model.selected.count == model.images.count
                Button(allSelected
                    ? String(localized: "Select None", comment: "Web page images sheet: untick every image.")
                    : String(localized: "Select All", comment: "Web page images sheet: tick every image.")
                ) {
                    model.selected = allSelected ? [] : Set(model.images.map(\.id))
                }
                .font(.caption)
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var subtitle: String {
        switch model.phase {
        case .reading:
            return String(localized: "Reading the page…", comment: "Web page images sheet: status.")
        case .downloading(let done, let total):
            return String.localizedStringWithFormat(
                String(localized: "Checking images: %1$lld of %2$lld", comment: "Web page images sheet: status; done, then total."),
                Int64(done), Int64(total)
            )
        case .finished where !model.images.isEmpty:
            return String.localizedStringWithFormat(
                String(localized: "Found: %1$lld · Total size: %2$@", comment: "Web page images sheet: number of images, then their combined size."),
                Int64(model.images.count), Self.size(model.totalBytes)
            )
        case .finished, .failed:
            return " "
        }
    }

    @ViewBuilder
    private var content: some View {
        if case .failed(let message) = model.phase {
            emptyState(icon: "exclamationmark.triangle", message)
        } else if model.images.isEmpty, model.phase == .finished {
            emptyState(icon: "photo.on.rectangle", String(
                localized: "No images found. This page may add its images with a script, which Dinky can’t see. You can still paste the address of a single image.",
                comment: "Web page images sheet: nothing found."
            ))
        } else if model.images.isEmpty {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(model.images) { image in
                row(image)
                    .listRowSeparatorTint(.primary.opacity(0.08))
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
    }

    private func row(_ image: PageImage) -> some View {
        Toggle(isOn: Binding(
            get: { model.selected.contains(image.id) },
            set: { if $0 { model.selected.insert(image.id) } else { model.selected.remove(image.id) } }
        )) {
            HStack(spacing: 10) {
                Group {
                    if let thumbnail = image.thumbnail {
                        Image(decorative: thumbnail, scale: 2).resizable().scaledToFit()
                    } else {
                        Image(systemName: "photo").foregroundStyle(.tertiary)
                    }
                }
                .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(image.fileURL.lastPathComponent)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(verbatim: "\(image.width)×\(image.height) px")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Text(Self.size(image.bytes))
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(image.bytes >= PageImagesModel.heavyBytes ? .primary : .secondary)
            }
            .contentShape(Rectangle())
        }
        .toggleStyle(.checkbox)
        .padding(.vertical, 2)
    }

    private func emptyState(icon: String, _ text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.largeTitle)
                .foregroundStyle(.tertiary)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if !model.images.isEmpty {
                Text(String(localized: "Images a script adds to the page may be missing.", comment: "Web page images sheet: footnote."))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(String(localized: "Cancel", comment: "Dismiss sheet.")) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(String.localizedStringWithFormat(
                String(localized: "Compress (%lld)", comment: "Web page images sheet: compress the ticked images; argument is how many."),
                Int64(model.selected.count)
            )) {
                handedOver = true
                onCompress(model.takeSelection())
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(model.selected.isEmpty || model.phase != .finished)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
