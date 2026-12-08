import AearCore
import Foundation

/// Launch-time switches. They exist so the app can be exercised end to end on a Mac that
/// has no microphone, and on a data folder that is not the real one.
enum AppEnvironment {
    struct Overrides: Equatable {
        var dataDirectory: URL?
        /// An audio file replayed in a loop as if it were the microphone.
        var replayFile: URL?
        /// Seconds after launch during which the recordings location "disappears".
        var unplug: ClosedRange<Double>?
        var exitAfter: Double?
        /// A folder to use as the recordings location from the start.
        var externalFolder: URL?
        var chunkSeconds: Double?
        /// Optional main-window tab (`timeline` / `todos` / `settings`) to open immediately on launch.
        var openSection: String?
        /// Whether to immediately show the floating Todo panel in pinned mode (without persisting to UserDefaults).
        var showFloatingTodo: Bool = false

        static let none = Overrides()
    }

    static func overrides(from environment: [String: String]) -> Overrides {
        var overrides = Overrides()
        func folder(_ key: String) -> URL? {
            environment[key].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        }
        func number(_ key: String) -> Double? {
            environment[key].flatMap(Double.init)
        }
        overrides.dataDirectory = folder("AEAR_DATA_DIR")
        overrides.replayFile = environment["AEAR_REPLAY"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        if let text = environment["AEAR_UNPLUG"] {
            let bounds = text.split(separator: "-").compactMap { Double($0) }
            if bounds.count == 2, bounds[0] < bounds[1] { overrides.unplug = bounds[0]...bounds[1] }
        }
        overrides.exitAfter = number("AEAR_EXIT_AFTER")
        overrides.externalFolder = folder("AEAR_STORAGE")
        overrides.chunkSeconds = number("AEAR_CHUNK_SECONDS")
        overrides.openSection = environment["AEAR_OPEN_WINDOW"].flatMap { $0.isEmpty ? nil : $0.lowercased() }
        overrides.showFloatingTodo = environment["AEAR_SHOW_FLOATING_TODO"] == "1"
        return overrides
    }

    static func apply(_ overrides: Overrides) {
        if let directory = overrides.dataDirectory {
            StorageLayout.useRoot(directory)
        }
    }
}

/// Answers like the real file system, except that one folder is reported missing during a
/// time window — an unplugged drive, simulated without touching the drive.
final class WindowedProbing: VolumeProbing, @unchecked Sendable {
    private let base: VolumeProbing
    private let hidden: URL
    private let window: ClosedRange<Double>
    private let started = Date()

    init(base: VolumeProbing, hiding url: URL, during window: ClosedRange<Double>) {
        self.base = base
        self.hidden = url
        self.window = window
    }

    private func isHidden(_ url: URL) -> Bool {
        url.standardizedFileURL.path == hidden.standardizedFileURL.path
            && window.contains(Date().timeIntervalSince(started))
    }

    func directoryExists(_ url: URL) -> Bool {
        isHidden(url) ? false : base.directoryExists(url)
    }

    func isWritable(_ url: URL) -> Bool {
        isHidden(url) ? false : base.isWritable(url)
    }

    func freeBytes(at url: URL) -> Int64? {
        base.freeBytes(at: url)
    }
}
