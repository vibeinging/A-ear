import AearCore
import AppKit
import SwiftUI

/// Liquid Glass popover attached to the macOS menu bar icon.
struct MenuBarPopover: View {
    @ObservedObject var controller: RecorderController
    @ObservedObject var transcript: TranscriptController
    @ObservedObject var updater: AppUpdateController
    @Binding var section: MainWindow.Section
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    @State private var copiedFeedback: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerCard
            statusPills

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    if controller.isSystemAudioActive {
                        HStack(spacing: 6) {
                            Image(systemName: "headphones")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(AearTheme.cerulean)
                            if let meeting = controller.activeMeeting {
                                Text("\(meeting.app.displayName)中 · 双轨分声道录制")
                                    .font(AearFont.metaMedium)
                                    .foregroundStyle(AearTheme.cerulean)
                            } else {
                                Text("正在双轨分声道录制电脑系统声音")
                                    .font(AearFont.metaMedium)
                                    .foregroundStyle(AearTheme.cerulean)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(AearTheme.ceruleanSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    switch updater.state {
                    case .available(let release):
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
                    case .downloading(_, let progress):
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
                    case .installing(_, let step):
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
                    default:
                        EmptyView()
                    }
                    if let issue = issueBanner {
                        issueRow(issue)
                    }
                    recentHeardCard
                }
            }
            .frame(maxHeight: .infinity)

            Divider().opacity(0.5)
            bottomBar
        }
        .padding(16)
        .frame(width: 416, height: 392, alignment: .top)
        .background(.ultraThinMaterial)
        .transaction { $0.animation = nil }
    }

    // MARK: - Header

    private var headerCard: some View {
        HStack(spacing: 11) {
            RecordingDot(status: controller.status, size: 11)
            VStack(alignment: .leading, spacing: 3) {
                Text(controller.headline)
                    .font(AearFont.cardTitle)
                Text("今天 \(controller.todayLabel) · \(controller.chunkCount) 块")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            Spacer(minLength: 6)
            LiveWaveformView(levels: controller.levelHistory, isActive: controller.status == .recording, maxHeight: 22)
            Button {
                controller.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: controller.wantsRecording ? "pause.fill" : "play.fill")
                        .font(.system(size: 13, weight: .semibold))
                    Text(controller.wantsRecording ? "暂停" : "开始")
                        .font(AearFont.calloutMedium)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(AearTheme.glassBorder, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("快捷键 \(hotkeyLabel)")
        }
    }

    // MARK: - Hardware & Storage Pills

    private var statusPills: some View {
        HStack(spacing: 8) {
            InputDeviceMenu(controller: controller) {
                HStack(spacing: 6) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(controller.isUsingFallbackInput ? .orange : AearTheme.cerulean)
                    Text(controller.displayedInputName)
                        .font(AearFont.metaMedium)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(AearTheme.glassBorder, lineWidth: 1))
            }
            .help("点击切换收音设备")

            Button {
                open(.settings)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: storageSymbol)
                        .font(.system(size: 12))
                        .foregroundStyle(storageAccent)
                    Text(storageSummary)
                        .font(AearFont.metaMedium)
                        .lineLimit(1)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(AearTheme.glassBorder, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help(controller.currentStoragePath)
        }
    }

    // MARK: - Recent Transcript Preview

    private var recentHeardCard: some View {
        GlassCard(cornerRadius: 14, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("刚刚听到")
                        .font(AearFont.bodySemibold)
                    Spacer()
                    Button {
                        transcript.openQuickNote()
                    } label: {
                        Label("速记", systemImage: "square.and.pencil")
                            .font(AearFont.metaMedium)
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(.thinMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("速记一条想法或要点（⌥⌘N）")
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
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(AearTheme.ceruleanSoft, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                if transcript.recentSegments.isEmpty && transcript.liveUtterances.isEmpty {
                    Text("录音转出文字后，最近的几句会实时出现在这里。")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                } else {
                    let liveItems = transcript.liveUtterances
                    let savedLimit = max(0, 4 - liveItems.count)
                    let savedItems = Array(transcript.recentSegments.suffix(savedLimit))
                    let shownLive = Array(liveItems.suffix(4))

                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(Array(savedItems.enumerated()), id: \.element.id) { index, segment in
                            Button {
                                transcript.jumpToAndPlay(segment)
                                open(.timeline)
                            } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(shortClock(segment.startMS))
                                        .font(AearFont.mono)
                                        .foregroundStyle(.secondary)
                                    Text(segment.text)
                                        .font(AearFont.callout)
                                        .foregroundStyle(index == 0 && (savedItems.count + shownLive.count) > 2 ? Color.secondary : Color.primary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }

                        ForEach(shownLive) { live in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(shortClock(live.startMS))
                                    .font(AearFont.mono)
                                    .foregroundStyle(live.isFinal ? Color.secondary : AearTheme.cerulean)
                                Text(live.text)
                                    .font(AearFont.callout)
                                    .foregroundStyle(live.isFinal ? Color.primary : AearTheme.cerulean)
                                    .lineLimit(2)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Bottom Bar

    private var bottomBar: some View {
        HStack(spacing: 10) {
            Button {
                open(.timeline)
            } label: {
                Label("打开 A-ear", systemImage: "macwindow")
                    .font(AearFont.calloutMedium)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(AearTheme.cerulean, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            Button {
                open(.skill)
            } label: {
                Label("导出 Skill", systemImage: "square.and.arrow.up")
                    .font(AearFont.callout)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.plain)

            Button {
                transcript.setFloatingTodoVisible(!transcript.isFloatingTodoVisible)
            } label: {
                Image(systemName: transcript.isFloatingTodoVisible ? "checklist.checked" : "checklist")
                    .font(.system(size: 15))
                    .foregroundStyle(transcript.isFloatingTodoVisible ? AearTheme.cerulean : Color.primary)
                    .padding(6)
            }
            .buttonStyle(.plain)
            .help(transcript.isFloatingTodoVisible ? "隐藏桌面悬浮待办" : "在屏幕上方显示悬浮待办")

            Button {
                open(.settings)
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 15))
                    .padding(6)
            }
            .buttonStyle(.plain)
            .help("存储与设置")

            Button {
                NSApp.terminate(nil)
            } label: {
                Image(systemName: "power")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .padding(6)
            }
            .buttonStyle(.plain)
            .help("退出 A-ear")
        }
    }

    // MARK: - Helpers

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
            } else if message.contains("系统音频") {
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

    private var storageSymbol: String {
        switch controller.storageStatus.route {
        case .primary: return "externaldrive.fill"
        case .staging: return "tray.and.arrow.down.fill"
        case .paused: return "exclamationmark.triangle.fill"
        }
    }

    private var storageAccent: Color {
        switch controller.storageStatus.route {
        case .primary: return .secondary
        case .staging, .paused: return .orange
        }
    }

    private var storageSummary: String {
        switch controller.storageStatus.route {
        case .primary:
            let name = controller.storageStatus.primaryName.isEmpty ? "默认位置" : controller.storageStatus.primaryName
            if let free = controller.storageStatus.primaryFreeBytes {
                return "\(name) · 余 \(ByteSize.string(free))"
            }
            return name
        case .staging:
            return "暂存本机"
        case .paused:
            return "空间不足"
        }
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
