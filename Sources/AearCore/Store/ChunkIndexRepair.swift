import Foundation

/// Brings the index in line with what is on disk. After a crash or force quit there can be
/// chunk files without a row (the app died between sealing and inserting), and rows whose
/// file is gone (removed by hand, or left on a drive that was reformatted).
public enum ChunkIndexRepair {
    public struct Outcome: Equatable, Sendable {
        /// Chunk files that were on disk but not in the index.
        public var added: [ChunkRecord] = []
        /// Indexed chunks whose file is no longer there.
        public var missing: [ChunkRecord] = []
    }

    /// - Parameter inspect: Duration in milliseconds of a chunk file, nil when it cannot be read.
    public static func repair(
        store: Store, roots: [URL], inspect: (URL) -> Int64?, fileManager: FileManager = .default
    ) -> Outcome {
        var outcome = Outcome()
        for root in roots {
            let days = (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            for day in days {
                guard isDayFolder(day) else { continue }
                let files = (try? fileManager.contentsOfDirectory(at: day, includingPropertiesForKeys: nil)) ?? []
                for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
                where file.pathExtension == ChunkFileName.compressedExtension {
                    guard let startMS = ChunkFileName.startMS(forFile: file), (try? store.chunk(atPath: file.path)) == nil else { continue }
                    guard let durationMS = inspect(file) else { continue }
                    var record = ChunkRecord(
                        startMS: startMS, durationMS: durationMS, day: day.lastPathComponent, filePath: file.path,
                        byteCount: size(of: file, fileManager), deviceName: "未知", origin: .recovered
                    )
                    if (try? store.insertChunk(&record)) != nil { outcome.added.append(record) }
                }
            }
        }
        for chunk in (try? store.chunks(withAudio: .kept)) ?? [] where !fileManager.fileExists(atPath: chunk.filePath) {
            var record = chunk
            record.audioState = .missing
            if (try? store.updateChunk(record)) != nil { outcome.missing.append(record) }
        }
        return outcome
    }

    private static func isDayFolder(_ url: URL) -> Bool {
        url.lastPathComponent.count == 10 && DayTime.dayOrdinal(url.lastPathComponent) != nil
    }

    private static func size(of url: URL, _ fileManager: FileManager) -> Int64 {
        ((try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }
}
