import XCTest
@testable import AearCore

/// Points A-ear's data at a scratch folder for the duration of a test, so nothing touches
/// the real Application Support folder.
class AearTestCase: XCTestCase {
    var scratch: URL!
    private var previousRoot: URL!

    override func setUpWithError() throws {
        previousRoot = StorageLayout.applicationSupportDirectory
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("aear-tests-\(UUID().uuidString)", isDirectory: true)
        try StorageLayout.ensureDirectory(scratch)
        StorageLayout.useRoot(scratch)
    }

    override func tearDownWithError() throws {
        StorageLayout.useRoot(previousRoot)
        try? FileManager.default.removeItem(at: scratch)
    }

    var storeURL: URL { scratch.appendingPathComponent("index.sqlite3") }

    /// A dummy chunk file on disk.
    @discardableResult
    func writeFile(_ url: URL, bytes: Int) throws -> URL {
        try StorageLayout.ensureDirectory(url.deletingLastPathComponent())
        try Data(repeating: 0, count: bytes).write(to: url)
        return url
    }

    /// A chunk that starts at 14:30:05 on the day its folder is named after.
    func chunkRecord(_ url: URL, byteCount: Int? = nil) -> ChunkRecord {
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value
        let startMS = ChunkFileName.startMS(forFile: url) ?? 0
        return ChunkRecord(
            startMS: startMS, durationMS: 300_000, day: url.deletingLastPathComponent().lastPathComponent,
            filePath: url.path, byteCount: byteCount.map(Int64.init) ?? size ?? 0, deviceName: "测试麦克风"
        )
    }

    /// Local time on 2026-12-04.
    func ms(hour: Int, minute: Int, day: String = "2026-12-04") -> Int64 {
        (DayTime.dayStartMS(forDay: day) ?? 0) + Int64(hour * 3600 + minute * 60) * 1000
    }

    func noon(on day: String) -> Date {
        Date(timeIntervalSince1970: TimeInterval(ms(hour: 12, minute: 0, day: day)) / 1000)
    }
}

/// Real file system answers, with a few scripted overrides.
final class FakeProbing: VolumeProbing, @unchecked Sendable {
    /// Folders reported as missing although they exist — a drive "unplugged".
    var hidden: Set<String> = []
    var readOnly: Set<String> = []
    /// Free bytes by folder name.
    var free: [String: Int64] = [:]
    private let real = RealVolumeProbing()

    func directoryExists(_ url: URL) -> Bool {
        !hidden.contains(url.path) && real.directoryExists(url)
    }

    func isWritable(_ url: URL) -> Bool {
        !readOnly.contains(url.path) && real.isWritable(url)
    }

    func freeBytes(at url: URL) -> Int64? {
        free[url.lastPathComponent] ?? real.freeBytes(at: url)
    }
}

/// Thread-safe list for callbacks that arrive on other queues.
final class EventBox<Event>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Event] = []

    func push(_ event: Event) {
        lock.lock()
        stored.append(event)
        lock.unlock()
    }

    var items: [Event] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}
