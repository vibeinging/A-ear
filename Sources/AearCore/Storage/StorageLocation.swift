import Foundation

/// Where recordings are saved: the app's default folder, or any writable folder the user picked
/// (local directory, external drive, mounted volume, etc.). Stored as a bookmark so the folder
/// can be resolved again after a volume disconnects and reconnects.
public enum StorageLocation: Equatable, Sendable {
    case defaultFolder
    case folder(bookmark: Data)

    public enum Failure: Error, LocalizedError, Equatable {
        case notDirectory
        case cannotWrite

        public var errorDescription: String? {
            switch self {
            case .notDirectory: return "请选择一个文件夹"
            case .cannotWrite: return "这个文件夹不能写入：磁盘可能是只读的，或者没有写入权限"
            }
        }
    }

    /// Creates a custom storage location for a folder the user picked after verifying write access.
    public static func folder(url: URL) throws -> StorageLocation {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw Failure.notDirectory
        }
        guard RealVolumeProbing().isWritable(url) else { throw Failure.cannotWrite }
        let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        return .folder(bookmark: bookmark)
    }

    /// The folder this location points at right now, or nil when it cannot be resolved.
    /// A folder on a volume that is not mounted may still resolve; callers must probe before use.
    public func resolve() -> URL? {
        switch self {
        case .defaultFolder:
            return StorageLayout.defaultRecordingsDirectory
        case .folder(let bookmark):
            var isStale = false
            #if os(macOS)
            let options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
            #else
            let options: URL.BookmarkResolutionOptions = []
            #endif
            return try? URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil, bookmarkDataIsStale: &isStale)
        }
    }
}

extension StorageLocation: Codable {
    private enum CodingKeys: String, CodingKey {
        case defaultFolder
        case folder
        // Legacy keys from earlier builds.
        case internalDisk
        case external
    }

    private enum BookmarkKeys: String, CodingKey {
        case bookmark
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.defaultFolder) || container.contains(.internalDisk) {
            self = .defaultFolder
            return
        }
        if container.contains(.folder) {
            let nested = try container.nestedContainer(keyedBy: BookmarkKeys.self, forKey: .folder)
            self = .folder(bookmark: try nested.decode(Data.self, forKey: .bookmark))
            return
        }
        if container.contains(.external) {
            let nested = try container.nestedContainer(keyedBy: BookmarkKeys.self, forKey: .external)
            self = .folder(bookmark: try nested.decode(Data.self, forKey: .bookmark))
            return
        }
        throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown StorageLocation format"))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .defaultFolder:
            _ = container.nestedContainer(keyedBy: BookmarkKeys.self, forKey: .defaultFolder)
        case .folder(let bookmark):
            var nested = container.nestedContainer(keyedBy: BookmarkKeys.self, forKey: .folder)
            try nested.encode(bookmark, forKey: .bookmark)
        }
    }
}

/// What the file system answers about a volume. Replaced in tests to simulate a drive that
/// disappears.
public protocol VolumeProbing: Sendable {
    /// Whether `url` is a directory that exists right now.
    func directoryExists(_ url: URL) -> Bool
    /// Whether a file can be created inside `url` right now.
    func isWritable(_ url: URL) -> Bool
    /// Free bytes on the volume holding `url`, nil when it cannot be determined.
    func freeBytes(at url: URL) -> Int64?
}

public struct RealVolumeProbing: VolumeProbing {
    public init() {}

    public func directoryExists(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    public func isWritable(_ url: URL) -> Bool {
        guard directoryExists(url) else { return false }
        let probe = url.appendingPathComponent(".aear-write-test-\(UUID().uuidString)")
        guard (try? Data([0]).write(to: probe, options: .atomic)) != nil else { return false }
        try? FileManager.default.removeItem(at: probe)
        return true
    }

    public func freeBytes(at url: URL) -> Int64? {
        #if os(watchOS)
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return values?.volumeAvailableCapacity.map { Int64($0) }
        #else
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage.map { Int64($0) }
        #endif
    }
}
