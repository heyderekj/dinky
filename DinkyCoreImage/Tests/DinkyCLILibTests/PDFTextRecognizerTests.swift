import CoreGraphics
@testable import DinkyCorePDF
import Foundation
import os
import PDFKit
import XCTest

/// Text recognition that blocks, or never comes back, must not hold up the batch (#59).
final class PDFTextRecognizerTests: XCTestCase {
    /// Vision blocks its thread while async work of its own finishes. More pages than cores, all on Swift's own
    /// threads, left none for that work.
    func testBlockingRecognitionAcrossDocumentsFinishes() async throws {
        let recognizer = PDFTextRecognizer(limit: 4, timeout: 30) { _, _, _ in
            let done = DispatchSemaphore(value: 0)
            Task.detached(priority: .userInitiated) {
                try? await Task.sleep(for: .milliseconds(5))
                done.signal()
            }
            done.wait()
            return []
        }
        let pages = ProcessInfo.processInfo.activeProcessorCount + 2
        let sources = try (0..<3).map { _ in try makePDF(pages: pages) }
        defer { sources.forEach { try? FileManager.default.removeItem(at: $0) } }
        try await withThrowingTaskGroup(of: Int.self) { group in
            for source in sources {
                group.addTask {
                    let out = Self.temporaryPDF()
                    defer { try? FileManager.default.removeItem(at: out) }
                    try await PDFOCRService.makeSearchableCopy(sourceURL: source, outputURL: out, languages: [],
                                                               recognizer: recognizer, progressHandler: { _, _ in })
                    return PDFDocument(url: out)?.pageCount ?? 0
                }
            }
            for try await count in group { XCTAssertEqual(count, pages) }
        }
    }

    func testStuckRecognitionTimesOutAndRecovers() async throws {
        let gate = DispatchSemaphore(value: 0)
        let recognizer = PDFTextRecognizer(limit: 2, timeout: 0.3) { _, _, _ in
            gate.wait()
            gate.signal()   // once let go, every later page passes
            return []
        }
        let source = try makePDF(pages: 5)
        defer { try? FileManager.default.removeItem(at: source) }

        let start = Date()
        await assertStalls(source, recognizer)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)

        // While it's stuck, the next document doesn't wait for the time limit again.
        let second = Date()
        await assertStalls(source, recognizer)
        XCTAssertLessThan(Date().timeIntervalSince(second), 0.3)

