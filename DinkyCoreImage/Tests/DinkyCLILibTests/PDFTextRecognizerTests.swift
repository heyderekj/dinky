import CoreGraphics
@testable import DinkyCorePDF
import Foundation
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

    private func makePDF(pages: Int) throws -> URL {
        let url = Self.temporaryPDF()
        var box = CGRect(x: 0, y: 0, width: 100, height: 100)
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
