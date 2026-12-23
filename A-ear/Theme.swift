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

/// Clean elevated card container (crisp white in Light Mode, subtle surface in Dark Mode).
/// Scrolling cards avoid heavy per-card drop shadows by default to keep WindowServer compositing fast.
struct GlassCard<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    var cornerRadius: CGFloat = 14
    var padding: CGFloat = 18
    var elevated: Bool = false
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
                color: elevated ? Color.black.opacity(scheme == .dark ? 0.22 : 0.05) : .clear,
                radius: elevated ? 10 : 0,
                x: 0,
                y: elevated ? 2 : 0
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
            } else if status == .standby {
                Circle()
                    .fill(AearTheme.cerulean.opacity(0.20))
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
        case .standby: return AearTheme.cerulean
        case .idle: return .secondary.opacity(0.45)
        case .paused, .failed: return .orange
        }
    }
}

/// Live audio waveform bars rendered inside a single `Canvas`.
struct LiveWaveformView: View {
    let levels: [Float]
    let isActive: Bool
    var barWidth: CGFloat = 3
    var spacing: CGFloat = 2.5
    var maxHeight: CGFloat = 22

    private var totalWidth: CGFloat {
        let count = levels.count
        guard count > 0 else { return 0 }
        return CGFloat(count) * barWidth + CGFloat(count - 1) * spacing
    }

    var body: some View {
        Canvas { context, size in
            let count = levels.count
            guard count > 0 else { return }
            let mid = Double(count - 1) / 2.0
            let denom = Double(max(1, count))
            for index in 0..<count {
                let level = levels[index]
                let centerWeight = 1.0 - abs(Double(index) - mid) / denom
                let raw = isActive ? max(0.22, Double(level) * (0.72 + 0.55 * centerWeight)) : 0.16
                let barHeight = max(4, maxHeight * raw)
                let x = CGFloat(index) * (barWidth + spacing)
                let y = (size.height - barHeight) / 2
                let rect = CGRect(x: x, y: y, width: barWidth, height: barHeight)
                let color = isActive ? AearTheme.coralAmber.opacity(0.55 + 0.45 * raw) : Color.secondary.opacity(0.28)
                context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(color))
            }
        }
        .frame(width: totalWidth, height: maxHeight)
    }
}

/// Observes `AudioMeterState` directly at the leaf so parent views never re-render on level ticks.
struct ObservedLiveWaveform: View {
    @ObservedObject var meter: AudioMeterState
    let isActive: Bool
    var barWidth: CGFloat = 3
    var spacing: CGFloat = 2.5
    var maxHeight: CGFloat = 22

    var body: some View {
        LiveWaveformView(
            levels: meter.levelHistory,
            isActive: isActive,
            barWidth: barWidth,
            spacing: spacing,
            maxHeight: maxHeight
        )
        .onAppear { meter.beginObserving() }
        .onDisappear { meter.endObserving() }
    }
}

/// Live dual-track call banner showing real-time mic ("我") and system audio ("对方") levels
/// rendered via single-pass `Canvas` without triggering parent view redraws.
struct DualTrackCallMeterBanner: View {
    @ObservedObject var meter: AudioMeterState
    let title: String
    var isMicMuted: Bool = false
    var isHardwareMuted: Bool = false
    var onToggleMicMute: (() -> Void)? = nil
    let onOpenPrivacy: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "headphones")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(AearTheme.cerulean)
                Text(title)
                    .font(AearFont.metaMedium)
                    .foregroundStyle(AearTheme.cerulean)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if let onToggleMicMute {
                    Button(action: onToggleMicMute) {
                        HStack(spacing: 3) {
                            Image(systemName: isMicMuted ? "mic.slash.fill" : "mic.slash")
                                .font(.system(size: 10, weight: .semibold))
                            Text(isMicMuted ? (isHardwareMuted ? "硬件闭麦" : "仅电脑声") : "闭麦听会")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(isMicMuted ? Color.white : AearTheme.cerulean)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            isMicMuted ? AearTheme.coralAmber : AearTheme.cerulean.opacity(0.13),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help(
                        isMicMuted
                            ? (isHardwareMuted
                                ? "检测到麦克风硬件已静音，已自动屏蔽环境底噪（点击可锁定手动闭麦）"
                                : "当前仅录制电脑系统声音，点击恢复麦克风双轨收音")
                            : "闭麦听会：通话中临时屏蔽麦克风环境音，仅录制电脑系统声音"
                    )
                }
            }

            HStack(spacing: 10) {
                trackMeter(label: isMicMuted ? "闭麦" : "我", level: isMicMuted ? 0 : meter.currentLevel, tint: AearTheme.coralAmber)
                trackMeter(label: "对方", level: meter.systemLevel, tint: AearTheme.cerulean)
            }

            if !meter.hasSystemAudioSignal {
                HStack(spacing: 6) {
                    Text("等待对方声音信号…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("检查权限", action: onOpenPrivacy)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AearTheme.cerulean)
                        .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(AearTheme.ceruleanSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onAppear { meter.beginObserving() }
        .onDisappear { meter.endObserving() }
    }

    private func trackMeter(label: String, level: Float, tint: Color) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Canvas { context, size in
                let bars = 10
                let spacing: CGFloat = 2
                let barW = max(1.5, (size.width - CGFloat(bars - 1) * spacing) / CGFloat(bars))
                for i in 0..<bars {
                    let threshold = Float(i + 1) / Float(bars)
                    let lit = level >= threshold * 0.8
                    let rect = CGRect(x: CGFloat(i) * (barW + spacing), y: 0, width: barW, height: size.height)
                    context.fill(
                        Path(roundedRect: rect, cornerRadius: size.height / 2),
                        with: .color(lit ? tint : Color.primary.opacity(0.10))
                    )
                }
            }
            .frame(height: 6)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Horizontal real-time microphone volume meter shown in Settings so the user can confirm
/// the selected microphone is actually picking up their voice.
struct InputLevelMeter: View {
    let level: Float
    let isRecording: Bool
    private let segments = 20

    var body: some View {
        Canvas { context, size in
            let spacing: CGFloat = 3
            let totalSpacing = CGFloat(segments - 1) * spacing
            let barWidth = max(2, (size.width - totalSpacing) / CGFloat(segments))
            for index in 0..<segments {
                let threshold = Float(index + 1) / Float(segments)
                let lit = isRecording && level >= threshold * 0.85
                let x = CGFloat(index) * (barWidth + spacing)
                let rect = CGRect(x: x, y: 0, width: barWidth, height: size.height)
                let color = lit ? barColor(for: index) : Color.primary.opacity(0.08)
                context.fill(Path(roundedRect: rect, cornerRadius: size.height / 2), with: .color(color))
            }
        }
        .frame(height: 8)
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
