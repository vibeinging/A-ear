import AearAudio
import AearCore
import SwiftUI

/// Comfortable macOS Chinese typography scale (avoiding tiny 10-12pt system defaults).
enum AearFont {
    static let pageTitle = Font.system(size: 24, weight: .bold)
    static let cardTitle = Font.system(size: 16.5, weight: .semibold)
    static let body = Font.system(size: 15)
    static let bodyMedium = Font.system(size: 15, weight: .medium)
    static let bodySemibold = Font.system(size: 15, weight: .semibold)
    static let callout = Font.system(size: 14)
    static let calloutMedium = Font.system(size: 14, weight: .medium)
    static let meta = Font.system(size: 13)
    static let metaMedium = Font.system(size: 13, weight: .medium)
    static let mono = Font.system(size: 13.5, design: .monospaced)
    static let timer = Font.system(size: 17, weight: .semibold, design: .monospaced)
}

/// Visual tokens and shared Liquid Glass components anchored in Logo C
/// (pearlescent glass surfaces + cerulean-blue interaction + warm coral-amber recording accent).
enum AearTheme {
    /// Primary interactive cerulean blue.
    static let cerulean = Color(red: 0.19, green: 0.51, blue: 0.96)
    /// Soft cerulean tint for selected rows and active playing highlight.
    static let ceruleanSoft = Color(red: 0.22, green: 0.56, blue: 0.98).opacity(0.14)
    /// Warm coral-amber accent for active microphone / recording pulse.
    static let coralAmber = Color(red: 0.97, green: 0.45, blue: 0.26)
    static let coralAmberSoft = Color(red: 0.97, green: 0.45, blue: 0.26).opacity(0.16)
    /// Subtle specular border for glass cards.
    static let glassBorder = Color.primary.opacity(0.09)
    static let glassHighlight = Color.white.opacity(0.55)

    /// Deterministic calm pastel tint for a speaker pill ("我" always gets cerulean),
    /// adapted for crisp contrast in both Light and Dark mode.
    static func speakerColors(id: String?, label: String, colorScheme: ColorScheme = .light) -> (background: Color, foreground: Color) {
        let dark = colorScheme == .dark
        if id == "spk_self" || label == "我" {
            return dark
                ? (Color(red: 0.22, green: 0.56, blue: 0.98).opacity(0.28), Color(red: 0.62, green: 0.84, blue: 1.0))
                : (Color(red: 0.22, green: 0.56, blue: 0.98).opacity(0.18), Color(red: 0.10, green: 0.36, blue: 0.72))
        }
        let lightPalette: [(Color, Color)] = [
            (Color(red: 0.97, green: 0.54, blue: 0.24).opacity(0.20), Color(red: 0.68, green: 0.31, blue: 0.06)),
            (Color(red: 0.16, green: 0.68, blue: 0.56).opacity(0.18), Color(red: 0.08, green: 0.44, blue: 0.36)),
            (Color(red: 0.55, green: 0.38, blue: 0.92).opacity(0.18), Color(red: 0.36, green: 0.21, blue: 0.68)),
            (Color(red: 0.88, green: 0.36, blue: 0.56).opacity(0.18), Color(red: 0.60, green: 0.18, blue: 0.36)),
        ]
        let darkPalette: [(Color, Color)] = [
            (Color(red: 0.97, green: 0.54, blue: 0.24).opacity(0.26), Color(red: 1.0, green: 0.78, blue: 0.56)),
            (Color(red: 0.16, green: 0.72, blue: 0.60).opacity(0.26), Color(red: 0.56, green: 0.94, blue: 0.84)),
            (Color(red: 0.62, green: 0.46, blue: 0.96).opacity(0.28), Color(red: 0.82, green: 0.74, blue: 1.0)),
            (Color(red: 0.92, green: 0.42, blue: 0.62).opacity(0.26), Color(red: 1.0, green: 0.72, blue: 0.84)),
        ]
        let palette = dark ? darkPalette : lightPalette
        let key = id ?? label
        let hash = key.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return palette[abs(hash) % palette.count]
    }
}

/// Clean elevated card container (crisp white in Light Mode, subtle frosted surface in Dark Mode).
struct GlassCard<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    var cornerRadius: CGFloat = 14
    var padding: CGFloat = 18
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .background(
                scheme == .dark
                    ? Color.white.opacity(0.055)
                    : Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        Color.primary.opacity(scheme == .dark ? 0.10 : 0.07),
                        lineWidth: 1
                    )
            )
            .shadow(
                color: Color.black.opacity(scheme == .dark ? 0.22 : 0.035),
                radius: 10,
                x: 0,
                y: 2
            )
    }
}

/// Small pastel pill identifying a speaker on a transcript row.
/// Automatic voice matches render softer with a subtle sparkle so the user can tell them apart
/// from labels confirmed by hand.
struct SpeakerPill: View {
    @Environment(\.colorScheme) private var colorScheme
    let speakerID: String?
    let label: String
    var isAuto: Bool = false
    var score: Double? = nil

