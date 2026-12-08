import Foundation

/// Moves chunks out of the staging folder once the recordings location can be reached again.
/// A file is only removed from staging after its copy has been checked, and the index is
/// updated with the new path.
public enum StagingMover {
    public struct Failure: Equatable, Sendable {
        public var chunk: ChunkRecord
        public var reason: String
    }

    public struct Outcome: Equatable, Sendable {
        /// The chunks as they are now, at their new paths.
        public var moved: [ChunkRecord] = []
        public var failed: [Failure] = []
    }

    public static func moveStaged(store: Store, to root: URL, fileManager: FileManager = .default) -> Outcome {
        var outcome = Outcome()
        let prefix = StorageLayout.stagingDirectory.standardizedFileURL.path + "/"
        let kept = (try? store.chunks(withAudio: .kept)) ?? []
        for chunk in kept where chunk.filePath.hasPrefix(prefix) {
            do {
                outcome.moved.append(try move(chunk, store: store, to: root, fileManager: fileManager))
            } catch {
                outcome.failed.append(Failure(chunk: chunk, reason: error.localizedDescription))
            }
        }
        return outcome
    }

    /// Counts kept recordings that live outside `destinationRoot` and currently exist on disk.
    public static func migratableSummary(
        store: Store,
        excluding destinationRoot: URL,
        fileManager: FileManager = .default
    ) -> (count: Int, bytes: Int64) {
        let destPrefix = destinationRoot.standardizedFileURL.path + "/"
        let kept = (try? store.chunks(withAudio: .kept)) ?? []
        var count = 0
        var bytes: Int64 = 0
        for chunk in kept where !chunk.filePath.hasPrefix(destPrefix) && fileManager.fileExists(atPath: chunk.filePath) {
            count += 1
            bytes += chunk.byteCount
        }
        return (count, bytes)
    }

    /// Safely migrates all kept recordings not yet inside `root` into `root`, verifying each
    /// copy and updating the SQLite index before removing the original file.
    public static func moveAllKept(store: Store, to root: URL, fileManager: FileManager = .default) -> Outcome {
        var outcome = Outcome()
        let destPrefix = root.standardizedFileURL.path + "/"
        let kept = (try? store.chunks(withAudio: .kept)) ?? []
        var touchedDirectories: Set<URL> = []
        for chunk in kept where !chunk.filePath.hasPrefix(destPrefix) && fileManager.fileExists(atPath: chunk.filePath) {
            let sourceDir = chunk.fileURL.deletingLastPathComponent()
            do {
                outcome.moved.append(try move(chunk, store: store, to: root, fileManager: fileManager))
                touchedDirectories.insert(sourceDir)
            } catch {
                outcome.failed.append(Failure(chunk: chunk, reason: error.localizedDescription))
            }
        }
        // Remove now-empty old day folders without touching anything else.
        for dir in touchedDirectories {
            if let contents = try? fileManager.contentsOfDirectory(atPath: dir.path), contents.isEmpty {
                try? fileManager.removeItem(at: dir)
            }
        }
        return outcome
    }

    private static func move(_ chunk: ChunkRecord, store: Store, to root: URL, fileManager: FileManager) throws -> ChunkRecord {
        let source = chunk.fileURL
        let folder = StorageLayout.dayDirectory(root: root, day: chunk.day)
        try StorageLayout.ensureDirectory(folder)
        // Two chunks can share a name when they started in the same second on different disks.
        var target = folder.appendingPathComponent(source.lastPathComponent)
        var suffix = 2
        while fileManager.fileExists(atPath: target.path) {
            let stem = source.deletingPathExtension().lastPathComponent
            target = folder.appendingPathComponent("\(stem)-\(suffix).\(source.pathExtension)")
            suffix += 1
        }
        try fileManager.copyItem(at: source, to: target)
        let attributes = try fileManager.attributesOfItem(atPath: target.path)
        guard (attributes[.size] as? NSNumber)?.int64Value == chunk.byteCount else {
            try? fileManager.removeItem(at: target)
            throw CocoaError(.fileWriteUnknown)
        }
        // Update index first, then remove the old file so a crash never leaves a dangling index.
        var record = chunk
        record.filePath = target.standardizedFileURL.path
        try store.updateChunk(record)
        try? fileManager.removeItem(at: source)
        return record
    }
}
