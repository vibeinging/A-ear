import Foundation

/// Where A-ear keeps its data. Recordings may live on another volume; everything small stays here.
public enum StorageLayout {
    private static let defaultRoot: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("A-ear", isDirectory: true)

    /// Tests and verification runs point this at a scratch folder so the real data is never touched.
    private static var root = defaultRoot

    public static var applicationSupportDirectory: URL { root }

    public static func useRoot(_ url: URL) {
        root = url
    }

    public static var databaseURL: URL { applicationSupportDirectory.appendingPathComponent("aear.sqlite3") }
    /// Recordings when no other location is set.
    public static var defaultRecordingsDirectory: URL { applicationSupportDirectory.appendingPathComponent("Recordings", isDirectory: true) }
    /// Where chunks go while the recordings location cannot be reached.
    public static var stagingDirectory: URL { applicationSupportDirectory.appendingPathComponent("Staging", isDirectory: true) }
    public static var handoffDirectory: URL { applicationSupportDirectory.appendingPathComponent("handoff", isDirectory: true) }
    /// Always-up-to-date daily transcripts (`<YYYY-MM-DD>/transcript.md`, `transcript.json`, `manifest.json`).
    public static var transcriptsDirectory: URL { applicationSupportDirectory.appendingPathComponent("transcripts", isDirectory: true) }
    /// Machine-readable snapshot of active paths so exported Skills follow storage location changes.
    public static var pathsFileURL: URL { applicationSupportDirectory.appendingPathComponent("paths.json") }
    /// Live streaming utterances from the chunk currently being recorded, so external Agents
    /// can read what was just said without waiting for the 5-minute chunk to seal.
    public static var liveTranscriptURL: URL { applicationSupportDirectory.appendingPathComponent("live.json") }

    /// `<root>/2026-12-04`.
    public static func dayDirectory(root: URL, day: String) -> URL {
        root.appendingPathComponent(day, isDirectory: true)
    }

    /// Creates the directory (and parents) readable only by the current user.
    public static func ensureDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// Total size of the regular files under `url`; 0 when it does not exist.
    public static func size(ofDirectory url: URL, _ fileManager: FileManager = .default) -> Int64 {
        guard let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for case let child as URL in enumerator {
            guard let values = try? child.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }
}

public extension Int64 {
    static var kibibyte: Int64 { 1 << 10 }
    static var mebibyte: Int64 { 1 << 20 }
    static var gibibyte: Int64 { 1 << 30 }
}

/// Byte counts as shown to the user: "1 GB", "1.5 MB", "512 KB", "0 B".
public enum ByteSize {
    public static func string(_ bytes: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(bytes)
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        let rounded = value.rounded()
        let number = rounded == value ? String(Int(rounded)) : String(format: "%.1f", value)
        return number + " " + units[unit]
    }
}
