import CoreGraphics
import Foundation
import os
import Vision

/// One line of recognized text and where it sits: Vision's normalized box, origin at the bottom left.
struct RecognizedLine: Sendable {
    let text: String
    let box: CGRect
}

/// Runs text recognition for every PDF in the app: a few pages at a time, and never waiting forever.
///
/// Vision's `perform` blocks its thread, and its text recognizer waits inside for async work of its own. Called
/// from Swift tasks, enough pages at once held every thread that work needed, so none of them could finish and the
/// batch stopped (#59). Here the blocking call gets a thread of its own. If one still doesn't come back, the page
/// times out, and no new page starts until the stuck one returns.
///
/// The first page can take over a minute while macOS prepares its text model, longer on a busy Mac, so pages get
/// `setupTimeout` until one has been read.
final class PDFTextRecognizer: Sendable {
    typealias Recognize = @Sendable (CGImage, [String], Cancellation) throws -> [RecognizedLine]

    static let shared = PDFTextRecognizer(
        limit: max(1, min(4, ProcessInfo.processInfo.activeProcessorCount)),
        timeout: 120,
        setupTimeout: 300,
        recognize: recognizeWithVision
    )

    /// How many pages may be in memory and in recognition at once, across all documents.
    let limit: Int
    private let timeout: TimeInterval
    private let setupTimeout: TimeInterval
    private let recognize: Recognize
    private let slots: Slots
    private let queue = DispatchQueue(label: "dinky.pdf.ocr", qos: .userInitiated, attributes: .concurrent)
    private let calls = OSAllocatedUnfairLock(initialState: Calls())

    init(limit: Int, timeout: TimeInterval, setupTimeout: TimeInterval? = nil, recognize: @escaping Recognize) {
        self.limit = limit
        self.timeout = timeout
        self.setupTimeout = setupTimeout ?? timeout
        self.recognize = recognize
        slots = Slots(free: limit)
    }

    /// Runs `body` once there's room for another page.
    func withSlot<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        try await slots.acquire()
        do {
            try Task.checkCancellation()
            let value = try await body()
            await slots.release()
            return value
        } catch {
            await slots.release()
            throw error
        }
    }

    /// The lines on a page. Returns as soon as the task is cancelled or the time is up, even if Vision doesn't.
    func lines(in image: CGImage, languages: [String]) async throws -> [RecognizedLine] {
        guard calls.withLock({ $0.stuck.isEmpty }) else { throw PDFOCRError.recognitionStalled }
        let page = PageImage(image: image)
        let answer = FirstAnswer<[RecognizedLine]>()
        let cancellation = Cancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[RecognizedLine], any Error>) in
                guard answer.wait(with: continuation) else { return }
                start(page, languages: languages, answer: answer, cancellation: cancellation)
            }
        } onCancel: {
            answer.give(.failure(CancellationError()))
            cancellation.cancel()
        }
    }

    private func start(_ page: PageImage, languages: [String], answer: FirstAnswer<[RecognizedLine]>, cancellation: Cancellation) {
        let id = UUID()
        queue.async { [self] in
            let allowed = calls.withLock { state -> TimeInterval in
                state.running.insert(id)
                return state.ready.contains(languages) ? timeout : setupTimeout
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + allowed) { [self] in
                let isStuck = calls.withLock { state in
                    guard state.running.contains(id) else { return false }
                    state.stuck.insert(id)
                    return true
                }
                guard isStuck else { return }
                answer.give(.failure(PDFOCRError.recognitionStalled))
                cancellation.cancel()
            }
            let result = Result { try recognize(page.image, languages, cancellation) }
            let isRead = (try? result.get()) != nil
            calls.withLock { state in
                state.running.remove(id)
                state.stuck.remove(id)
                if isRead { state.ready.insert(languages) }
            }
            answer.give(result)
        }
    }

    private static let recognizeWithVision: Recognize = { image, languages, cancellation in
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = languages
        cancellation.onCancel { request.cancel() }
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first.map { RecognizedLine(text: $0.string, box: observation.boundingBox) }
        }
    }

    // MARK: - Pieces

    private struct Calls: Sendable {
        var running: Set<UUID> = []
        /// Past the time limit and still not back.
        var stuck: Set<UUID> = []
        /// Languages that have read a page, so their model is prepared.
        var ready: Set<[String]> = []
    }

    /// A decoded page never changes, so it can cross threads.
    private struct PageImage: @unchecked Sendable {
        let image: CGImage
    }

    /// Passes a cancel on to the running request.
    final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var isCancelled = false
        private var action: (() -> Void)?

        func onCancel(_ action: @escaping () -> Void) {
            lock.lock()
            let late = isCancelled
            if !late { self.action = action }
            lock.unlock()
            if late { action() }
        }

        func cancel() {
            lock.lock()
            isCancelled = true
            let action = self.action
            self.action = nil
            lock.unlock()
            action?()
        }
    }

    /// The first answer wins: the text, a cancel or the time limit. Later ones are ignored.
    private final class FirstAnswer<T: Sendable>: Sendable {
        private enum State: Sendable {
            case empty
            case waiting(CheckedContinuation<T, any Error>)
            case early(Result<T, any Error>)
            case done
        }

        private let state = OSAllocatedUnfairLock(initialState: State.empty)

        /// `false` when the answer was already in, and has been delivered.
        func wait(with continuation: CheckedContinuation<T, any Error>) -> Bool {
            let early: Result<T, any Error>? = state.withLock { state in
                if case let .early(result) = state {
                    state = .done
                    return result
                }
                state = .waiting(continuation)
                return nil
            }
            guard let early else { return true }
            continuation.resume(with: early)
            return false
        }

        func give(_ result: Result<T, any Error>) {
            let waiting: CheckedContinuation<T, any Error>? = state.withLock { state in
                switch state {
                case .empty:
                    state = .early(result)
                    return nil
                case let .waiting(continuation):
                    state = .done
                    return continuation
                case .early, .done:
                    return nil
                }
            }
            waiting?.resume(with: result)
        }
    }

    /// Room for a fixed number of pages. Leaving the line on cancel is immediate, so Stop doesn't wait for a page.
    private actor Slots {
        private var free: Int
        private var line: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

        init(free: Int) { self.free = free }

        func acquire() async throws {
            try Task.checkCancellation()
            if free > 0 { free -= 1; return }
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        line.append((id: id, continuation: continuation))
                    }
                }
            } onCancel: {
                Task { await self.leave(id) }
            }
        }

        func release() {
            if line.isEmpty { free += 1 } else { line.removeFirst().continuation.resume() }
        }

        private func leave(_ id: UUID) {
            guard let i = line.firstIndex(where: { $0.id == id }) else { return }
            line.remove(at: i).continuation.resume(throwing: CancellationError())
        }
    }
}