        gate.signal()
        try await Task.sleep(for: .milliseconds(300))
        let out = Self.temporaryPDF()
        defer { try? FileManager.default.removeItem(at: out) }
        try await PDFOCRService.makeSearchableCopy(sourceURL: source, outputURL: out, languages: [],
                                                   recognizer: recognizer, progressHandler: { _, _ in })
        XCTAssertEqual(PDFDocument(url: out)?.pageCount, 5)
    }

    /// macOS prepares its text model during the first page, which can outlast the usual limit.
    func testFirstPageGetsTimeForSetup() async throws {
        let recognizer = PDFTextRecognizer(limit: 1, timeout: 0.3, setupTimeout: 30) { _, _, _ in
            Thread.sleep(forTimeInterval: 1)
            return []
        }
        let source = try makePDF(pages: 1)
        let out = Self.temporaryPDF()
        defer { [source, out].forEach { try? FileManager.default.removeItem(at: $0) } }
        try await PDFOCRService.makeSearchableCopy(sourceURL: source, outputURL: out, languages: [],
                                                   recognizer: recognizer, progressHandler: { _, _ in })
        await assertStalls(source, recognizer)
    }

    /// Text whose box is too short or too narrow for the font still has to be searchable, and in place.
    func testEveryRecognizedLineIsInTheSearchableText() async throws {
        let page = CGSize(width: 612, height: 792)
        let expected: [(text: String, rect: CGRect)] = [
            ("Sample page 12 of file D", CGRect(x: 72, y: 700, width: 221, height: 21.4)),
            ("A long line of filler that runs on past the width of its box", CGRect(x: 72, y: 600, width: 290, height: 12)),
            ("Short", CGRect(x: 72, y: 500, width: 90, height: 14)),
            ("HEADLINE", CGRect(x: 72, y: 300, width: 400, height: 90)),
        ]
        let recognizer = PDFTextRecognizer(limit: 1, timeout: 60) { _, _, _ in
            expected.map { line in
                RecognizedLine(text: line.text, box: CGRect(x: line.rect.minX / page.width, y: line.rect.minY / page.height,
                                                            width: line.rect.width / page.width,
                                                            height: line.rect.height / page.height))
            }
        }
        let source = try makePDF(pages: 1, size: page)
        let out = Self.temporaryPDF()
        defer { [source, out].forEach { try? FileManager.default.removeItem(at: $0) } }
        try await PDFOCRService.makeSearchableCopy(sourceURL: source, outputURL: out, languages: [],
                                                   recognizer: recognizer, progressHandler: { _, _ in })
        let doc = try XCTUnwrap(PDFDocument(url: out))
        let result = try XCTUnwrap(doc.page(at: 0))
        for line in expected {
            let match = try XCTUnwrap(doc.findString(line.text, withOptions: []).first, "\(line.text) is missing")
            let bounds = match.bounds(for: result)
            XCTAssertEqual(bounds.minX, line.rect.minX, accuracy: 6, line.text)
            XCTAssertEqual(bounds.maxX, line.rect.maxX, accuracy: 6, line.text)
            XCTAssertEqual(bounds.midY, line.rect.midY, accuracy: line.rect.height / 2, line.text)
        }
    }

    /// Flattening turns pages back into pictures; the recognized text has to come along, on the right page.
    func testFlattenKeepsRecognizedText() async throws {
        let page = CGSize(width: 612, height: 792)
        let line = CGRect(x: 72, y: 700, width: 221, height: 21.4)
        let next = OSAllocatedUnfairLock(initialState: 0)
        let recognizer = PDFTextRecognizer(limit: 1, timeout: 60) { _, _, _ in
            let number = next.withLock { n in n += 1; return n }
            return [RecognizedLine(text: "Sample page \(number)", box: CGRect(x: line.minX / page.width, y: line.minY / page.height,
                                                                          width: line.width / page.width,
                                                                          height: line.height / page.height))]
        }
        let source = try makePDF(pages: 3, size: page)
        let copy = Self.temporaryPDF(), out = Self.temporaryPDF()
        defer { [source, copy, out].forEach { try? FileManager.default.removeItem(at: $0) } }
        let text = try await PDFOCRService.makeSearchableCopy(sourceURL: source, outputURL: copy, languages: [],
                                                              recognizer: recognizer, progressHandler: { _, _ in })
        let result = try await DinkyPDFPipeline.compress(source: source, outputMode: .flattenPages, quality: .medium,
                                                         grayscale: false, stripMetadata: true, outputURL: out,
                                                         searchableText: text, qpdfBinary: nil)
        let doc = try XCTUnwrap(PDFDocument(url: result.outputURL))
        XCTAssertEqual(doc.pageCount, 3)
        for index in 0..<doc.pageCount {
            let flattened = try XCTUnwrap(doc.page(at: index))
            XCTAssertEqual(flattened.bounds(for: .cropBox).size, page)
            let match = try XCTUnwrap(doc.findString("Sample page \(index + 1)", withOptions: []).first)
            XCTAssertEqual(match.pages.first, flattened)
            XCTAssertEqual(match.bounds(for: flattened).minX, line.minX, accuracy: 6)
            XCTAssertEqual(match.bounds(for: flattened).midY, line.midY, accuracy: line.height / 2)
        }
    }

    func testCancellingDoesNotWaitForAStuckPage() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let recognizer = PDFTextRecognizer(limit: 1, timeout: 60) { _, _, _ in
            gate.wait()
            gate.signal()
            return []
        }
        let source = try makePDF(pages: 3)
        defer { try? FileManager.default.removeItem(at: source) }
        // The second document is still in line for a slot when Stop comes.
        let jobs = (0..<2).map { _ in
            Task {
                try await PDFOCRService.makeSearchableCopy(sourceURL: source, outputURL: Self.temporaryPDF(), languages: [],
                                                           recognizer: recognizer, progressHandler: { _, _ in })
            }
        }
        try await Task.sleep(for: .milliseconds(300))
        let start = Date()
        jobs.forEach { $0.cancel() }
        for job in jobs {
            do {
                try await job.value
                XCTFail("Expected the job to be cancelled")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    // MARK: - Helpers

    private func assertStalls(_ source: URL, _ recognizer: PDFTextRecognizer, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await PDFOCRService.makeSearchableCopy(sourceURL: source, outputURL: Self.temporaryPDF(), languages: [],
                                                       recognizer: recognizer, progressHandler: { _, _ in })
            XCTFail("Expected recognition to stall", file: file, line: line)
        } catch PDFOCRError.recognitionStalled {
        } catch {
            XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }

    private static func temporaryPDF() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("dinky-ocr-test-\(UUID().uuidString).pdf")
    }

    private func makePDF(pages: Int, size: CGSize = CGSize(width: 100, height: 100)) throws -> URL {
        let url = Self.temporaryPDF()
        var box = CGRect(origin: .zero, size: size)
        let ctx = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        for _ in 0..<pages {
            ctx.beginPDFPage(nil)
            ctx.fill(CGRect(x: 10, y: 10, width: 20, height: 20))
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return url
    }
}
