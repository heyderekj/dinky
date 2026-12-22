import Foundation

/// Works out how to fit a video under a size limit. Lower quality comes first; the picture only gets
/// smaller when so few bits are left per pixel that full size would look blocky.
public enum VideoSizeLimit: Sendable {
    /// Whole megabytes the way Finder counts them (1 MB = 1,000,000 bytes), so "under 10 MB" reads as
    /// under 10 MB everywhere.
    public static func bytes(fromMB mb: Int) -> Int64 { Int64(clampMB(mb)) * 1_000_000 }

    public static func clampMB(_ mb: Int) -> Int { min(10_000, max(1, mb)) }

    /// Aim a little under: the encoder treats its limit as a target and can land slightly over.
    static let headroom = 0.95
    static let audioBitsPerSecond = 128_000.0
    /// Output heights to step through, largest first.
    static let ladder = [2160, 1080, 720, 540, 360]

    /// Output heights to try, best first: where to start, then one step smaller at a time in case the
    /// encoder overshoots. Never larger than the source or the person's own resolution cap.
    public static func heightsToTry(
        limitBytes: Int64,
        durationSeconds: Double,
        width: Int,
        height: Int,
        framesPerSecond: Double,
        hasAudio: Bool,
        codec: VideoCodecFamily,
        maxHeight: Int? = nil
    ) -> [Int] {
        let shortSide = max(1, min(width, height))
        let aspect = Double(max(width, height)) / Double(shortSide)
        let top = min(shortSide, maxHeight ?? shortSide)
        let heights = [top] + ladder.filter { $0 < top }

        let total = Double(limitBytes) * headroom * 8 / max(0.1, durationSeconds)
        let video = total - (hasAudio ? min(audioBitsPerSecond, total / 3) : 0)
        // Bits per pixel per frame below which each codec turns visibly blocky.
        let floor = codec == .hevc ? 0.02 : 0.03
        let fps = framesPerSecond > 0 ? framesPerSecond : 30
        let start = heights.firstIndex { h in
            video / (Double(h) * Double(h) * aspect * fps) >= floor
        } ?? heights.count - 1
        return Array(heights[start...])
    }
}
