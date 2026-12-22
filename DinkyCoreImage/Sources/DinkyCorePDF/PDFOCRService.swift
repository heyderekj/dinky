import AppKit
import CoreGraphics
import CoreText
import DinkyCoreShared
import Foundation
import PDFKit

/// Adds a searchable (invisible) text layer to scanned-style PDF pages using Vision OCR.
public enum PDFOCRService: Sendable {
    private static let renderDPI: CGFloat = 200

    /// Writes a new PDF with invisible text overlaid on rasterized page content. Throws when the task is cancelled
    /// or text recognition stops responding.
    public static func makeSearchableCopy(
        sourceURL: URL,
        outputURL: URL,
        languages: [String],
        progressHandler: @escaping @Sendable (Int, Int) -> Void
    ) async throws {
        try await makeSearchableCopy(sourceURL: sourceURL, outputURL: outputURL, languages: languages,
                                     recognizer: .shared, progressHandler: progressHandler)
    }

    static func makeSearchableCopy(
        sourceURL: URL,
        outputURL: URL,
        languages: [String],
        recognizer: PDFTextRecognizer,
        progressHandler: @escaping @Sendable (Int, Int) -> Void
    ) async throws {
        guard let doc = PDFDocument(url: sourceURL), doc.pageCount > 0 else {
            throw PDFOCRError.cannotOpenSource
        }
        let total = doc.pageCount
        let langs = languages.isEmpty ? CompressionPreset.defaultPdfOCRLanguages : languages

        struct PagePayload: Sendable {
            let index: Int
            let pdfData: Data
        }
        let makePage: @Sendable (Int) async throws -> PagePayload = { index in
            try await recognizer.withSlot {
                let data = try await Self.pdfDataForPage(at: index, of: sourceURL, languages: langs, recognizer: recognizer)
                return PagePayload(index: index, pdfData: data)
            }
        }

        progressHandler(0, total)
        var payloads: [PagePayload] = []
        // Only as many pages in line as can run at once, so a long document doesn't keep the others waiting.
        try await withThrowingTaskGroup(of: PagePayload.self) { group in
            var next = 0
            while next < min(recognizer.limit, total) {
                let index = next
                group.addTask { try await makePage(index) }
                next += 1
            }
            while let page = try await group.next() {
                payloads.append(page)
                progressHandler(payloads.count, total)
                if next < total {
                    let index = next
                    group.addTask { try await makePage(index) }
                    next += 1
                }
            }
        }
        payloads.sort { $0.index < $1.index }

        let out = PDFDocument()
        for p in payloads {
            guard let onePageDoc = PDFDocument(data: p.pdfData), let page = onePageDoc.page(at: 0) else {
                throw PDFOCRError.pageBuildFailed
            }
            out.insert(page, at: out.pageCount)
        }

        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard out.write(to: outputURL) else {
            throw PDFOCRError.writeFailed
        }
    }

    private static func pdfDataForPage(at index: Int, of url: URL, languages: [String],
                                       recognizer: PDFTextRecognizer) async throws -> Data {
        let (cgImage, mediaBox) = try renderedPage(at: index, of: url)
        let lines = try await recognizer.lines(in: cgImage, languages: languages)
        return try buildSinglePagePDF(mediaBox: mediaBox, cgImage: cgImage, lines: lines)
    }

    private static func renderedPage(at index: Int, of url: URL) throws -> (CGImage, CGRect) {
        guard let doc = PDFDocument(url: url), let page = doc.page(at: index) else {
            throw PDFOCRError.cannotOpenSource
        }
        // A page doesn't keep its document alive.
        return try withExtendedLifetime(doc) {
            guard let image = renderPageImage(page: page) else { throw PDFOCRError.renderFailed }
            return (image, CGRect(origin: .zero, size: PDFPageRaster.displaySize(of: page)))
        }
    }

    private static func renderPageImage(page: PDFPage) -> CGImage? {
        let size = PDFPageRaster.displaySize(of: page)
        guard size.width > 1, size.height > 1 else { return nil }
        let scale = renderDPI / 72.0
        let pixelWidth = max(1, Int(size.width * scale))
        let pixelHeight = max(1, Int(size.height * scale))

        return PDFPageRaster.render(page, pixelWidth: pixelWidth, pixelHeight: pixelHeight,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
    }

    private static func buildSinglePagePDF(
        mediaBox: CGRect,
        cgImage: CGImage,
        lines: [RecognizedLine]
    ) throws -> Data {
        let data = NSMutableData()
        var box = mediaBox
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            throw PDFOCRError.pageBuildFailed
        }

        ctx.beginPDFPage(nil)
        ctx.saveGState()
        ctx.translateBy(x: 0, y: mediaBox.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: mediaBox.width, height: mediaBox.height))
        ctx.restoreGState()

        ctx.saveGState()
        for line in lines {
            let s = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty else { continue }
            let n = line.box
            let rect = CGRect(
                x: mediaBox.minX + n.minX * mediaBox.width,
                y: mediaBox.minY + n.minY * mediaBox.height,
                width: n.width * mediaBox.width,
                height: n.height * mediaBox.height
            )
            drawInvisibleText(s, in: rect, context: ctx)
        }
        ctx.restoreGState()

        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }

    private static func drawInvisibleText(_ text: String, in rect: CGRect, context ctx: CGContext) {
        guard rect.width > 0.5, rect.height > 0.5 else { return }
        let fontSize = max(3, min(rect.height * 0.85, 48))
        let font = NSFont.systemFont(ofSize: fontSize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.alignment = .left
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .paragraphStyle: paragraph,
        ]
        let attributed = NSAttributedString(string: text, attributes: attrs)
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        let path = CGPath(rect: rect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: attributed.length), path, nil)
        ctx.saveGState()
        ctx.setTextDrawingMode(.invisible)
        CTFrameDraw(frame, ctx)
        ctx.restoreGState()
    }
}

public enum PDFOCRError: LocalizedError, Sendable {
    case cannotOpenSource
    case renderFailed
    case pageBuildFailed
    case writeFailed
    /// Text recognition didn't answer in time, or an earlier page still hasn't.
    case recognitionStalled

    public var errorDescription: String? {
        switch self {
        case .cannotOpenSource: return "Could not open the PDF for OCR."
        case .renderFailed: return "Could not render a PDF page for OCR."
        case .pageBuildFailed: return "Could not build an OCR PDF page."
        case .writeFailed: return "Could not write the OCR PDF."
        case .recognitionStalled: return "Text recognition stopped responding."
        }
    }
}
