import AVFoundation
import DinkyCLILib
import DinkyCoreVideo
import XCTest

final class VideoSizeLimitTests: XCTestCase {

    private func heights(mb: Int, seconds: Double, codec: VideoCodecFamily = .h264, width: Int = 1920, height: Int = 1080, cap: Int? = nil) -> [Int] {
        VideoSizeLimit.heightsToTry(
            limitBytes: VideoSizeLimit.bytes(fromMB: mb), durationSeconds: seconds,
            width: width, height: height, framesPerSecond: 30, hasAudio: true, codec: codec, maxHeight: cap
        )
    }

    func testMegabytesMatchFinder() {
        XCTAssertEqual(VideoSizeLimit.bytes(fromMB: 10), 10_000_000)
        XCTAssertEqual(VideoSizeLimit.bytes(fromMB: 0), 1_000_000)
    }

    func testAudioComesOutOfTheVideoBudget() {
        let silent = VideoSizeLimit.videoBytes(limitBytes: 10_000_000, durationSeconds: 90, hasAudio: false, codec: .h264)
        let withSound = VideoSizeLimit.videoBytes(limitBytes: 10_000_000, durationSeconds: 90, hasAudio: true, codec: .h264)
        XCTAssertEqual(silent - withSound, 1_800_000)
        // Never asks for less than the encoder can do (200 kbps for an hour).
        XCTAssertEqual(VideoSizeLimit.videoBytes(limitBytes: 1_000_000, durationSeconds: 3600, hasAudio: true, codec: .h264), 90_000_000)
    }

    func testRoomyLimitKeepsFullSize() {
        XCTAssertEqual(heights(mb: 25, seconds: 30).first, 1080)
    }

    func testTightLimitStartsSmaller() {
        XCTAssertEqual(heights(mb: 10, seconds: 60).first, 720)
        XCTAssertEqual(heights(mb: 10, seconds: 3600), [360])
    }

    func testHEVCStaysLargerThanH264() {
        XCTAssertGreaterThan(heights(mb: 10, seconds: 45, codec: .hevc)[0], heights(mb: 10, seconds: 45)[0])
    }

    func testNeverLargerThanSourceOrCap() {
        XCTAssertEqual(heights(mb: 100, seconds: 10, width: 640, height: 480).first, 480)
        XCTAssertEqual(heights(mb: 100, seconds: 10, cap: 720).first, 720)
        XCTAssertEqual(heights(mb: 100, seconds: 10, width: 320, height: 240), [240])
    }

    func testPortraitMatchesLandscape() {
        XCTAssertEqual(heights(mb: 10, seconds: 60, width: 1080, height: 1920), heights(mb: 10, seconds: 60))
    }

    func testArgument() throws {
        XCTAssertEqual(try DinkyVideoCompressArgParser.parse(["--max-size-mb", "10", "a.mov"]).options.maxFileSizeMB, 10)
        XCTAssertNil(try DinkyVideoCompressArgParser.parse(["a.mov"]).options.maxFileSizeMB)
        XCTAssertThrowsError(try DinkyVideoCompressArgParser.parse(["--max-size-mb", "0", "a.mov"]))
    }

    // MARK: - Real exports

    func testExportFitsAndKeepsItsLength() async throws {
        for codec in VideoCodecFamily.allCases {
            let source = try await noisyVideo(seconds: 6, width: 1280, height: 720)
            defer { try? FileManager.default.removeItem(at: source) }
            let out = source.deletingLastPathComponent().appendingPathComponent("out-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: out) }
            let sourceBytes = try bytes(source)
            XCTAssertGreaterThan(sourceBytes, 2_000_000, "fixture must start over the limit")

            let result = try await VideoCompressor.compress(
                source: source, quality: .high, codec: codec, removeAudio: false, maxFileSizeMB: 1, outputURL: out
            )
            XCTAssertFalse(result.missedSizeLimit, codec.rawValue)
            XCTAssertLessThanOrEqual(try bytes(out), 1_000_000, codec.rawValue)
            let seconds = CMTimeGetSeconds(try await AVURLAsset(url: out).load(.duration))
            XCTAssertEqual(seconds, 6, accuracy: 0.2, codec.rawValue)
        }
    }

    private func bytes(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber).intValue
    }

    /// Moving blocks of random brightness: enough detail that the encoder has to work for the limit.
    private func noisyVideo(seconds: Int, width: Int, height: Int) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dinky-limit-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 12_000_000],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let block = 8, columns = width / block + 1
        var noise = [UInt8](repeating: 0, count: columns * (height / block + 1))
        var state: UInt64 = 42
        for i in noise.indices { state = state &* 6364136223846793005 &+ 1442695040888963407; noise[i] = UInt8(state >> 56) }
        for frame in 0..<(seconds * 30) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt32.self)
            let stride = CVPixelBufferGetBytesPerRow(pixels) / 4
            for y in 0..<height {
                let row = (y / block) * columns
                for x in 0..<width {
                    let v = UInt32(noise[(row + (x + frame * 5) / block) % noise.count])
                    base[y * stride + x] = 0xFF00_0000 | v << 16 | v << 8 | (255 - v)
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }
}
