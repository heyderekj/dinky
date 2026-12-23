import SwiftUI
import AppKit
import ImageIO

/// Keep one comparison window independent of the result row's lifetime.
@MainActor
final class ImagePreviewWindow: NSObject, NSWindowDelegate {
    private static let shared = ImagePreviewWindow()
    private var window: NSWindow?

    static func show(_ item: CompressionItem) {
        guard case .done(let output, let before, let after) = item.status else { return }
        let original = item.undoSnapshot?.originalRecoveryURL ?? item.sourceURL
        let window = shared.window ?? NSWindow(
            contentRect: .zero, styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: true
        )
        window.isReleasedWhenClosed = false
        window.delegate = shared
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.title = item.filename
        let preview = ImagePreviewSheet(original: original, output: output, before: before, after: after,
            close: { [weak window] in window?.performClose(nil) },
            fullScreen: { [weak window] in window?.toggleFullScreen(nil) })
        window.contentView = NSHostingView(rootView: preview)
        window.contentMinSize = NSSize(width: 640, height: 440)
        if shared.window == nil {
            let screen = NSApp.keyWindow?.screen ?? NSScreen.main
            let area = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 900)
            window.setContentSize(NSSize(width: min(1440, area.width * 0.88),
                                         height: min(960, area.height * 0.82)))
            window.setFrameOrigin(NSPoint(x: area.midX - window.frame.width / 2,
                                          y: area.midY - window.frame.height / 2))
            shared.window = window
        }
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }
}

/// Zoom is measured in display pixels per original pixel. nil tracks the live fit scale.
private struct PreviewViewport {
    var zoom: CGFloat?
    var center = CGPoint(x: 0.5, y: 0.5)

    func scale(_ pixels: CGSize, _ pane: CGSize, _ display: CGFloat) -> CGFloat {
        zoom ?? min(pane.width / pixels.width, pane.height / pixels.height) * display
    }

    func extent(_ pixels: CGSize, _ pane: CGSize, _ display: CGFloat) -> CGSize {
        let factor = scale(pixels, pane, display) / display
        return CGSize(width: pixels.width * factor, height: pixels.height * factor)
    }

    func constrained(_ point: CGPoint, _ size: CGSize, _ pane: CGSize) -> CGPoint {
        func clamp(_ value: CGFloat, _ span: CGFloat, _ available: CGFloat) -> CGFloat {
            let edge = min(0.5, available / (2 * span))
            return min(1 - edge, max(edge, value))
        }
        return CGPoint(x: clamp(point.x, size.width, pane.width),
                       y: clamp(point.y, size.height, pane.height))
    }

    mutating func adjust(to target: CGFloat, at anchor: CGPoint, pixels: CGSize, pane: CGSize, display: CGFloat) {
        guard pane.width > 0, pane.height > 0 else { return }
        let old = extent(pixels, pane, display)
        let start = constrained(center, old, pane)
        let fit = PreviewViewport().scale(pixels, pane, display)
        zoom = min(max(16, fit), max(min(fit, 0.1), target))
        let new = extent(pixels, pane, display)
        // Keep the pixel under the pointer stationary until an image edge reaches the pane.
        center = constrained(CGPoint(
            x: start.x + (anchor.x - pane.width / 2) * (1 / old.width - 1 / new.width),
            y: start.y + (anchor.y - pane.height / 2) * (1 / old.height - 1 / new.height)
        ), new, pane)
    }
}

private struct PreviewImage {
    let image: CGImage
    let reduced: Bool
    let pixels: CGSize

    static func load(_ url: URL) -> PreviewImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        // Bound the two decoded buffers even for enormous panoramas.
        let ratio = min(1, sqrt(48_000_000 / (Double(width) * Double(height))))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(Double(max(width, height)) * ratio))
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        // ImageIO applies EXIF orientation to the thumbnail. Keep zoom in oriented source pixels.
        let orientation = info[kCGImagePropertyOrientation] as? Int ?? 1
        let pixels = (5...8).contains(orientation)
            ? CGSize(width: height, height: width)
            : CGSize(width: width, height: height)
        return PreviewImage(image: image, reduced: max(image.width, image.height) < max(width, height),
                            pixels: pixels)
    }
}

