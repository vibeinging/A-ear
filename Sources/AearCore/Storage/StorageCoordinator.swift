import Foundation

/// Where the next chunk goes.
public enum StorageRoute: Equatable, Sendable {
    case primary(URL)
    case staging
    /// Recording has to stop until this changes; the associated value says why.
    case paused(String)
}

public struct StorageStatus: Equatable, Sendable {
    public var route: StorageRoute
    /// Why the recordings location is not in use; nil while it is.
    public var primaryProblem: String?
    /// The recordings location as it was last resolved.
    public var primaryURL: URL?
    /// "默认位置" or the volume and folder the user picked.
    public var primaryName: String
    public var primaryFreeBytes: Int64?
    public var primaryWritable: Bool
    /// Free bytes on the volume chunks are being written to now.
    public var currentFreeBytes: Int64?
    public var stagingBytes: Int64

    public var isOnPrimary: Bool {
        if case .primary = route { return true }
        return false
    }

    /// Before the first look.
    public static let initial = StorageStatus(
        route: .staging, primaryProblem: nil, primaryURL: nil, primaryName: "", primaryFreeBytes: nil,
        primaryWritable: false, currentFreeBytes: nil, stagingBytes: 0
    )
}

public enum StorageEvent: Equatable, Sendable {
    case fellBackToStaging(reason: String)
    case returnedToPrimary(URL)
    case paused(String)
    case resumed
}

/// Decides, chunk by chunk, whether recordings go to their location or — while that cannot be
/// reached — to the staging folder on the internal disk, and when recording has to stop for
/// lack of space. Nothing here touches audio; the recorder just asks for the next directory.
public final class StorageCoordinator: @unchecked Sendable {
    public static let defaultStagingLimitBytes = Int64.gibibyte

    private let lock = NSLock()
    private let probing: VolumeProbing
    private let fileManager: FileManager
    private var primary: StorageLocation
    private var stagingLimitBytes: Int64
    private var diskGuard: DiskGuard
    private var status: StorageStatus
    private var hasProbed = false

    /// Reported on the thread that triggered the change — a timer, or the recorder asking
    /// for a directory. Listeners must not call back into the coordinator synchronously.
    public var onEvent: (@Sendable (StorageEvent) -> Void)?

    public init(
        primary: StorageLocation,
        stagingLimitBytes: Int64 = StorageCoordinator.defaultStagingLimitBytes,
        diskGuard: DiskGuard = DiskGuard(),
        probing: VolumeProbing = RealVolumeProbing(),
        fileManager: FileManager = .default
    ) {
        self.primary = primary
        self.stagingLimitBytes = max(0, stagingLimitBytes)
        self.diskGuard = diskGuard
        self.probing = probing
        self.fileManager = fileManager
        status = StorageStatus(
            route: .staging, primaryProblem: nil, primaryURL: nil, primaryName: "", primaryFreeBytes: nil,
            primaryWritable: false, currentFreeBytes: nil, stagingBytes: 0
        )
    }

    /// Applies new settings. The next `refresh()` reports where things stand.
    public func update(primary: StorageLocation, stagingLimitBytes: Int64, diskGuard: DiskGuard) {
        lock.lock()
        self.primary = primary
        self.stagingLimitBytes = max(0, stagingLimitBytes)
        self.diskGuard = diskGuard
        hasProbed = false
        status.primaryURL = nil
        lock.unlock()
    }

    public var current: StorageStatus {
        lock.lock()
        defer { lock.unlock() }
        return status
    }

    /// Looks at the disks in full: is the location there, can it be written to, how much room.
    @discardableResult
    public func refresh() -> StorageStatus {
        lock.lock()
        let events = recompute(thorough: true)
        let snapshot = status
        lock.unlock()
        for event in events { onEvent?(event) }
        return snapshot
    }

    /// The day folder for a chunk starting at `ms`, or nil when recording has to stop.
    /// Called on the recorder's writer queue right before a chunk is created, so it only
    /// checks whether the drive is still there; the full look happens on `refresh()`.
    public func dayDirectory(forMS ms: Int64) -> URL? {
        lock.lock()
        var events: [StorageEvent] = []
        // A drive unplugged since the last check must not be handed the next chunk.
        if case .primary(let url) = status.route, !probing.directoryExists(url) {
            events = recompute(thorough: false)
        }
        let directory: URL?
        switch status.route {
        case .primary(let url):
            directory = StorageLayout.dayDirectory(root: url, day: DayTime.dayKey(forMS: ms))
        case .staging:
            directory = StorageLayout.dayDirectory(root: StorageLayout.stagingDirectory, day: DayTime.dayKey(forMS: ms))
        case .paused:
            directory = nil
        }
        lock.unlock()
        for event in events { onEvent?(event) }
        return directory
    }

