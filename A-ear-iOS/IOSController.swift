import AVFoundation
import AearCore
import Combine
import Foundation

/// Coordinates storage, Watch ingestion, direct iPhone recording, on-device transcription,
/// audio playback, and encrypted LAN Mac offloading on iOS. Zero cloud sync.
@MainActor
final class IOSController: NSObject, ObservableObject, AVAudioPlayerDelegate {
    enum ModelState: Equatable {
        case checking
        case ready
        case missing
        case downloading(Double)
        case error(String)
    }

    @Published var selectedDay: String {
        didSet { if selectedDay != oldValue { reload() } }
    }
    @Published private(set) var conversations: [Conversation] = []
    @Published private(set) var daySummaries: [DaySummary] = []
    @Published private(set) var speakers: [SpeakerRecord] = []
    @Published var searchQuery = ""
    @Published private(set) var searchResults: [SegmentRecord] = []

    @Published private(set) var modelState: ModelState = .checking
    @Published private(set) var pendingChunks = 0
    @Published private(set) var failedChunks = 0
    @Published private(set) var lastTranscriptionError: String?
    @Published private(set) var playingSegmentID: Int64?
    @Published private(set) var playbackError: String?
    @Published private(set) var isCatchingUpToMac = false
    @Published private(set) var unsyncedLocalCount = 0
    @Published private(set) var iCloudAvailable = false
    @Published private(set) var iCloudDroppedCount = 0
    @Published var iCloudInboxEnabled: Bool = true {
        didSet {
            if iCloudInboxEnabled != oldValue {
                try? store.setValue(Self.iCloudEnabledStoreKey, iCloudInboxEnabled)
            }
        }
    }
    @Published var watchDiscreetMode: Bool = true {
        didSet {
            if watchDiscreetMode != oldValue {
                try? store.setValue(Self.watchDiscreetStoreKey, watchDiscreetMode)
                watchSync.pushWatchDiscreetMode(watchDiscreetMode)
            }
        }
    }

    let watchSync = PhoneSyncManager()
    let phoneRecorder = PhoneRecorder()
    let lanClient = LanMacClient()

    @Published private(set) var liveFinalized: [IOSLiveUtterance] = []
    @Published private(set) var liveVolatile: IOSLiveUtterance?
    @Published private(set) var lastSyncNote: String?

    var liveUtterances: [IOSLiveUtterance] {
        liveFinalized + (liveVolatile.map { [$0] } ?? [])
    }

    var recentSegmentsPreview: [SegmentRecord] {
        let today = DayTime.dayKey(for: Date())
        if selectedDay == today {
            return Array(conversations.flatMap(\.segments).suffix(8))
        }
        return (try? store.recentSegments(limit: 8)) ?? []
    }

    private let store: Store
    private let queue: TranscriptionQueue
    private let liveTranscriber = IOSLiveTranscriber()
    private var runTask: Task<Void, Never>?
    private var liveLifecycleTask: Task<Void, Never>?
    private var isLiveTranscriberBusy = false
    private var catchUpTask: Task<Void, Never>?
    private var player: AVAudioPlayer?
    private var cancellables: Set<AnyCancellable> = []
    private static let syncedIDsStoreKey = "lan_synced_chunk_ids_v1"
    private static let iCloudEnabledStoreKey = "icloud_inbox_enabled_v1"
    private static let watchDiscreetStoreKey = "watch_discreet_mode_v1"