private struct ImagePreviewSheet: View {
    let original: URL
    let output: URL
    let before: Int64
    let after: Int64
    let close: () -> Void
    let fullScreen: () -> Void
    @Environment(\.displayScale) private var display
    @State private var slider = false
    @State private var split: CGFloat = 0.5
    @State private var viewport = PreviewViewport()
    @State private var pair: [PreviewImage]?

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                if let pair, pair.count == 2 {
                    let pane = CGSize(width: slider ? geo.size.width : (geo.size.width - 2) / 2,
                                      height: geo.size.height - 84)
                    controls(pair, pane)
                        .frame(height: 48)
                    HStack(spacing: 2) {
                        canvas(pair, pane, index: 0)
                        if !slider { canvas(pair, pane, index: 1) }
                    }
                    .frame(height: pane.height)
                    HStack {
                        caption(String(localized: "Original"), before, pair[0])
                        Spacer()
                        caption(String(localized: "Compressed"), after, pair[1])
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 36)
                } else if pair == nil {
                    ProgressView()
                } else {
                    ContentUnavailableView("Comparison unavailable", systemImage: "photo.badge.exclamationmark")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 640, minHeight: 440)
        .onExitCommand(perform: close)
        .onReceive(NotificationCenter.default.publisher(for: .dinkyPrepareQuit)) { _ in close() }
        .task {
            guard original.standardizedFileURL != output.standardizedFileURL else { pair = []; return }
            var images: [PreviewImage] = []
            for url in [original, output] {
                let image = await Task.detached(priority: .userInitiated) { PreviewImage.load(url) }.value
                guard !Task.isCancelled else { return }
                guard let image else { pair = []; return }
                images.append(image)
            }
            pair = images
        }
    }

    private func caption(_ name: String, _ bytes: Int64, _ image: PreviewImage) -> some View {
        HStack(spacing: 5) {
            Text(name).fontWeight(.medium)
            Text(verbatim: "· \(Int(image.pixels.width)) × \(Int(image.pixels.height)) · " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                .foregroundStyle(.secondary)
            if image.reduced { Text("Reduced preview").fixedSize() }
        }
        .font(.caption)
        .lineLimit(1)
    }

    private func controls(_ pair: [PreviewImage], _ pane: CGSize) -> some View {
        let pixels = pair[0].pixels
        let scale = viewport.scale(pixels, pane, display)
        func zoom(_ target: CGFloat) {
            viewport.adjust(to: target, at: CGPoint(x: pane.width / 2, y: pane.height / 2),
                            pixels: pixels, pane: pane, display: display)
        }
        return HStack(spacing: 8) {
            Picker("Preview before and after", selection: $slider) {
                Text("Side by Side").tag(false)
                Text("Slider").tag(true)
            }
            .pickerStyle(.segmented)
            .frame(width: 190)
            .labelsHidden()
            .accessibilityLabel("Preview before and after")
            Spacer()
            Button("Zoom out", systemImage: "minus.magnifyingglass") { zoom(scale / 1.25) }
                .keyboardShortcut("-").help("Zoom out")
            Text(scale, format: .percent.precision(.fractionLength(0...1)))
                .monospacedDigit().frame(minWidth: 62)
            Button("Zoom in", systemImage: "plus.magnifyingglass") { zoom(scale * 1.25) }
                .keyboardShortcut("=").help("Zoom in")
            Button("Fit", systemImage: "arrow.down.right.and.arrow.up.left") { viewport = PreviewViewport() }
                .keyboardShortcut("0")
                .labelStyle(.titleOnly)
            Button { zoom(1) } label: { Text(verbatim: "100%") }
                .keyboardShortcut("1")
                .help(pair.contains(where: \.reduced) ? Text("Reduced preview") : Text("Original pixels"))
            Spacer()
            Button("Full screen", systemImage: "arrow.up.left.and.arrow.down.right") { fullScreen() }
                .help("Full screen")
            Button("Done", action: close).keyboardShortcut(.defaultAction).labelStyle(.titleOnly)
        }
        .labelStyle(.iconOnly)
        .padding(.horizontal, 14)
    }

    private func canvas(_ pair: [PreviewImage], _ pane: CGSize, index: Int) -> some View {
        let pixels = pair[0].pixels
        let size = viewport.extent(pixels, pane, display)
        let center = viewport.constrained(viewport.center, size, pane)
        let x = pane.width * split
        func layer(_ image: PreviewImage) -> some View {
            // If compression resized the output, align corresponding regions at the original's scale.
            Image(decorative: image.image, scale: 1)
                .resizable()
                .interpolation(size.width * display >= CGFloat(image.image.width) ? .none : .high)
                .scaledToFit()
                .frame(width: size.width, height: size.height)
                .position(x: pane.width / 2 + (0.5 - center.x) * size.width,
                          y: pane.height / 2 + (0.5 - center.y) * size.height)
                .frame(width: pane.width, height: pane.height)
                // Clipping hides overflow but does not stop an enlarged image intercepting toolbar clicks.
                .allowsHitTesting(false)
        }
        return ZStack(alignment: .leading) {
            if slider {
                layer(pair[0]).mask(alignment: .leading) { Rectangle().frame(width: x) }
                layer(pair[1]).mask(alignment: .trailing) { Rectangle().frame(width: pane.width - x) }
                Rectangle().fill(.white).frame(width: 2).shadow(radius: 3).offset(x: x - 1)
                Image(systemName: "arrow.left.and.right").foregroundStyle(.black)
                    .frame(width: 28, height: 28).background(.white, in: Circle())
                    .shadow(radius: 4).offset(x: x - 14)
            } else {
                layer(pair[index])
            }
            PreviewInput(
                zoom: { factor, location in
                    let scale = viewport.scale(pixels, pane, display)
                    viewport.adjust(to: scale * factor, at: location, pixels: pixels, pane: pane, display: display)
                },
                pan: { delta in
                    let start = viewport.constrained(viewport.center, size, pane)
                    viewport.center = viewport.constrained(
                        CGPoint(x: start.x - delta.width / size.width, y: start.y - delta.height / size.height),
                        size, pane)
                },
                divider: slider ? x : nil,
                moveDivider: { split = min(1, max(0, $0 / pane.width)) }
            )
        }
        .frame(width: pane.width, height: pane.height)
        .background(.black.opacity(0.07))
        .clipped()
    }
}

