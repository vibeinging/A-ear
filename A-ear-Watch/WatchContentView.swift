import SwiftUI
import WatchKit

/// Ultra-low-power Apple Watch screen with two configurable recording display styles:
/// - **Privacy clock mode (`sync.discreetMode == true`)**: switches to a pure-black minimalist
///   clock face while recording (double-tap bookmark, long-press 0.8 s to stop).
/// - **Standard mode (`sync.discreetMode == false`)**: clear Coral-Amber recording ring, live
///   timer, stop button, and bookmark pill.
struct WatchContentView: View {
    @ObservedObject var recorder: WatchRecorder
    @ObservedObject var sync: WatchSyncManager
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    private let cerulean = Color(red: 0.19, green: 0.51, blue: 0.96)
    private let coral = Color(red: 0.97, green: 0.45, blue: 0.26)
    private let gold = Color(red: 0.98, green: 0.76, blue: 0.28)
    private let mint = Color(red: 0.16, green: 0.68, blue: 0.56)

    private var isRecording: Bool { recorder.state == .recording }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if isRecording && sync.discreetMode {
                discreetClockFace
            } else {
                standardView
            }
        }
    }

    // MARK: - Privacy Mode (Minimalist Black Clock)

    private var discreetClockFace: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(spacing: 6) {
                Spacer()

                Text(context.date, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
                    .font(.system(size: 46, weight: .light, design: .rounded).monospacedDigit())
                    .foregroundStyle(Color(white: isLuminanceReduced ? 0.34 : 0.72))

                if !isLuminanceReduced {
                    Text(context.date, format: .dateTime.month().day().weekday(.abbreviated))
                        .font(.system(size: 13, weight: .regular, design: .rounded))
                        .foregroundStyle(Color(white: 0.42))
                }

                Spacer()

                // Tiny 4pt low-contrast dot only you will notice, confirming active capture.
                Circle()
                    .fill(Color(white: isLuminanceReduced ? 0.14 : 0.24))
                    .frame(width: 4, height: 4)
                    .padding(.bottom, 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                recorder.addBookmark()
            }
            .onLongPressGesture(minimumDuration: 0.8) {
                recorder.stop()
            }
            .accessibilityLabel("隐私时钟模式，长按停止，双击打标记")
        }
    }

    // MARK: - Standard Mode & Idle View

    private var standardView: some View {
        ZStack {
            if !isLuminanceReduced {
                RadialGradient(
                    colors: [
                        (isRecording ? coral : cerulean).opacity(0.24),
                        Color.black.opacity(0),
                    ],
                    center: .center,
                    startRadius: 8,
                    endRadius: 88
                )
                .ignoresSafeArea()
            }

            VStack(spacing: 0) {
                topBar
                    .padding(.top, 2)

                Spacer(minLength: 4)

                centerButton

                Spacer(minLength: 4)

                if !isLuminanceReduced {
                    bottomDock
                } else {
                    Color.clear.frame(height: 28)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
        }
    }

    private var topBar: some View {
        HStack(spacing: 5) {
            if isRecording, let started = recorder.sessionStartedAt {
                Circle()
                    .fill(coral.opacity(isLuminanceReduced ? 0.5 : 1.0))
                    .frame(width: 6, height: 6)
                if isLuminanceReduced {
                    Text("录音中")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color(white: 0.55))
                } else {
                    Text(started, style: .timer)
                        .font(.system(size: 15, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.white)
                }
            } else {
                Text(statusTitle)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(isError ? .orange : Color(white: 0.75))
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if !isLuminanceReduced {
                HStack(spacing: 3) {
                    Image(systemName: batterySymbol)
                        .font(.system(size: 10))
                    Text("\(Int((recorder.batteryLevel * 100).rounded()))%")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                }
                .foregroundStyle(recorder.batteryLevel <= 0.2 ? .orange : Color(white: 0.6))
            }
        }
    }

    private var centerButton: some View {
        let accent = isRecording ? coral : cerulean
        return Button {
            recorder.toggle()
        } label: {
            ZStack {
                Circle()
                    .fill(accent.opacity(isLuminanceReduced ? 0.08 : 0.14))
                    .frame(width: 84, height: 84)

                Circle()
                    .strokeBorder(accent.opacity(isLuminanceReduced ? 0.35 : 0.65), lineWidth: 2)
                    .frame(width: 84, height: 84)

                Circle()
                    .fill(
                        LinearGradient(
                            colors: [
                                accent.opacity(isLuminanceReduced ? 0.45 : 1.0),
                                accent.opacity(isLuminanceReduced ? 0.30 : 0.80),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 62, height: 62)

                if isRecording {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(isLuminanceReduced ? 0.55 : 0.96))
                        .frame(width: 22, height: 22)
                } else {
                    Image(systemName: "waveform")
                        .font(.system(size: 25, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isRecording ? "停止录音" : "开始录音")
    }

    private var bottomDock: some View {
        HStack(spacing: 6) {
            if isRecording {
                Button {
                    recorder.addBookmark()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "bookmark.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text(recorder.bookmarkCount > 0 ? "已标记 \(recorder.bookmarkCount)" : "打标记")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(gold)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(gold.opacity(0.16), in: Capsule())
                    .overlay(Capsule().strokeBorder(gold.opacity(0.28), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
            } else {
                // Tap pill on Watch to toggle Privacy Clock vs Standard mode directly.
                Button {
                    sync.discreetMode.toggle()
                    WKInterfaceDevice.current().play(.click)
                } label: {
                    HStack(spacing: 4) {
                        if sync.pendingTransferCount > 0 {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(cerulean)
                            Text("待传 \(sync.pendingTransferCount)")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Color(white: 0.7))
                            Text("·")
                                .foregroundStyle(Color(white: 0.4))
                        } else if sync.isMacRecording {
                            Circle()
                                .fill(mint)
                                .frame(width: 5, height: 5)
                            Text("Mac在录")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Color(white: 0.7))
                            Text("·")
                                .foregroundStyle(Color(white: 0.4))
                        }
                        Image(systemName: sync.discreetMode ? "eye.slash.fill" : "waveform.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(sync.discreetMode ? Color(white: 0.75) : cerulean)
                        Text(sync.discreetMode ? "隐私模式" : "通用模式")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color(white: 0.72))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.09), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(height: 28)
    }

    private var isError: Bool {
        if case .error = recorder.state { return true }
        return false
    }

    private var statusTitle: String {
        switch recorder.state {
        case .idle: return "A-ear"
        case .recording: return "录音中"
        case .interrupted: return "已暂停"
        case .error(let msg): return msg
        }
    }

    private var batterySymbol: String {
        switch recorder.batteryLevel {
        case 0.85...: return "battery.100"
        case 0.60...: return "battery.75"
        case 0.35...: return "battery.50"
        case 0.15...: return "battery.25"
        default: return "battery.0"
        }
    }
}