    override init() {
        let store = try! Store()
        self.store = store
        self.queue = TranscriptionQueue(store: store, transcriber: IOSSpeechEngine())
        self.selectedDay = DayTime.dayKey(for: Date())
        self.iCloudInboxEnabled = store.value(Self.iCloudEnabledStoreKey, as: Bool.self) ?? true
        let discreet = store.value(Self.watchDiscreetStoreKey, as: Bool.self) ?? true
        self.watchDiscreetMode = discreet
        super.init()
        phoneRecorder.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        watchSync.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        lanClient.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        watchSync.pushWatchDiscreetMode(discreet)

        watchSync.onChunkReceived = { [weak self] url, startMS, durMS, device in
            self?.ingestChunk(url: url, startMS: startMS, durationMS: durMS, deviceName: device, liveDrafts: [])
        }
        liveTranscriber.onUpdate = { [weak self] finalized, volatile in
            Task { @MainActor [weak self] in
                self?.liveFinalized = finalized
                self?.liveVolatile = volatile
            }
        }
        phoneRecorder.onSessionStarted = { [weak self] startMS in
            guard let self else { return }
            self.lastSyncNote = nil
            self.isLiveTranscriberBusy = true
            let prevLive = self.liveLifecycleTask
            let prevRun = self.runTask
            prevRun?.cancel()
            self.liveLifecycleTask = Task { @MainActor [weak self] in
                _ = await prevLive?.value
                _ = await prevRun?.value
                guard let self else { return }
                guard self.phoneRecorder.isActive else {
                    self.isLiveTranscriberBusy = false
                    return
                }
                await self.liveTranscriber.stopAndWait(keepFinalized: false)
                guard self.phoneRecorder.isActive else {
                    self.isLiveTranscriberBusy = false
                    return
                }
                if self.modelState == .ready {
                    self.liveTranscriber.start(anchorMS: startMS, clearHistory: true)
                } else {
                    self.liveFinalized = []
                    self.liveVolatile = nil
                }
            }
        }
        phoneRecorder.onChunkStarted = { [weak self] startMS in
            guard let self else { return }
            let prevLive = self.liveLifecycleTask
            self.liveLifecycleTask = Task { @MainActor [weak self] in
                _ = await prevLive?.value
                guard let self, self.phoneRecorder.isActive, self.modelState == .ready else { return }
                await self.liveTranscriber.stopAndWait(keepFinalized: true)
                guard self.phoneRecorder.isActive else { return }
                self.liveTranscriber.start(anchorMS: startMS, clearHistory: false)
            }
        }
        phoneRecorder.onLivePCM = { [liveTranscriber] buffer in
            liveTranscriber.feed(buffer)
        }
        phoneRecorder.onSessionStopped = { [weak self] in
            guard let self else { return }
            let prevLive = self.liveLifecycleTask
            self.liveLifecycleTask = Task { @MainActor [weak self] in
                _ = await prevLive?.value
                guard let self else { return }
                await self.liveTranscriber.stopAndWait(keepFinalized: true)
                if !self.phoneRecorder.isActive {
                    self.isLiveTranscriberBusy = false
                    self.kickTranscription()
                }
            }
        }
        phoneRecorder.onChunkSealed = { [weak self] url, startMS, durMS in
            guard let self else { return }
            let drafts = self.liveTranscriber.snapshotUtterances(inStartMS: startMS, endMS: startMS + durMS)
            self.ingestChunk(url: url, startMS: startMS, durationMS: durMS, deviceName: "iPhone", liveDrafts: drafts)
        }
        lanClient.onMacBecameOnline = { [weak self] in
            self?.catchUpUnsyncedChunksToMac()
        }
        lanClient.onMacRecordingChanged = { [weak self] recording in
            self?.watchSync.pushMacRecordingState(recording)
        }

        Task {
            await queue.setEventHandler { [weak self] event in
                Task { @MainActor [weak self] in self?.handle(event) }
            }
        }
        reload()
        loadSpeakers()
        refreshUnsyncedCount()
        checkModel()
    }

    func checkModel() {
        Task {
            let installed = await IOSSpeechEngine.isModelInstalled()
            modelState = installed ? .ready : .missing
            if installed { kickTranscription() }
        }
        Task.detached(priority: .utility) { [weak self] in
            let available = ICloudInbox.isAvailable
            await MainActor.run { [weak self] in
                self?.iCloudAvailable = available
            }
        }
    }

    func downloadModel() {
        modelState = .downloading(0)
        Task {
            do {
                try await IOSSpeechEngine.installModel { [weak self] fraction in
                    Task { @MainActor [weak self] in self?.modelState = .downloading(fraction) }
                }
                modelState = .ready
                kickTranscription()
                if phoneRecorder.state == .recording {
                    let prevLive = liveLifecycleTask
                    liveLifecycleTask = Task { @MainActor [weak self] in
                        _ = await prevLive?.value
                        guard let self, self.phoneRecorder.state == .recording, self.modelState == .ready else { return }
                        self.liveTranscriber.ensureRunning(anchorMS: DayTime.nowMS())
                    }
                }
            } catch {
                modelState = .error(error.localizedDescription)
            }
        }
    }

    func handleAppDidBecomeActive() {
        if phoneRecorder.state == .recording, modelState == .ready {
            let prevLive = liveLifecycleTask
            liveLifecycleTask = Task { @MainActor [weak self] in
                _ = await prevLive?.value
                guard let self, self.phoneRecorder.state == .recording, self.modelState == .ready else { return }
                self.liveTranscriber.ensureRunning(anchorMS: DayTime.nowMS())
            }
        }
    }

