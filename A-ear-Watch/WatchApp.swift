import SwiftUI

@main
struct AearWatchApp: App {
    @StateObject private var sync = WatchSyncManager()
    @StateObject private var recorder: WatchRecorder

    init() {
        let sync = WatchSyncManager()
        _sync = StateObject(wrappedValue: sync)
        _recorder = StateObject(wrappedValue: WatchRecorder(sync: sync))
    }

    var body: some Scene {
        WindowGroup {
            WatchContentView(recorder: recorder, sync: sync)
        }
    }
}
