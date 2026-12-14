import AearAudio
import AearCore
import SwiftUI

@main
enum AearApp {
    static let mainWindowID = "main"
    static let onboardingWindowID = "onboarding"

    static func main() {
        if CommandLine.arguments.contains("--transcribe-worker") {
            SpeechEngine.runWorkerCLIAndExit(arguments: CommandLine.arguments)
        }
        if #available(macOS 15.0, *) {
            AearModernApp.main()
        } else {
            AearLegacyApp.main()
        }
    }
}

private enum AearAppBootstrap {
    @MainActor
    static func make() -> (RecorderController, TranscriptController, AppEnvironment.Overrides) {
        let overrides = AppEnvironment.overrides(from: ProcessInfo.processInfo.environment)
        AppEnvironment.apply(overrides)
        do {
            let store = try Store()
            let controller = RecorderController(store: store, settingsStore: SettingsStore(store: store), verification: overrides)
            let transcript = TranscriptController(store: store, settings: controller.settings) { [weak controller] kind, message in
                controller?.logEvent(kind, message)
            }
            transcript.isCallActiveProvider = controller.isCallActiveProvider
            controller.onChunkIndexed = { [weak transcript] in transcript?.kick() }
            controller.onSettingsChanged = { [weak transcript] settings in transcript?.applySettings(settings) }
            controller.onRecordingStopped = { [weak transcript] in transcript?.stopLiveSession() }
            controller.onCallEnded = { [weak transcript] in transcript?.handleCallEnded() }
            controller.onActiveMeetingChanged = { [weak transcript] active in transcript?.setCallLiveCaptionActive(active) }
            controller.setLiveAudioHandlers(
                onChunkStarted: { [weak transcript] startMS in transcript?.startLiveSession(anchorMS: startMS) },
                onPCM: { [weak transcript] buffer in transcript?.feedLivePCM(buffer) }
            )
            DispatchQueue.main.async {
                controller.launch()
                transcript.start()
            }
            return (controller, transcript, overrides)
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "A-ear 打不开自己的数据库"
            alert.informativeText = "\(error.localizedDescription)\n\n位置：\(StorageLayout.databaseURL.path)"
            alert.runModal()
            exit(1)
        }
    }

    @MainActor
    static func menuBarSymbol(for controller: RecorderController) -> String {
        switch controller.status {
        case .idle, .standby: return "ear"
        case .recording:
            return (controller.isSystemAudioActive && controller.activeMeeting != nil)
                ? "waveform.and.person.filled"
                : "ear.badge.waveform"
        case .paused, .failed: return "exclamationmark.triangle.fill"
        }
    }

    @MainActor
    static func handleMenuBarAppear(
        didCheckOnboarding: inout Bool,
        controller: RecorderController,
        transcript: TranscriptController,
        updater: AppUpdateController,
        launchOverrides: AppEnvironment.Overrides,
        section: Binding<MainWindow.Section>,
        openWindow: OpenWindowAction
    ) {
        guard !didCheckOnboarding else { return }
        didCheckOnboarding = true
        if controller.needsOnboarding {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: AearApp.onboardingWindowID)
        }
        if let target = launchOverrides.openSection {
            switch target {
            case "timeline", "records": section.wrappedValue = .records
            case "todos": section.wrappedValue = .todos
            case "settings": section.wrappedValue = .settings
            default: break
            }
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: AearApp.mainWindowID)
        }
        if launchOverrides.showFloatingTodo {
            transcript.showFloatingTodoPreview()
        }
        updater.startPeriodicChecks()
    }
}

@available(macOS 15.0, *)
private struct AearModernApp: App {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @StateObject private var controller: RecorderController
    @StateObject private var transcript: TranscriptController
    @StateObject private var updater = AppUpdateController()
    @State private var section = MainWindow.Section.records
    @State private var didCheckOnboarding = false
    private let launchOverrides: AppEnvironment.Overrides

    init() {
        let (controller, transcript, overrides) = AearAppBootstrap.make()
        _controller = StateObject(wrappedValue: controller)
        _transcript = StateObject(wrappedValue: transcript)
        self.launchOverrides = overrides
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopover(controller: controller, transcript: transcript, updater: updater, section: $section)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: AearAppBootstrap.menuBarSymbol(for: controller))
                if controller.status == .recording {
                    Text(controller.menuBarTimeLabel)
                        .font(.caption)
                        .monospacedDigit()
                }
            }
            .onAppear {
                AearAppBootstrap.handleMenuBarAppear(
                    didCheckOnboarding: &didCheckOnboarding,
                    controller: controller,
                    transcript: transcript,
                    updater: updater,
                    launchOverrides: launchOverrides,
                    section: $section,
                    openWindow: openWindow
                )
            }
        }
        .menuBarExtraStyle(.window)

        Window("A-ear", id: AearApp.mainWindowID) {
            MainWindow(section: $section, recorder: controller, transcript: transcript, updater: updater)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 960, height: 640)
        .defaultLaunchBehavior(.suppressed)

        Window("欢迎使用 A-ear", id: AearApp.onboardingWindowID) {
            OnboardingView(recorder: controller, transcript: transcript) {
                dismissWindow(id: AearApp.onboardingWindowID)
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: AearApp.mainWindowID)
            }
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
    }
}

private struct AearLegacyApp: App {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @StateObject private var controller: RecorderController
    @StateObject private var transcript: TranscriptController
    @StateObject private var updater = AppUpdateController()
    @State private var section = MainWindow.Section.records
    @State private var didCheckOnboarding = false
    private let launchOverrides: AppEnvironment.Overrides

    init() {
        let (controller, transcript, overrides) = AearAppBootstrap.make()
        _controller = StateObject(wrappedValue: controller)
        _transcript = StateObject(wrappedValue: transcript)
        self.launchOverrides = overrides
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopover(controller: controller, transcript: transcript, updater: updater, section: $section)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: AearAppBootstrap.menuBarSymbol(for: controller))
                if controller.status == .recording {
                    Text(controller.menuBarTimeLabel)
                        .font(.caption)
                        .monospacedDigit()
                }
            }
            .onAppear {
                AearAppBootstrap.handleMenuBarAppear(
                    didCheckOnboarding: &didCheckOnboarding,
                    controller: controller,
                    transcript: transcript,
                    updater: updater,
                    launchOverrides: launchOverrides,
                    section: $section,
                    openWindow: openWindow
                )
            }
        }
        .menuBarExtraStyle(.window)

        Window("A-ear", id: AearApp.mainWindowID) {
            MainWindow(section: $section, recorder: controller, transcript: transcript, updater: updater)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 960, height: 640)

        Window("欢迎使用 A-ear", id: AearApp.onboardingWindowID) {
            OnboardingView(recorder: controller, transcript: transcript) {
                dismissWindow(id: AearApp.onboardingWindowID)
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: AearApp.mainWindowID)
            }
        }
        .windowResizability(.contentSize)
    }
}
