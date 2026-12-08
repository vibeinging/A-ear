import AearCore
import SwiftUI

@main
struct AearApp: App {
    static let mainWindowID = "main"
    static let onboardingWindowID = "onboarding"

    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @StateObject private var controller: RecorderController
    @StateObject private var transcript: TranscriptController
    @StateObject private var updater = AppUpdateController()
    @State private var section = MainWindow.Section.timeline
    @State private var didCheckOnboarding = false
    private let launchOverrides: AppEnvironment.Overrides

    init() {
        let overrides = AppEnvironment.overrides(from: ProcessInfo.processInfo.environment)
        self.launchOverrides = overrides
        AppEnvironment.apply(overrides)
        do {
            let store = try Store()
            let controller = RecorderController(store: store, settingsStore: SettingsStore(store: store), verification: overrides)
            let transcript = TranscriptController(store: store, settings: controller.settings) { [weak controller] kind, message in
                controller?.logEvent(kind, message)
            }
            controller.onChunkIndexed = { [weak transcript] in transcript?.kick() }
            controller.onSettingsChanged = { [weak transcript] settings in transcript?.applySettings(settings) }
            controller.onRecordingStopped = { [weak transcript] in transcript?.stopLiveSession() }
            controller.setLiveAudioHandlers(
                onChunkStarted: { [weak transcript] startMS in transcript?.startLiveSession(anchorMS: startMS) },
                onPCM: { [weak transcript] buffer in transcript?.feedLivePCM(buffer) }
            )
            _controller = StateObject(wrappedValue: controller)
            _transcript = StateObject(wrappedValue: transcript)
            DispatchQueue.main.async {
                controller.launch()
                transcript.start()
            }
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "A-ear 打不开自己的数据库"
            alert.informativeText = "\(error.localizedDescription)\n\n位置：\(StorageLayout.databaseURL.path)"
            alert.runModal()
            exit(1)
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopover(controller: controller, transcript: transcript, updater: updater, section: $section)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: menuBarSymbol)
                if controller.status == .recording {
                    Text(controller.menuBarTimeLabel)
                        .font(.caption)
                        .monospacedDigit()
                }
            }
            .onAppear {
                guard !didCheckOnboarding else { return }
                didCheckOnboarding = true
                if controller.needsOnboarding {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: Self.onboardingWindowID)
                }
                if let target = launchOverrides.openSection {
                    switch target {
                    case "timeline": section = .timeline
                    case "todos": section = .todos
                    case "settings": section = .settings
                    default: break
                    }
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: Self.mainWindowID)
                }
                if launchOverrides.showFloatingTodo {
                    transcript.showFloatingTodoPreview()
                }
                updater.checkOnLaunchIfNeeded()
            }
        }
        .menuBarExtraStyle(.window)

        Window("A-ear", id: Self.mainWindowID) {
            MainWindow(section: $section, recorder: controller, transcript: transcript, updater: updater)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 960, height: 640)
        .defaultLaunchBehavior(.suppressed)

        Window("欢迎使用 A-ear", id: Self.onboardingWindowID) {
            OnboardingView(recorder: controller, transcript: transcript) {
                dismissWindow(id: Self.onboardingWindowID)
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: Self.mainWindowID)
            }
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
    }

    private var menuBarSymbol: String {
        switch controller.status {
        case .idle: return "ear"
        case .recording: return "ear.badge.waveform"
        case .paused, .failed: return "exclamationmark.triangle.fill"
        }
    }
}
