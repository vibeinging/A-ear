import Foundation

/// Names of chunk files: the folder is the day, the file the second the chunk starts.
/// `Recordings/2026-12-04/143005.caf` starts at 14:30:05; `-2` and up tell apart chunks that
/// start within the same second.
public enum ChunkFileName {
    public static let compressedExtension = "caf"
    public static let liveExtension = "pcm.caf"

    private static let dayComponents = 3

    /// Start of the chunk stored in this file, to the second.
    public static func startMS(forFile url: URL) -> Int64? {
        let day = url.deletingLastPathComponent().lastPathComponent
        guard let dayStart = DayTime.dayStartMS(forDay: day) else { return nil }
        var stem = url.lastPathComponent
        if stem.hasSuffix("." + liveExtension) {
            stem = String(stem.dropLast(liveExtension.count + 1))
        } else if !url.pathExtension.isEmpty {
            stem = String(stem.dropLast(url.pathExtension.count + 1))
        }
        if let dash = stem.lastIndex(of: "-") {
            stem = String(stem[..<dash])
        }
        // HHmmss
        guard stem.count == 6, let time = Int(stem), time <= 235_959,
              time / 10_000 < 24, time / 100 % 100 < 60, time % 100 < 60 else { return nil }
        let seconds = time / 10_000 * 3600 + time / 100 % 100 * 60 + time % 100
        return dayStart + Int64(seconds) * 1000
    }
}
