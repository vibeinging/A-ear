import AearCore
import Foundation
import WatchConnectivity

/// Transfers sealed `.m4a` chunks from Apple Watch to iPhone in the background using
/// `WCSession.transferFile`, deleting each Watch file only after delivery is confirmed.
@MainActor
final class WatchSyncManager: NSObject, ObservableObject {
    @Published private(set) var pendingTransferCount = 0
    @Published private(set) var isPhoneReachable = false
    @Published private(set) var isMacRecording = false
    @Published var discreetMode: Bool {
        didSet {
            UserDefaults.standard.set(discreetMode, forKey: Self.discreetModeKey)
        }
    }

    private static let discreetModeKey = "watch_discreet_mode_v1"

    nonisolated static var pendingDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PendingChunks", isDirectory: true)
    }

    override init() {
        let saved = UserDefaults.standard.object(forKey: Self.discreetModeKey) as? Bool
        self.discreetMode = saved ?? true
        super.init()
        if WCSession.isSupported() {
            let session = WCSession.default
            session.delegate = self
            session.activate()
        }
        refreshPendingCount()
    }

    func enqueueChunk(fileURL: URL, startMS: Int64, durationMS: Int64, bookmarksMS: [Int64]) {
        guard WCSession.isSupported() else { return }
        let metadata: [String: Any] = [
            "startMS": startMS,
            "durationMS": durationMS,
            "day": DayTime.dayKey(forMS: startMS),
            "deviceName": "Apple Watch",
            "bookmarksMS": bookmarksMS,
        ]
        WCSession.default.transferFile(fileURL, metadata: metadata)
        refreshPendingCount()
    }

    /// Re-queues any local `.m4a` chunks left on disk (e.g. after a reboot) that are not already
    /// in `WCSession.default.outstandingFileTransfers`.
    func enqueuePendingLocalFiles() {
        guard WCSession.isSupported() else { return }
        let folder = Self.pendingDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
        let inFlight = Set(WCSession.default.outstandingFileTransfers.map { $0.file.fileURL.lastPathComponent })
        for url in files where url.pathExtension == "m4a" && !inFlight.contains(url.lastPathComponent) {
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let created = (attrs?[.creationDate] as? Date) ?? Date()
            let startMS = DayTime.milliseconds(of: created)
            enqueueChunk(fileURL: url, startMS: startMS, durationMS: 0, bookmarksMS: [])
        }
        refreshPendingCount()
    }

    func pushWatchStatus(isRecording: Bool, batteryLevel: Float) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        let context: [String: Any] = [
            "watchRecording": isRecording,
            "watchBattery": batteryLevel,
            "watchPendingFiles": pendingTransferCount,
            "updatedAtMS": DayTime.nowMS(),
        ]
        try? WCSession.default.updateApplicationContext(context)
    }

    private func refreshPendingCount() {
        let local = (try? FileManager.default.contentsOfDirectory(at: Self.pendingDirectory, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "m4a" }.count ?? 0
        pendingTransferCount = local
    }
}

extension WatchSyncManager: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        let macRec = (session.receivedApplicationContext["macRecording"] as? Bool) ?? false
        let discreet = session.receivedApplicationContext["watchDiscreetMode"] as? Bool
        Task { @MainActor [weak self] in
            self?.isPhoneReachable = session.isReachable
            self?.isMacRecording = macRec
            if let discreet { self?.discreetMode = discreet }
            self?.refreshPendingCount()
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        let macRec = applicationContext["macRecording"] as? Bool
        let discreet = applicationContext["watchDiscreetMode"] as? Bool
        Task { @MainActor [weak self] in
            if let macRec { self?.isMacRecording = macRec }
            if let discreet { self?.discreetMode = discreet }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor [weak self] in
            self?.isPhoneReachable = session.isReachable
        }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        if error == nil {
            try? FileManager.default.removeItem(at: fileTransfer.file.fileURL)
        }
        Task { @MainActor [weak self] in
            self?.refreshPendingCount()
        }
    }
}
