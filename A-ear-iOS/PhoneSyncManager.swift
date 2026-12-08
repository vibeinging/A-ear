import AVFoundation
import AearCore
import Foundation
import WatchConnectivity

/// Receives sealed `.m4a` audio chunks from Apple Watch via `WCSession` and hands them to the
/// iPhone store & offline transcription queue.
@MainActor
final class PhoneSyncManager: NSObject, ObservableObject {
    @Published private(set) var isWatchPaired = false
    @Published private(set) var isWatchAppInstalled = false
    @Published private(set) var isWatchReachable = false
    @Published private(set) var watchRecording = false
    @Published private(set) var watchBattery: Float = -1
    @Published private(set) var watchPendingFiles = 0
    @Published private(set) var receivedCount = 0

    var onChunkReceived: ((URL, Int64, Int64, String) -> Void)?

    override init() {
        super.init()
        if WCSession.isSupported() {
            let session = WCSession.default
            session.delegate = self
            session.activate()
        }
    }

    private func applyContext(_ context: [String: Any]) {
        if let rec = context["watchRecording"] as? Bool { watchRecording = rec }
        if let bat = context["watchBattery"] as? Float { watchBattery = bat }
        else if let bat = context["watchBattery"] as? Double { watchBattery = Float(bat) }
        if let pending = context["watchPendingFiles"] as? Int { watchPendingFiles = pending }
    }

    private var lastMacRecording = false
    private var lastWatchDiscreetMode = true

    func pushMacRecordingState(_ recording: Bool) {
        lastMacRecording = recording
        pushCombinedContext()
    }

    func pushWatchDiscreetMode(_ discreet: Bool) {
        lastWatchDiscreetMode = discreet
        pushCombinedContext()
    }

    private func pushCombinedContext() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        try? WCSession.default.updateApplicationContext([
            "macRecording": lastMacRecording,
            "watchDiscreetMode": lastWatchDiscreetMode,
            "updatedAtMS": DayTime.nowMS(),
        ])
    }
}

extension PhoneSyncManager: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        let paired = session.isPaired
        let installed = session.isWatchAppInstalled
        let reachable = session.isReachable
        let ctx = session.receivedApplicationContext
        Task { @MainActor [weak self] in
            self?.isWatchPaired = paired
            self?.isWatchAppInstalled = installed
            self?.isWatchReachable = reachable
            self?.applyContext(ctx)
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor [weak self] in self?.isWatchReachable = reachable }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor [weak self] in self?.applyContext(applicationContext) }
    }

    /// Moves the Watch `.m4a` out of the ephemeral inbox immediately (WCSession deletes the source
    /// file as soon as this delegate method returns).
    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        let meta = file.metadata ?? [:]
        let startMS = (meta["startMS"] as? Int64)
            ?? (meta["startMS"] as? NSNumber)?.int64Value
            ?? DayTime.nowMS()
        let day = (meta["day"] as? String) ?? DayTime.dayKey(forMS: startMS)
        let deviceName = (meta["deviceName"] as? String) ?? "Apple Watch"

        let folder = StorageLayout.dayDirectory(root: StorageLayout.defaultRecordingsDirectory, day: day)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stem = DayTime.chunkFileStem(forMS: startMS)
        var dest = folder.appendingPathComponent("\(stem).m4a")
        var suffix = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = folder.appendingPathComponent("\(stem)-\(suffix).m4a")
            suffix += 1
        }
        do {
            try FileManager.default.moveItem(at: file.fileURL, to: dest)
        } catch {
            try? FileManager.default.copyItem(at: file.fileURL, to: dest)
        }

        var durationMS = (meta["durationMS"] as? Int64)
            ?? (meta["durationMS"] as? NSNumber)?.int64Value
            ?? 0
        if durationMS <= 0, let audio = try? AVAudioFile(forReading: dest) {
            durationMS = Int64(Double(audio.length) / max(audio.processingFormat.sampleRate, 1) * 1000)
        }

        Task { @MainActor [weak self] in
            self?.receivedCount += 1
            self?.onChunkReceived?(dest, startMS, max(durationMS, 1_000), deviceName)
        }
    }
}