    func clearSessionTranscript() {
        guard !phoneRecorder.isActive else { return }
        liveFinalized = []
        liveVolatile = nil
        lastSyncNote = nil
    }

    private func ingestChunk(
        url: URL,
        startMS: Int64,
        durationMS: Int64,
        deviceName: String,
        liveDrafts: [IOSLiveUtterance]
    ) {
        // Local-first persistence: always keep the chunk and any live-transcribed drafts in the
        // phone store so the iOS timeline is never wiped, then sync asynchronously to Mac.
        let macOnline = lanClient.isMacOnline
        ingestLocally(
            url: url,
            startMS: startMS,
            durationMS: durationMS,
            deviceName: deviceName,
            liveDrafts: liveDrafts,
            dropToICloudWhenOffline: !macOnline
        )
        if macOnline {
            if deviceName == "iPhone" {
                lastSyncNote = "已保存在本机时间轴，并自动同步给 Mac"
            }
            catchUpUnsyncedChunksToMac()
        } else if deviceName == "iPhone" {
            lastSyncNote = "已保存在本机时间轴"
        }
    }

    private func ingestLocally(
        url: URL,
        startMS: Int64,
        durationMS: Int64,
        deviceName: String,
        liveDrafts: [IOSLiveUtterance],
        dropToICloudWhenOffline: Bool
    ) {
        let day = DayTime.dayKey(forMS: startMS)
        let bytes = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
        var record = ChunkRecord(
            startMS: startMS,
            durationMS: durationMS,
            day: day,
            filePath: url.path,
            byteCount: bytes,
            deviceName: deviceName
        )
        try? store.insertChunk(&record)
        let insertedID = record.id

        if insertedID > 0, !liveDrafts.isEmpty {
            let endBound = startMS + max(durationMS, 1_000)
            let draftSegments: [SegmentRecord] = liveDrafts.enumerated().compactMap { idx, item in
                let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                let segStart = min(max(item.startMS, startMS), endBound - 1)
                let nextStart = (idx + 1 < liveDrafts.count) ? liveDrafts[idx + 1].startMS : endBound
                let segEnd = max(segStart + 1, min(endBound, nextStart > segStart ? nextStart : endBound))
                return SegmentRecord(
                    chunkID: insertedID,
                    startMS: segStart,
                    endMS: segEnd,
                    day: day,
                    text: trimmed
                )
            }
            try? store.saveDraftSegments(draftSegments, forChunkID: insertedID)
        }

        refreshUnsyncedCount()
        reload()
        kickTranscription()

        // Cross-network relay: if enabled, iCloud Drive is available, and Mac isn't reachable on
        // LAN right now, drop a temporary copy into the personal iCloud Inbox.
        if dropToICloudWhenOffline, iCloudInboxEnabled, iCloudAvailable {
            Task.detached(priority: .utility) { [weak self] in
                let dropped = ICloudInbox.drop(
                    fileURL: url,
                    startMS: startMS,
                    durationMS: durationMS,
                    deviceName: deviceName
                )
                if dropped {
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.iCloudDroppedCount += 1
                        var synced = Set(self.store.value(Self.syncedIDsStoreKey, as: [Int64].self) ?? [])
                        synced.insert(insertedID)
                        try? self.store.setValue(Self.syncedIDsStoreKey, Array(synced.suffix(2000)))
                        self.refreshUnsyncedCount()
                    }
                }
            }
        }
    }

    /// Automatically uploads offline-recorded local chunks to Mac when Mac comes back online on LAN.
    /// Mac deduplicates idempotently and skips chunks overlapping with Mac's own recordings.
    func catchUpUnsyncedChunksToMac() {
        guard lanClient.isMacOnline, catchUpTask == nil else { return }
        catchUpTask = Task { [weak self] in
            guard let self else { return }
            self.isCatchingUpToMac = true
            defer {
                self.isCatchingUpToMac = false
                self.catchUpTask = nil
                self.refreshUnsyncedCount()
            }

            var synced = Set(self.store.value(Self.syncedIDsStoreKey, as: [Int64].self) ?? [])
            let candidates = ((try? self.store.chunks(withAudio: .kept, limit: 200)) ?? [])
                .filter { chunk in
                    guard !synced.contains(chunk.id) else { return false }
                    let resolved = chunk.resolvedFileURL()
                    return FileManager.default.fileExists(atPath: resolved.path)
                }
                .sorted { $0.startMS < $1.startMS }

            self.unsyncedLocalCount = candidates.count
            for chunk in candidates {
                guard self.lanClient.isMacOnline else { break }
                let id = chunk.id
                let url = chunk.resolvedFileURL()
                let ok = await self.lanClient.offloadToMac(
                    fileURL: url,
                    startMS: chunk.startMS,
                    durationMS: chunk.durationMS,
                    deviceName: chunk.deviceName
                )
                if ok {
                    synced.insert(id)
                    try? self.store.setValue(Self.syncedIDsStoreKey, Array(synced.suffix(2000)))
                    self.unsyncedLocalCount = max(0, self.unsyncedLocalCount - 1)
                } else {
                    break
                }
            }
        }
    }

    private func refreshUnsyncedCount() {
        let synced = Set(store.value(Self.syncedIDsStoreKey, as: [Int64].self) ?? [])
        let chunks = (try? store.chunks(withAudio: .kept, limit: 200)) ?? []
        unsyncedLocalCount = chunks.filter { chunk in
            guard !synced.contains(chunk.id) else { return false }
            let resolved = chunk.resolvedFileURL()
            return FileManager.default.fileExists(atPath: resolved.path)
        }.count
    }

    func kickTranscription() {
        guard modelState == .ready, !phoneRecorder.isActive, !isLiveTranscriberBusy, runTask == nil else { return }
        runTask = Task {
            await queue.run()
            let waiting = await queue.pendingCount()
            runTask = nil
            pendingChunks = waiting
            reload()
            if waiting > 0, !Task.isCancelled, !phoneRecorder.isActive, !isLiveTranscriberBusy {
                kickTranscription()
            }
        }
    }

    func retryFailedTranscriptions() {
        lastTranscriptionError = nil
        Task {
            await queue.retryFailed()
            reload()
            kickTranscription()
        }
    }

    func reload() {
        let segs = (try? store.segments(onDay: selectedDay)) ?? []
        conversations = ConversationGrouper.group(segs)
        daySummaries = (try? store.daySummaries(limit: 90)) ?? []
        pendingChunks = (try? store.chunksWithoutTranscript()) ?? 0
        failedChunks = (try? store.transcriptCounts()[.failed]) ?? 0
        lastTranscriptionError = failedChunks > 0 ? (try? store.latestFailedTranscriptError()) : nil
        if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            runSearch()
        }
    }

    func runSearch() {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { searchResults = []; return }
        searchResults = (try? store.searchSegments(query: q, limit: 100)) ?? []
    }

    func loadSpeakers() {
        speakers = (try? store.speakers()) ?? []
    }

    func ensureSelfSpeaker() -> SpeakerRecord {
        if let me = speakers.first(where: { $0.isSelf }) { return me }
        let record = SpeakerRecord(id: "spk_self", name: "我", isSelf: true, source: .manual, updatedMS: DayTime.nowMS())
        try? store.upsertSpeaker(record)
        loadSpeakers()
        return record
    }

    func assignSpeaker(_ speaker: SpeakerRecord?, to segment: SegmentRecord) {
        try? store.updateSegmentSpeaker(segmentID: segment.id, speakerID: speaker?.id, speakerLabel: speaker?.name, source: .manual)
        reload()
    }

    func play(_ segment: SegmentRecord) {
        playbackError = nil
        if playingSegmentID == segment.id {
            player?.stop()
            player = nil
            playingSegmentID = nil
            return
        }
        guard let chunk = try? store.chunk(id: segment.chunkID) else {
            playbackError = "找不到这段录音文件"
            return
        }
        let resolvedURL = chunk.resolvedFileURL()
        guard FileManager.default.fileExists(atPath: resolvedURL.path) else {
            playbackError = "找不到这段录音文件"
            return
        }
        do {
            if !phoneRecorder.isActive {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default)
                try session.setActive(true)
            }
            let p = try AVAudioPlayer(contentsOf: resolvedURL)
            p.delegate = self
            p.prepareToPlay()
            let offset = Double(segment.offsetMS(chunkStartMS: chunk.startMS)) / 1000.0
            p.currentTime = min(max(0, offset), max(0, p.duration - 0.1))
            p.play()
            player = p
            playingSegmentID = segment.id
        } catch {
            playbackError = "播放失败：\(error.localizedDescription)"
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.playingSegmentID = nil
            self?.player = nil
        }
    }

    private func handle(_ event: TranscriptionEvent) {
        if case .failed(_, let reason) = event {
            lastTranscriptionError = reason
        }
        reload()
    }
}
