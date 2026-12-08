import Foundation

/// Holds the system awake while recording. Manual sleep still interrupts; idle sleep does not.
public final class KeepAwake: @unchecked Sendable {
    private var token: (any NSObjectProtocol)?
    private let lock = NSLock()

    public init() {}

    public func begin(reason: String) {
        lock.lock()
        defer { lock.unlock() }
        guard token == nil else { return }
        token = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .userInitiated],
            reason: reason
        )
    }

    public func end() {
        lock.lock()
        defer { lock.unlock() }
        guard let token else { return }
        ProcessInfo.processInfo.endActivity(token)
        self.token = nil
    }

    deinit {
        if let token { ProcessInfo.processInfo.endActivity(token) }
    }
}
