import AearCore
import SwiftUI

/// Main macOS 26 Liquid Glass window: frosted sidebar + 4 core workspaces.
struct MainWindow: View {
    enum Section: Hashable, CaseIterable {
        case timeline
        case todos
        case search
        case skill
        case settings

        var title: String {
            switch self {
            case .timeline: return "时间轴"
            case .todos: return "待办清单"
            case .search: return "全部搜索"
            case .skill: return "Agent Skill"
            case .settings: return "存储与设置"
            }
        }

        var symbol: String {
            switch self {
            case .timeline: return "clock"
            case .todos: return "checklist"
            case .search: return "magnifyingglass"
            case .skill: return "wand.and.stars"
            case .settings: return "gearshape"
            }
        }
    }

    @Binding var section: Section
    @ObservedObject var recorder: RecorderController
    @ObservedObject var transcript: TranscriptController
    @ObservedObject var updater: AppUpdateController

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 240, ideal: 260, max: 300)
        } detail: {
            detailContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(detailBackdrop)
        }
        .frame(minWidth: 920, minHeight: 620)
    }

    // MARK: - Frosted Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 16) {
            recordingCapsule
                .padding(.top, 6)

            VStack(spacing: 4) {
                ForEach(Section.allCases, id: \.self) { item in
                    sidebarNavButton(item)
                }
            }

            Divider().opacity(0.45)

            VStack(alignment: .leading, spacing: 8) {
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
                .padding(.horizontal, 10)

                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(sidebarDays) { summary in
                            sidebarDayRow(summary)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 14)
    }

    private var recordingCapsule: some View {
        GlassCard(cornerRadius: 15, padding: 13) {
            HStack(spacing: 11) {
                RecordingDot(status: recorder.status, size: 12)

                VStack(alignment: .leading, spacing: 4) {
                    LiveWaveformView(
                        levels: recorder.levelHistory,
                        isActive: recorder.status == .recording,
                        barWidth: 2.5,
                        spacing: 2.5,
                        maxHeight: 18
                    )
                    Text(recorder.status == .recording ? recorder.todayClockLabel : recorder.headline)
                        .font(AearFont.timer)
                        .foregroundStyle(recorder.status == .recording ? Color.primary : Color.secondary)
                }

                Spacer(minLength: 4)

                Button {
                    recorder.toggle()
                } label: {
                    Image(systemName: recorder.wantsRecording ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(recorder.wantsRecording ? Color.primary : Color.white)
                        .frame(width: 34, height: 34)
                        .background(
                            recorder.wantsRecording ? AnyShapeStyle(AearTheme.ceruleanSoft) : AnyShapeStyle(AearTheme.cerulean),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .help(recorder.wantsRecording ? "暂停录音" : "开始录音")
            }
        }
    }

    private func sidebarNavButton(_ item: Section) -> some View {
        let selected = section == item
        return Button {
            section = item
        } label: {
            HStack(spacing: 10) {
                Image(systemName: item.symbol)
                    .font(.system(size: 15, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? AearTheme.cerulean : .secondary)
                    .frame(width: 22)
                Text(item.title)
                    .font(selected ? AearFont.bodySemibold : AearFont.body)
                    .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.88))
                Spacer()
                if item == .todos, transcript.openTodoCount > 0 {
                    Text("\(transcript.openTodoCount)")
                        .font(AearFont.metaMedium)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(AearTheme.cerulean, in: Capsule())
                        .monospacedDigit()
                } else if item == .settings, updater.availableRelease != nil {
                    Circle()
                        .fill(AearTheme.cerulean)
                        .frame(width: 8, height: 8)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                selected ? AearTheme.ceruleanSoft : Color.clear,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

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

    private func sidebarDayRow(_ summary: DaySummary) -> some View {
        let selected = section == .timeline && transcript.day == summary.day
        return Button {
            transcript.day = summary.day
            section = .timeline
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
                        .frame(width: 7, height: 7)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                selected ? AearTheme.ceruleanSoft.opacity(0.8) : Color.clear,
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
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

    // MARK: - Detail View

    @ViewBuilder
    private var detailContent: some View {
        switch section {
        case .timeline:
            TranscriptTimelineView(
                recorder: recorder,
                transcript: transcript,
                updater: updater,
                openSkillHub: { section = .skill },
                openSettings: { section = .settings }
            )
        case .todos:
            TodoListView(transcript: transcript)
        case .search:
            SearchView(
                transcript: transcript,
                onJumpToTimeline: { section = .timeline }
            )
        case .skill:
            SkillHubView(recorder: recorder, transcript: transcript)
        case .settings:
            SettingsPane(controller: recorder, transcript: transcript, updater: updater)
        }
    }

    private var detailBackdrop: some View {
        LinearGradient(
            colors: [
                Color(nsColor: .windowBackgroundColor),
                AearTheme.cerulean.opacity(0.03),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .ignoresSafeArea()
    }
}
