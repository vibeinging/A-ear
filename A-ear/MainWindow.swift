import AearCore
import SwiftUI

/// Main macOS Liquid Glass workspace: streamlined 3-tab sidebar + global ⌘K search.
struct MainWindow: View {
    enum Section: Hashable, CaseIterable {
        case records
        case todos
        case settings

        var title: String {
            switch self {
            case .records: return "记录"
            case .todos: return "待办"
            case .settings: return "设置"
            }
        }

        var symbol: String {
            switch self {
            case .records: return "waveform.and.magnifyingglass"
            case .todos: return "checklist"
            case .settings: return "gearshape"
            }
        }
    }

    @Binding var section: Section
    let recorder: RecorderController
    let transcript: TranscriptController
    let updater: AppUpdateController

    @State private var showGlobalSearch = false

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 208, ideal: 224, max: 248)
        } detail: {
            detailContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(detailBackdrop)
        }
        .frame(minWidth: 960, minHeight: 620)
        .background(
            Button("") { showGlobalSearch = true }
                .keyboardShortcut("k", modifiers: .command)
                .hidden()
        )
        .sheet(isPresented: $showGlobalSearch) {
            SearchView(
                transcript: transcript,
                search: transcript.search,
                onJumpToTimeline: {
                    showGlobalSearch = false
                    section = .records
                },
                onClose: { showGlobalSearch = false }
            )
            .frame(width: 640, height: 520)
        }
    }

    // MARK: - Frosted Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            SidebarRecordingCapsule(recorder: recorder)
                .padding(.top, 6)

            SidebarDualTrackBanner(recorder: recorder)

            Button {
                showGlobalSearch = true
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("搜索全部记录…")
                        .font(AearFont.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("⌘K")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("跨天全文搜索原话与摘要（⌘K）")

            VStack(spacing: 3) {
                ForEach(Section.allCases, id: \.self) { item in
                    sidebarNavButton(item)
                }
            }

            Divider().opacity(0.4)

            SidebarDaysList(
                section: $section,
                recorder: recorder,
                transcript: transcript
            )
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    private func sidebarNavButton(_ item: Section) -> some View {
        let selected = section == item
        return Button {
            section = item
        } label: {
            HStack(spacing: 10) {
                Image(systemName: item.symbol)
                    .font(.system(size: 14, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? AearTheme.cerulean : .secondary)
                    .frame(width: 20)
                Text(item.title)
                    .font(selected ? AearFont.bodySemibold : AearFont.body)
                    .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.88))
                Spacer()
                if item == .todos {
                    SidebarTodoNavBadge(todoState: transcript.todoState)
                } else if item == .settings {
                    SidebarUpdateDot(updater: updater)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                selected ? AearTheme.ceruleanSoft : Color.clear,
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Detail View

    @ViewBuilder
    private var detailContent: some View {
        switch section {
        case .records:
            TranscriptTimelineView(
                recorder: recorder,
                transcript: transcript,
                updater: updater,
                openSettings: { section = .settings }
            )
        case .todos:
            TodoListView(
                transcript: transcript,
                todoState: transcript.todoState,
                onOpenRecords: { section = .records }
            )
        case .settings:
            SettingsPane(controller: recorder, transcript: transcript, updater: updater)
        }
    }

    private var detailBackdrop: some View {
        LinearGradient(
            colors: [
                Color(nsColor: .windowBackgroundColor),
                AearTheme.cerulean.opacity(0.025),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .ignoresSafeArea()
    }
}

private struct SidebarRecordingCapsule: View {
    @ObservedObject var recorder: RecorderController

    var body: some View {
        GlassCard(cornerRadius: 14, padding: 12) {
            HStack(spacing: 10) {
                RecordingDot(status: recorder.status, size: 11)

                VStack(alignment: .leading, spacing: 3) {
                    if recorder.status == .standby {
                        Text("等待通话中")
                            .font(AearFont.calloutMedium)
                            .foregroundStyle(AearTheme.cerulean)
                            .lineLimit(1)
                        Text("微信 / 腾讯 / 飞书等")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if recorder.status == .recording {
                        ObservedLiveWaveform(
                            meter: recorder.meter,
                            isActive: true,
                            barWidth: 2.5,
                            spacing: 2,
                            maxHeight: 16
                        )
                        Text(recorder.todayClockLabel)
                            .font(AearFont.timer)
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                    } else {
                        Text(recorder.headline)
                            .font(AearFont.calloutMedium)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(recorder.todayClockLabel)
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }

                Spacer(minLength: 4)

                let isMonitoringOrRecording = (recorder.status == .recording || recorder.status == .standby)
                Button {
                    recorder.toggle()
                } label: {
                    Image(systemName: isMonitoringOrRecording ? "pause.fill" : "play.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(isMonitoringOrRecording ? Color.primary : Color.white)
                        .frame(width: 32, height: 32)
                        .background(
                            isMonitoringOrRecording ? AnyShapeStyle(AearTheme.ceruleanSoft) : AnyShapeStyle(AearTheme.cerulean),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .help(capsuleButtonHelp)
            }
        }
    }

    private var capsuleButtonHelp: String {
        switch recorder.status {
        case .recording:
            return recorder.isManualAdHocRecording ? "结束临时录音并返回监听" : "暂停录音"
        case .standby:
            return "暂停自动通话监听"
        case .idle, .paused, .failed:
            return recorder.settings.recordingMode == .meetingsOnly ? "恢复自动通话监听" : "开始录音"
        }
    }
}

private struct SidebarDualTrackBanner: View {
    @ObservedObject var recorder: RecorderController

    var body: some View {
        if recorder.isSystemAudioActive {
            DualTrackCallMeterBanner(
                meter: recorder.meter,
                title: recorder.activeMeeting.map { "\($0.app.displayName)中 · 双轨" } ?? "双轨录制中",
                isMicMuted: recorder.isEffectiveCallMicMuted,
                isHardwareMuted: recorder.isHardwareInputMuted && !recorder.isCallMicMuted,
                onToggleMicMute: { recorder.toggleCallMicMute() },
                onOpenPrivacy: { recorder.openSystemAudioPrivacySettings() }
            )
        }
    }
}

private struct SidebarTodoNavBadge: View {
    @ObservedObject var todoState: TodoUIState

    var body: some View {
        let count = todoState.openCount
        if count > 0 {
            Text("\(count)")
                .font(AearFont.metaMedium)
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(AearTheme.cerulean, in: Capsule())
                .monospacedDigit()
        }
    }
}

private struct SidebarUpdateDot: View {
    @ObservedObject var updater: AppUpdateController

    var body: some View {
        if updater.availableRelease != nil {
            Circle()
                .fill(AearTheme.cerulean)
                .frame(width: 8, height: 8)
        }
    }
}

private struct SidebarDaysList: View {
    @Binding var section: MainWindow.Section
    @ObservedObject var recorder: RecorderController
    @ObservedObject var transcript: TranscriptController

    private var sidebarDays: [DaySummary] {
        let today = DayTime.dayKey(for: Date())
        if transcript.daySummaries.contains(where: { $0.day == today }) {
            return transcript.daySummaries
        }
        let todayStub = DaySummary(
            day: today,
            recordedMS: Int64(recorder.todaySeconds * 1000),
            chunkCount: recorder.chunkCount,
            sentenceCount: 0
        )
        return [todayStub] + transcript.daySummaries
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("近期日期")
                    .font(AearFont.metaMedium)
                    .foregroundStyle(.secondary)
                Spacer()
                if transcript.pending > 0 {
                    Text("转写中 \(transcript.pending)")
                        .font(AearFont.meta)
                        .foregroundStyle(AearTheme.cerulean)
                }
            }
            .padding(.horizontal, 8)

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(sidebarDays) { summary in
                        sidebarDayRow(summary)
                    }
                }
            }
        }
    }

    private func sidebarDayRow(_ summary: DaySummary) -> some View {
        let selected = section == .records && transcript.day == summary.day
        return Button {
            transcript.day = summary.day
            section = .records
        } label: {
            HStack(spacing: 6) {
                Text(TranscriptController.shortDayLabel(for: summary.day))
                    .font(selected ? AearFont.calloutMedium : AearFont.callout)
                    .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.88))
                if summary.recordedMS > 0 {
                    Text("· \(compactDuration(summary.recordedMS))")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                if summary.sentenceCount > 0 {
                    Circle()
                        .fill(selected ? AearTheme.cerulean : AearTheme.cerulean.opacity(0.45))
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                selected ? AearTheme.ceruleanSoft.opacity(0.8) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func compactDuration(_ ms: Int64) -> String {
        let totalMinutes = Int(ms / 60_000)
        if totalMinutes >= 60 {
            return "\(totalMinutes / 60)h \(totalMinutes % 60)m"
        }
        if totalMinutes > 0 {
            return "\(totalMinutes)m"
        }
        return "\(max(1, Int(ms / 1000)))s"
    }
}
