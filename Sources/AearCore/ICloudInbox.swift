import Foundation

/// Ephemeral iCloud Drive drop-box ("temporary post office") for cross-network delivery when
/// iPhone/Watch and Mac are NOT on the same Wi-Fi.
///
/// Design:
/// - iPhone drops `<stem>.<ext>` + `<stem>.json` into `iCloud.com.four.aear/Documents/Inbox/`.
/// - Mac pulls ready items into its local `Recordings/YYYY-MM-DD/`, runs deduplication + Silero
///   VAD + transcription + CAM++ voiceprints, and IMMEDIATELY deletes both files from iCloud so
///   zero historical audio accumulates in the cloud.
public enum ICloudInbox {
    public static let containerIdentifier = "iCloud.com.four.aear"

    public struct Envelope: Codable, Equatable, Sendable {
        public var startMS: Int64
        public var durationMS: Int64
        public var day: String
        public var deviceName: String
        public var fileExt: String

        public init(startMS: Int64, durationMS: Int64, day: String, deviceName: String, fileExt: String) {
            self.startMS = startMS
            self.durationMS = durationMS
            self.day = day
            self.deviceName = deviceName
            self.fileExt = fileExt
        }
    }

    public struct DrainedChunk: Sendable {
        public var fileURL: URL
        public var startMS: Int64
        public var durationMS: Int64
        public var day: String
        public var deviceName: String
        public var byteCount: Int64
    }

    /// Resolves the `Documents/Inbox` directory inside the app's iCloud Drive container.
    /// On unsandboxed macOS builds without an iCloud entitlement, falls back directly to
    /// `~/Library/Mobile Documents/iCloud~com~four~aear/Documents/Inbox` if iCloud Drive is signed in.
    public static func inboxDirectory(fileManager: FileManager = .default) -> URL? {
        if let container = fileManager.url(forUbiquityContainerIdentifier: containerIdentifier) {
            return container
                .appendingPathComponent("Documents", isDirectory: true)
                .appendingPathComponent("Inbox", isDirectory: true)
        }
        #if os(macOS)
        let mobileDocs = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents", isDirectory: true)
        guard fileManager.fileExists(atPath: mobileDocs.path) else { return nil }
        return mobileDocs
            .appendingPathComponent("iCloud~com~four~aear/Documents/Inbox", isDirectory: true)
        #else
        return nil
        #endif
    }

    public static var isAvailable: Bool {
        inboxDirectory() != nil
    }

    /// Drops an audio chunk + JSON envelope into iCloud Drive `Inbox/` for Mac to pick up.
    /// Writes audio first, then atomically writes `.json` as the ready marker.
    @discardableResult
    public static func drop(
        fileURL: URL,
        startMS: Int64,
        durationMS: Int64,
        deviceName: String,
        inboxOverride: URL? = nil,
        fileManager: FileManager = .default
    ) -> Bool {
        guard let inbox = inboxOverride ?? inboxDirectory(fileManager: fileManager) else { return false }
        let ext = (fileURL.pathExtension.isEmpty ? "m4a" : fileURL.pathExtension).lowercased()
        guard let data = try? Data(contentsOf: fileURL),
              !data.isEmpty,
              data.count <= LanSecurity.maxUploadBytes,
              LanSecurity.isValidAudio(data: data, fileExtension: ext) else {
            return false
        }

        let day = DayTime.dayKey(forMS: startMS)
        let stem = "\(day)_\(startMS)_\(UUID().uuidString.prefix(6))"
        let audioDest = inbox.appendingPathComponent("\(stem).\(ext)")
        let metaDest = inbox.appendingPathComponent("\(stem).json")

        do {
            try fileManager.createDirectory(at: inbox, withIntermediateDirectories: true)
            try data.write(to: audioDest, options: .atomic)
            let envelope = Envelope(
                startMS: startMS,
                durationMS: max(durationMS, 1_000),
                day: day,
                deviceName: deviceName,
                fileExt: ext
            )
            let metaData = try JSONEncoder().encode(envelope)
            try metaData.write(to: metaDest, options: .atomic)
            return true
        } catch {
            try? fileManager.removeItem(at: audioDest)
            try? fileManager.removeItem(at: metaDest)
            return false
        }
    }

    /// Pulls all ready chunks from iCloud `Inbox/` into Mac's local recordings directory and
    /// immediately deletes them from iCloud so no audio accumulates in the cloud.
    public static func drainReadyItems(
        destinationRoot: (Int64) -> URL,
        inboxOverride: URL? = nil,
        fileManager: FileManager = .default
    ) -> [DrainedChunk] {
        guard let inbox = inboxOverride ?? inboxDirectory(fileManager: fileManager),
              let entries = try? fileManager.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil) else {
            return []
        }

        // 1. Kick off iCloud downloads for any placeholder (`.foo.icloud`) files.
        for url in entries where url.pathExtension == "icloud" {
            try? fileManager.startDownloadingUbiquitousItem(at: url)
        }

        // 2. Process every ready `.json` envelope whose audio file is present locally.
        var drained: [DrainedChunk] = []
        let metas = entries.filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix(".") }
        for metaURL in metas {
            guard let metaData = try? Data(contentsOf: metaURL),
                  let env = try? JSONDecoder().decode(Envelope.self, from: metaData) else {
                continue
            }
            let ext = env.fileExt.lowercased()
            let stem = metaURL.deletingPathExtension().lastPathComponent
            let audioURL = inbox.appendingPathComponent("\(stem).\(ext)")

            // If audio hasn't finished downloading from iCloud yet, wait for next pass.
            guard fileManager.fileExists(atPath: audioURL.path) else {
                let placeholder = inbox.appendingPathComponent(".\(stem).\(ext).icloud")
                if fileManager.fileExists(atPath: placeholder.path) {
                    try? fileManager.startDownloadingUbiquitousItem(at: placeholder)
                }
                continue
            }

            guard let audioData = try? Data(contentsOf: audioURL),
                  !audioData.isEmpty,
                  audioData.count <= LanSecurity.maxUploadBytes,
                  LanSecurity.isValidAudio(data: audioData, fileExtension: ext) else {
                // Corrupt or invalid payload: clean up both files so inbox never stalls.
                try? fileManager.removeItem(at: audioURL)
                try? fileManager.removeItem(at: metaURL)
                continue
            }

            let day = DayTime.dayKey(forMS: env.startMS)
            let folder = destinationRoot(env.startMS)
            do {
                try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
                let fileStem = DayTime.chunkFileStem(forMS: env.startMS)
                var dest = folder.appendingPathComponent("\(fileStem).\(ext)")
                var suffix = 1
                while fileManager.fileExists(atPath: dest.path) {
                    dest = folder.appendingPathComponent("\(fileStem)-\(suffix).\(ext)")
                    suffix += 1
                }
                try audioData.write(to: dest, options: .atomic)
                // Consume-and-delete: remove from iCloud immediately after local atomic write succeeds.
                try? fileManager.removeItem(at: audioURL)
                try? fileManager.removeItem(at: metaURL)

                drained.append(DrainedChunk(
                    fileURL: dest,
                    startMS: env.startMS,
                    durationMS: max(env.durationMS, 1_000),
                    day: day,
                    deviceName: env.deviceName.isEmpty ? "Apple Watch" : env.deviceName,
                    byteCount: Int64(audioData.count)
                ))
            } catch {
                // Keep in iCloud inbox to retry on next poll if local disk write failed.
                continue
            }
        }
        return drained
    }
}