    // MARK: - Internals

    /// `thorough` resolves the location and tests whether it can be written to; without it
    /// only the presence of the location found last time is checked.
    private func recompute(thorough: Bool) -> [StorageEvent] {
        let resolved: URL?
        if thorough || status.primaryURL == nil {
            resolved = primary.resolve()
            if primary == .defaultFolder, let resolved, !probing.directoryExists(resolved) {
                try? StorageLayout.ensureDirectory(resolved)
            }
        } else {
            resolved = status.primaryURL
        }

        var problem: String?
        // A location that is there but out of room stops recording outright; only one that
        // cannot be reached hands over to staging.
        var noRoom: String?
        var writable = false
        var free: Int64?
        if let resolved, probing.directoryExists(resolved) {
            writable = thorough ? probing.isWritable(resolved) : status.primaryWritable
            if writable {
                free = probing.freeBytes(at: resolved) ?? status.primaryFreeBytes
                if diskGuard.level(freeBytes: free) == .critical {
                    noRoom = "录音盘只剩 \(ByteSize.string(free ?? 0))，低于 \(ByteSize.string(diskGuard.criticalBytes))"
                }
            } else {
                problem = "存储位置不能写入（只读，或没有写入权限）"
            }
        } else {
            problem = primary == .defaultFolder ? "找不到默认录音文件夹" : "存储位置不可用"
        }

        var next = status
        next.primaryURL = resolved
        next.primaryName = thorough || status.primaryName.isEmpty ? Self.label(primary, resolved: resolved) : status.primaryName
        next.primaryProblem = noRoom ?? problem
        next.primaryFreeBytes = free
        next.primaryWritable = writable
        next.stagingBytes = thorough ? StorageLayout.size(ofDirectory: StorageLayout.stagingDirectory, fileManager) : status.stagingBytes

        let route: StorageRoute
        if let noRoom {
            route = .paused(noRoom)
            next.currentFreeBytes = free
        } else if problem == nil, let resolved {
            route = .primary(resolved)
            next.currentFreeBytes = free
        } else {
            // The internal disk takes over until the location is back — if it has the room.
            let internalFree = probing.freeBytes(at: StorageLayout.applicationSupportDirectory)
            next.currentFreeBytes = internalFree
            let why = problem ?? "录音位置不可用"
            if next.stagingBytes >= stagingLimitBytes {
                route = .paused("暂存区已满（上限 \(ByteSize.string(stagingLimitBytes))），\(why)")
            } else if diskGuard.level(freeBytes: internalFree) == .critical {
                route = .paused("暂存盘只剩 \(ByteSize.string(internalFree ?? 0))，\(why)")
            } else {
                route = .staging
            }
        }
        next.route = route

        let old = status.route
        status = next
        guard hasProbed else {
            // The first look after launch is where things stand, not a change — except that
            // starting out paused must still be reported.
            hasProbed = true
            if case .paused(let reason) = route { return [.paused(reason)] }
            return []
        }
        return Self.events(from: old, to: route, problem: problem)
    }

    private static func events(from old: StorageRoute, to route: StorageRoute, problem: String?) -> [StorageEvent] {
        let wasPaused: Bool
        if case .paused = old { wasPaused = true } else { wasPaused = false }
        switch route {
        case .primary(let url):
            // Staying put is not news; refresh() runs every few minutes.
            if old == route { return [] }
            return wasPaused ? [.resumed, .returnedToPrimary(url)] : [.returnedToPrimary(url)]
        case .paused(let reason):
            return [.paused(reason)]
        case .staging:
            if old == route { return [] }
            let fell: StorageEvent = .fellBackToStaging(reason: problem ?? "录音位置不可用")
            return wasPaused ? [.resumed, fell] : [fell]
        }
    }

    private static func label(_ location: StorageLocation, resolved: URL?) -> String {
        switch location {
        case .defaultFolder:
            return "默认位置"
        case .folder:
            guard let resolved else { return "自定义位置" }
            let volume = (try? resolved.resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName
            return [volume, resolved.lastPathComponent].compactMap { $0 }.joined(separator: " / ")
        }
    }
}
