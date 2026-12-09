import AearCore
import AppKit
import SwiftUI

/// Streamlined macOS menu bar popover focused on call status, quick controls, and live/recent context.
struct MenuBarPopover: View {
    @ObservedObject var controller: RecorderController
    @ObservedObject var transcript: TranscriptController
    @ObservedObject var updater: AppUpdateController
    @Binding var section: MainWindow.Section
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    @State private var copiedFeedback: String?
    @Namespace private var modePillNamespace

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerCard
            modeSwitchPills
            deviceAndQuickNoteRow

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    if controller.isSystemAudioActive {
                        DualTrackCallMeterBanner(
                            meter: controller.meter,
                            title: controller.activeMeeting.map { "\($0.app.displayName)中 · 双轨分声道录制" } ?? "双轨录制中（左轨我 / 右轨对方）",
                            onOpenPrivacy: { controller.openSystemAudioPrivacySettings() }
                        )
                    }

                    if let updateView = updateStatusBanner {
                        updateView
                    }

                    if let issue = issueBanner {
                        issueRow(issue)
                    }

                    dynamicContextCard
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            Divider().opacity(0.4)
            bottomBar
        }
        .padding(16)
        .frame(width: 376, height: 356, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Header

    private var headerCard: some View {
        HStack(spacing: 10) {
            RecordingDot(status: controller.status, size: 11)

            VStack(alignment: .leading, spacing: 2) {
                Text(headerTitle)
                    .font(AearFont.cardTitle)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(headerSubtitle)
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if controller.status == .recording {
                ObservedLiveWaveform(
                    meter: controller.meter,
                    isActive: true,
                    barWidth: 2.5,
                    spacing: 2,
                    maxHeight: 18
                )
            }

            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    controller.toggle()
                }
            } label: {
                let spec = primaryActionSpec
                HStack(spacing: 5) {
                    Image(systemName: spec.symbol)
                        .font(.system(size: 11, weight: .semibold))
                    Text(spec.title)
                        .font(AearFont.calloutMedium)
                        .lineLimit(1)
                }
                .foregroundStyle(spec.isProminent ? Color.white : Color.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    spec.isProminent ? AnyShapeStyle(AearTheme.cerulean) : AnyShapeStyle(Color.primary.opacity(0.08)),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .layoutPriority(1)
            .help(primaryActionSpec.help)
        }
    }

    private var primaryActionSpec: (title: String, symbol: String, isProminent: Bool, help: String) {
        if controller.settings.recordingMode == .meetingsOnly {
            switch controller.status {
            case .standby:
                return ("暂停监听", "pause.fill", false, "暂停自动通话监听（快捷键 \(hotkeyLabel)）")
            case .idle, .paused, .failed:
                return ("恢复监听", "play.fill", true, "恢复来电自动双轨录制（快捷键 \(hotkeyLabel)）")
            case .recording:
                if controller.isManualAdHocRecording {
                    return ("结束录音", "stop.fill", false, "结束本次临时录音并回到通话监听（快捷键 \(hotkeyLabel)）")
                }
                return ("停止", "stop.fill", false, "停止本次录制（快捷键 \(hotkeyLabel)）")
            }
        }
        let isRec = controller.status == .recording
        return (
            isRec ? "暂停" : "开始",
            isRec ? "pause.fill" : "play.fill",
            !isRec,
            "快捷键 \(hotkeyLabel)"
        )
    }

    private var headerTitle: String {
        if controller.status == .recording, let meeting = controller.activeMeeting {
            return "\(meeting.app.displayName) · 录制中"
        }
        return controller.headline
    }

    private var headerSubtitle: String {
        if controller.status == .standby {
            return "来电自动双轨开录，挂断自动整理纪要"
        }
        if controller.settings.recordingMode == .meetingsOnly && controller.status == .idle {
            return "已暂停自动监听 · 点击右侧可恢复"
        }
        return "今天 \(controller.todayLabel) · \(controller.chunkCount) 块"
    }

    // MARK: - Mode Switch & Compact Controls

    private var modeSwitchPills: some View {
        HStack(spacing: 4) {
            ForEach(RecordingMode.allCases, id: \.self) { mode in
                let selected = controller.settings.recordingMode == mode
                Button {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                        controller.setRecordingMode(mode)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: mode == .continuous ? "waveform" : "phone.badge.waveform")
                            .font(.system(size: 11, weight: .semibold))
                        Text(mode.shortName)
                            .font(AearFont.metaMedium)
                            .lineLimit(1)
                    }
                    .foregroundStyle(selected ? Color.white : Color.primary.opacity(0.76))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background {
                        if selected {
                            Capsule()
                                .fill(AearTheme.cerulean)
                                .matchedGeometryEffect(id: "activeModePill", in: modePillNamespace)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Color.primary.opacity(0.06), in: Capsule())
    }

    private var deviceAndQuickNoteRow: some View {
        HStack(spacing: 8) {
            InputDeviceMenu(controller: controller) {
                HStack(spacing: 5) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(controller.isUsingFallbackInput ? .orange : AearTheme.cerulean)
                    Text(controller.displayedInputName)
                        .font(AearFont.metaMedium)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.055), in: Capsule())
            }
            .help("点击切换收音设备")

            Spacer(minLength: 4)

            Button {
                transcript.openQuickNote()
            } label: {
                Label("速记 ⌥⌘N", systemImage: "square.and.pencil")
                    .font(AearFont.metaMedium)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.055), in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("随时按 ⌥⌘N 记下想法或要点")
        }
    }

    // MARK: - Dynamic Context Card

    @ViewBuilder
    private var dynamicContextCard: some View {
        if controller.status == .recording {
            liveRecordingCard
        } else {
            VStack(alignment: .leading, spacing: 9) {
                if controller.settings.recordingMode == .meetingsOnly && controller.status == .standby {
                    adHocRecordStrip
                } else if controller.settings.recordingMode == .meetingsOnly && controller.status == .idle {
                    pausedListeningCard
                }

                if let summary = transcript.latestSummary {
                    recentSummaryCard(summary)
                } else {
                    standbyGuideCard
                }
            }
        }
    }

    private var adHocRecordStrip: some View {
        HStack(spacing: 8) {
            Text("非通话时也可随时发起录音")
                .font(AearFont.meta)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            Button {
                controller.startManualRecording()
            } label: {
                Label("临时录一段", systemImage: "record.circle")
                    .font(AearFont.metaMedium)
                    .foregroundStyle(AearTheme.cerulean)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(AearTheme.ceruleanSoft, in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("立刻开始临时录音，结束后自动恢复通话监听")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var pausedListeningCard: some View {
        HStack(spacing: 8) {
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            Text("通话监听已暂停，来电不会自动录制")
                .font(AearFont.meta)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var liveRecordingCard: some View {
        GlassCard(cornerRadius: 12, padding: 13) {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(AearTheme.coralAmber)
                            .frame(width: 7, height: 7)
                        Text("实时字幕")
                            .font(AearFont.calloutMedium)
                    }
                    Spacer()
                    Button {
                        let count = transcript.copyRecent(minutes: 5)
                        copiedFeedback = count > 0 ? "已复制 \(count) 句" : "暂无文字"
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                            copiedFeedback = nil
                        }
                    } label: {
                        Text(copiedFeedback ?? "复制近 5 分钟")
                            .font(AearFont.metaMedium)
                            .foregroundStyle(AearTheme.cerulean)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(AearTheme.ceruleanSoft, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                MenuBarLiveCaptionBody(live: transcript.live)
            }
        }
        .onAppear { transcript.beginLiveCaptionDemand() }
        .onDisappear { transcript.endLiveCaptionDemand() }
    }

    private func recentSummaryCard(_ summary: ConversationSummaryRecord) -> some View {
        Button {
            transcript.jumpToConversation(day: summary.day, conversationStartMS: summary.conversationStartMS)
            open(.records)
        } label: {
            GlassCard(cornerRadius: 12, padding: 13) {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(AearTheme.cerulean)
                        Text("最近纪要")
                            .font(AearFont.metaMedium)
                            .foregroundStyle(AearTheme.cerulean)
                        Text("· \(TranscriptController.shortDayLabel(for: summary.day)) \(shortClock(summary.conversationStartMS))")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                        Spacer()
                        let openCount = summary.actionItems.filter { !$0.isDone }.count
                        if openCount > 0 {
                            Text("\(openCount) 待办")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(AearTheme.cerulean)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(AearTheme.ceruleanSoft, in: Capsule())
                        }
                    }

                    Text(summary.title)
                        .font(AearFont.bodySemibold)
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if !summary.summary.isEmpty {
                        Text(summary.summary)
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
    }

    private var standbyGuideCard: some View {
        GlassCard(cornerRadius: 12, padding: 13) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "waveform.and.person.filled")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AearTheme.cerulean)
                    Text(controller.settings.recordingMode == .meetingsOnly ? "静默监听通话中" : "已就绪")
                        .font(AearFont.calloutMedium)
                }
                Text("支持微信语音、腾讯会议、飞书、钉钉、Zoom 与浏览器通话；戴耳机也可双轨录清双方声音，挂断后自动总结待办。")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Bottom Bar

    private var bottomBar: some View {
        HStack(spacing: 8) {
            Button {
                open(.records)
            } label: {
                Label("打开 A-ear", systemImage: "macwindow")
                    .font(AearFont.calloutMedium)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(AearTheme.cerulean, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            MenuBarTodoToggleButton(todoState: transcript.todoState) {
                transcript.setFloatingTodoVisible(!transcript.isFloatingTodoVisible)
            }

            Button {
                open(.settings)
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 14))
                    .foregroundStyle(.primary)
                    .padding(6)
            }
            .buttonStyle(.plain)
            .help("设置")

            Button {
                NSApp.terminate(nil)
            } label: {
                Image(systemName: "power")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .padding(6)
            }
            .buttonStyle(.plain)
            .help("退出 A-ear")
        }
    }

    // MARK: - Banners & Helpers

    private var updateStatusBanner: AnyView? {
        switch updater.state {
        case .available(let release):
            return AnyView(
                Button {
                    updater.pendingOpenUpdateTab = true
                    open(.settings)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text("发现新版本 v\(release.version.description) · 去更新")
                            .font(AearFont.metaMedium)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(AearTheme.cerulean)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(AearTheme.ceruleanSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
            )
        case .downloading(_, let progress):
            return AnyView(
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("正在下载更新 \(Int((progress * 100).rounded()))%")
                        .font(AearFont.metaMedium)
                        .monospacedDigit()
                    Spacer()
                }
                .foregroundStyle(AearTheme.cerulean)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(AearTheme.ceruleanSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            )
        case .installing(_, let step):
            return AnyView(
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("正在安装更新：\(step)")
                        .font(AearFont.metaMedium)
                        .lineLimit(1)
                    Spacer()
                }
                .foregroundStyle(AearTheme.cerulean)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(AearTheme.ceruleanSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            )
        default:
            return nil
        }
    }

    private func issueRow(_ message: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.orange)
            Text(message)
                .font(AearFont.meta)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 4)
            if message.contains("麦克风权限") {
                Button("去授权") {
                    controller.openMicrophonePrivacySettings()
                }
                .font(AearFont.metaMedium)
                .buttonStyle(.borderedProminent)
                .tint(AearTheme.cerulean)
                .controlSize(.small)
            } else if message.contains("语音识别") {
                Button("去授权") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .font(AearFont.metaMedium)
                .buttonStyle(.borderedProminent)
                .tint(AearTheme.cerulean)
                .controlSize(.small)
            } else if message.contains("系统音频") || message.contains("系统声音") {
                Button("去授权") {
                    controller.openSystemAudioPrivacySettings()
                }
                .font(AearFont.metaMedium)
                .buttonStyle(.borderedProminent)
                .tint(AearTheme.cerulean)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private var issueBanner: String? {
        if let detail = controller.statusDetail { return detail }
        if controller.isUsingFallbackInput {
            return "已选设备「\(controller.settings.inputDeviceName ?? "麦克风")」未连接，暂用系统默认收音"
        }
        if case .staging = controller.storageStatus.route {
            return "存储位置暂不可用，当前暂存到本机"
        }
        if case .paused(let reason) = controller.storageStatus.route {
            return reason
        }
        if let sysErr = controller.systemAudioError {
            return sysErr
        }
        switch transcript.readiness {
        case .missingModel, .installing: return "中文语音模型尚未就绪，打开 A-ear 下载"
        case .notAllowed: return "尚未允许语音识别，录音暂时无法转文字"
        case .unavailable(let reason): return reason
        case .ready, .checking: break
        }
        return controller.problem
    }

    private var hotkeyLabel: String {
        controller.settings.hotkey?.label ?? HotkeyBinding.toggleRecording.label
    }

    private func shortClock(_ ms: Int64) -> String {
        String(DayTime.clockString(forMS: ms).prefix(5))
    }

    private func open(_ target: MainWindow.Section) {
        section = target
        dismiss()
        openWindow(id: AearApp.mainWindowID)
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct MenuBarTodoToggleButton: View {
    @ObservedObject var todoState: TodoUIState
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: todoState.isFloatingVisible ? "checklist.checked" : "checklist")
                .font(.system(size: 14))
                .foregroundStyle(todoState.isFloatingVisible ? AearTheme.cerulean : Color.primary)
                .padding(6)
        }
        .buttonStyle(.plain)
        .help(todoState.isFloatingVisible ? "隐藏桌面悬浮待办" : "在屏幕上方显示悬浮待办")
    }
}

private struct MenuBarLiveCaptionBody: View {
    @ObservedObject var live: LiveTranscriptState

    var body: some View {
        let shown = Array(live.utterances.suffix(4))
        if shown.isEmpty {
            Text("正在收音，开口后将在此实时显示字幕…")
                .font(AearFont.meta)
                .foregroundStyle(.secondary)
                .padding(.vertical, 4)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(shown) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(String(DayTime.clockString(forMS: item.startMS).prefix(5)))
                            .font(AearFont.mono)
                            .foregroundStyle(item.isFinal ? Color.secondary : AearTheme.cerulean)
                        Text(item.text)
                            .font(AearFont.callout)
                            .foregroundStyle(item.isFinal ? Color.primary : AearTheme.cerulean)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }
}