    var body: some View {
        let style = AearTheme.speakerColors(id: speakerID, label: label, colorScheme: colorScheme)
        HStack(spacing: 3) {
            if isAuto {
                Image(systemName: "sparkles")
                    .font(.system(size: 9, weight: .semibold))
            }
            Text(label)
                .font(AearFont.metaMedium)
        }
        .foregroundStyle(isAuto ? style.foreground.opacity(0.85) : style.foreground)
        .padding(.horizontal, 9)
        .padding(.vertical, 3)
        .background(isAuto ? style.background.opacity(0.55) : style.background, in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                isAuto ? style.foreground.opacity(0.32) : Color.clear,
                style: StrokeStyle(lineWidth: 0.8, dash: [3, 2])
            )
        )
        .help(helpText)
    }

    private var helpText: String {
        guard isAuto else { return "点击更改说话人" }
        if let score {
            return "声纹自动匹配（相似度 \(Int((score * 100).rounded()))%），点击确认或修改"
        }
        return "根据相邻句子自动匹配，点击确认或修改"
    }
}

/// Glowing status dot (pulses softly while recording).
struct RecordingDot: View {
    let status: RecorderController.Status
    var size: CGFloat = 11

    var body: some View {
        ZStack {
            if status == .recording {
                Circle()
                    .fill(AearTheme.coralAmber.opacity(0.28))
                    .frame(width: size * 2.1, height: size * 2.1)
            }
            Circle()
                .fill(dotColor)
                .frame(width: size, height: size)
        }
        .frame(width: size * 2.1, height: size * 2.1)
    }

    private var dotColor: Color {
        switch status {
        case .recording: return AearTheme.coralAmber
        case .idle: return .secondary.opacity(0.45)
        case .paused, .failed: return .orange
        }
    }
}

/// Live audio waveform bars driven by `RecorderController.levelHistory`.
struct LiveWaveformView: View {
    let levels: [Float]
    let isActive: Bool
    var barWidth: CGFloat = 3
    var spacing: CGFloat = 2.5
    var maxHeight: CGFloat = 22

    var body: some View {
        HStack(alignment: .center, spacing: spacing) {
            ForEach(Array(levels.enumerated()), id: \.offset) { index, level in
                let centerWeight = 1.0 - abs(Double(index) - Double(levels.count - 1) / 2.0) / Double(max(1, levels.count))
                let raw = isActive ? max(0.22, Double(level) * (0.72 + 0.55 * centerWeight)) : 0.16
                Capsule()
                    .fill(isActive ? AearTheme.coralAmber.opacity(0.55 + 0.45 * raw) : Color.secondary.opacity(0.28))
                    .frame(width: barWidth, height: max(4, maxHeight * raw))
            }
        }
        .frame(height: maxHeight)
        .animation(.easeOut(duration: 0.12), value: levels)
    }
}

/// Horizontal real-time microphone volume meter shown in Settings so the user can confirm
/// the selected microphone is actually picking up their voice.
struct InputLevelMeter: View {
    let level: Float
    let isRecording: Bool
    private let segments = 20

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<segments, id: \.self) { index in
                let threshold = Float(index + 1) / Float(segments)
                let lit = isRecording && level >= threshold * 0.85
                Capsule()
                    .fill(lit ? barColor(for: index) : Color.primary.opacity(0.08))
                    .frame(height: 8)
            }
        }
        .animation(.easeOut(duration: 0.1), value: level)
    }

    private func barColor(for index: Int) -> Color {
        if index >= segments - 4 { return AearTheme.coralAmber }
        if index >= segments - 9 { return Color.orange.opacity(0.85) }
        return AearTheme.cerulean
    }
}

/// Shared native dropdown menu for picking the recording microphone directly inside A-ear.
struct InputDeviceMenu<Label: View>: View {
    @ObservedObject var controller: RecorderController
    @ViewBuilder var label: () -> Label

    var body: some View {
        Menu {
            let sysDefault = controller.inputDevices.first(where: { $0.isDefault })?.name ?? AudioDevices.defaultInputName
            Button {
                controller.selectInputDevice(uid: nil, name: nil)
            } label: {
                if controller.settings.inputDeviceUID == nil {
                    SwiftUI.Label("跟随系统默认（\(sysDefault)）", systemImage: "checkmark")
                } else {
                    Text("跟随系统默认（\(sysDefault)）")
                }
            }

            let physical = controller.inputDevices.filter { !$0.isVirtual }
            let virtual = controller.inputDevices.filter { $0.isVirtual }

            if !physical.isEmpty {
                Divider()
                ForEach(physical) { device in
                    deviceButton(device)
                }
            }

            if !virtual.isEmpty {
                Divider()
                Section("虚拟音频设备") {
                    ForEach(virtual) { device in
                        deviceButton(device)
                    }
                }
            }

            Divider()
            Button("刷新设备列表") {
                controller.refreshInputDevices()
            }
            Button("打开系统声音设置…") {
                controller.openSystemSoundSettings()
            }
        } label: {
            label()
        }
        .menuStyle(.borderlessButton)
    }

    private func deviceButton(_ device: InputDevice) -> some View {
        let selected = controller.settings.inputDeviceUID == device.uid
        let title = "\(device.name)（\(device.transport)）"
        return Button {
            controller.selectInputDevice(uid: device.uid, name: device.name)
        } label: {
            if selected {
                SwiftUI.Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }
}