/// Scope events to the hovered pane. No window-wide monitors or gesture conflicts.
private struct PreviewInput: NSViewRepresentable {
    let zoom: (CGFloat, CGPoint) -> Void
    let pan: (CGSize) -> Void
    let divider: CGFloat?
    let moveDivider: (CGFloat) -> Void

    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) { view.input = self }

    final class Surface: NSView {
        var input: PreviewInput?
        private var movingDivider = false
        private var last = CGPoint.zero
        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func scrollWheel(with event: NSEvent) {
            let units = event.hasPreciseScrollingDeltas ? 0.012 : 0.16
            input?.zoom(exp(min(1, max(-1, event.scrollingDeltaY * units))), convert(event.locationInWindow, from: nil))
        }

        override func magnify(with event: NSEvent) {
            input?.zoom(max(0.1, 1 + event.magnification), convert(event.locationInWindow, from: nil))
        }

        override func mouseDown(with event: NSEvent) {
            last = convert(event.locationInWindow, from: nil)
            movingDivider = input?.divider.map { abs($0 - last.x) <= 18 } ?? false
        }

        override func mouseDragged(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            if movingDivider {
                input?.moveDivider(point.x)
            } else {
                input?.pan(CGSize(width: point.x - last.x, height: point.y - last.y))
            }
            last = point
        }
    }
}
