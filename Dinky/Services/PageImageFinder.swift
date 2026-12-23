import CoreGraphics
import DinkyCoreShared
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A web page the user pasted or dropped, waiting for its images to be shown.
struct PageImagesRequest: Identifiable, Equatable {
    let id = UUID()
    let pageURL: URL
    let force: Bool
    let presetID: UUID?
}

/// One image from a page, already downloaded.
struct PageImage: Identifiable, @unchecked Sendable {
    let id: Int
    /// Shared by the different sizes of one picture.
    let variantKey: String
    let fileURL: URL
    let bytes: Int64
    let width: Int
    let height: Int
    let thumbnail: CGImage?
}

/// Downloads a page's HTML, stylesheets and images. Images are weighed by downloading them, since many
/// servers don't report a size up front; the same files are then compressed.
enum PageImageFinder {
    static let maxImages = 300
    private static let maxTextBytes = 10 * 1024 * 1024
    private static let maxImageBytes: Int64 = 100 * 1024 * 1024
    private static let maxStylesheets = 12
    private static let parallelDownloads = 6

    /// Formats Dinky can compress. SVG and icon files aren't among them.
    private static let extensions: [String: String] = [
        "public.jpeg": "jpg", "public.png": "png", "org.webmproject.webp": "webp", "public.avif": "avif",
        "public.heic": "heic", "public.heif": "heif", "public.tiff": "tiff", "com.microsoft.bmp": "bmp",
        "com.compuserve.gif": "gif",
    ]

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 3 * 60
        cfg.httpMaximumConnectionsPerHost = parallelDownloads
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"
        cfg.httpAdditionalHeaders = ["User-Agent": "Dinky/\(ver) (+https://dinkyfiles.com)"]
        return URLSession(configuration: cfg)
    }()

    /// Image addresses on the page, and the page's address after any redirect.
    static func imageURLs(onPage page: URL) async throws -> (images: [URL], page: URL) {
        let (html, finalURL) = try await text(at: page, accept: "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1")
        try Task.checkCancellation()
        let sheets = PageImageExtractor.stylesheetURLs(inHTML: html, pageURL: finalURL)
            .filter { isAllowed($0, from: finalURL) }
            .prefix(maxStylesheets)
        let names = PageImageExtractor.namesUsed(inHTML: html)
        // A stylesheet that won't load only costs its background images.
        let fromCSS = await withTaskGroup(of: (Int, [URL]).self) { group in
            for (index, sheet) in sheets.enumerated() {
                group.addTask {
                    guard let (css, url) = try? await text(at: sheet, accept: "text/css,*/*;q=0.1") else { return (index, []) }
                    return (index, PageImageExtractor.imageURLs(inCSS: css, stylesheetURL: url, usedNames: names))
                }
            }
            var results: [(Int, [URL])] = []
            for await result in group { results.append(result) }
            return results.sorted { $0.0 < $1.0 }.flatMap(\.1)
        }
        try Task.checkCancellation()

        var seen = Set<URL>()
        let all = (PageImageExtractor.imageURLs(inHTML: html, pageURL: finalURL) + fromCSS)
            .filter { isAllowed($0, from: finalURL) && seen.insert($0).inserted }
        return (Array(all.prefix(maxImages)), finalURL)
    }

    /// Downloads images into `folder`, reporting each address as it finishes (nil when it couldn't be
    /// loaded or isn't an image Dinky can compress).
    static func download(
        _ urls: [URL],
        page: URL,
        into folder: URL,
        onEach: @escaping @MainActor @Sendable (PageImage?) -> Void
    ) async {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        await withTaskGroup(of: PageImage?.self) { group in
            let names = PageImageExtractor.suggestedNames(for: urls)
            var waiting = Array(urls.enumerated())[...]
            for (index, url) in waiting.prefix(parallelDownloads) {
                group.addTask { await image(at: url, index: index, name: names[index], page: page, folder: folder) }
            }
            waiting = waiting.dropFirst(parallelDownloads)
            for await result in group {
                guard !Task.isCancelled else { return }
                await onEach(result)
                if let (index, url) = waiting.popFirst() {
                    group.addTask { await image(at: url, index: index, name: names[index], page: page, folder: folder) }
                }
            }
        }
    }

    private static func isAllowed(_ url: URL, from page: URL) -> Bool {
        url.host() == page.host() || !PageImageExtractor.isLocalAddress(url)
    }

    private static func text(at url: URL, accept: String) async throws -> (String, URL) {
        var request = URLRequest(url: url)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLDownloaderError.serverError((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        guard http.expectedContentLength <= Int64(maxTextBytes) else { throw URLDownloaderError.tooLarge }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count >= maxTextBytes { break }
        }
        // Tags and addresses are ASCII, so a wrong guess about the encoding doesn't matter here.
        return (String(decoding: data, as: UTF8.self), http.url ?? url)
    }

    private static func image(at url: URL, index: Int, name: String, page: URL, folder: URL) async -> PageImage? {
        var request = URLRequest(url: url)
        // What browsers send, so a server that picks a format per visitor returns what visitors get.
        request.setValue("image/avif,image/webp,image/png,image/*;q=0.8,*/*;q=0.5", forHTTPHeaderField: "Accept")
        if let scheme = page.scheme, let host = page.host() {
            request.setValue("\(scheme)://\(host)/", forHTTPHeaderField: "Referer")
        }
        guard let (temp, response) = try? await session.download(for: request) else { return nil }
        defer { try? FileManager.default.removeItem(at: temp) }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let size = (try? temp.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init),
              size > 0, size <= maxImageBytes,
              let source = CGImageSourceCreateWithURL(temp as CFURL, nil),
              let type = CGImageSourceGetType(source) as String?,
              // The real format, not the one the address claims: servers often send WebP for `.jpg`.
              let ext = extensions[type],
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              // Tracking pixels and spacers.
              width > 2, height > 2 else { return nil }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 96,
        ]
        let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)

        // Its own folder, so two sizes of one picture can't collide.
        let own = folder.appendingPathComponent(String(index), isDirectory: true)
        let file = own.appendingPathComponent(name).appendingPathExtension(ext)
        do {
            try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: temp, to: file)
        } catch {
            return nil
        }
        return PageImage(id: index, variantKey: PageImageExtractor.variantKey(for: url), fileURL: file, bytes: size, width: width, height: height, thumbnail: thumbnail)
    }
}
