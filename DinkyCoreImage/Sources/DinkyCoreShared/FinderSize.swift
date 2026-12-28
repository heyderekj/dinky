import Foundation

/// File sizes counted the way Finder counts them: 1 MB is 1,000,000 bytes.
public enum FinderSize {
    public static func megabytes(_ bytes: Int64) -> Double { Double(bytes) / 1_000_000 }

    /// Image and PDF limits are saved as megabytes × 1024 ("10 MB" is 10,240). The bytes that "10 MB" allows in Finder.
    public static func limitBytes(savedKB: Int) -> Int64 { max(1, Int64(savedKB) * 1_000_000 / 1024) }

    /// The same limit in the 1,024-byte kilobytes the image encoder takes, rounded down so the file never goes over.
    public static func limitKB(savedKB: Int) -> Int { max(1, Int(limitBytes(savedKB: savedKB) / 1024)) }
}
