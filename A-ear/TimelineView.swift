import AearCore
import AppKit
import SwiftUI

fileprivate enum TimelineTaggingTarget: Identifiable {
    case segment(SegmentRecord)
    case conversation(Conversation)

    var id: String {
        switch self {
        case .segment(let s): return "seg-\(s.id)"
        case .conversation(let c): return "conv-\(c.startMS)"
        }
    }
}

fileprivate enum DetailSelection: Equatable {
    case live
    case conversation(Int64)
    case standaloneNotes
}

/// Apple Notes / Granola style split-view records workspace:
/// Left column lists the day's substantive calls & conversations (newest first, noisy snippets
/// collapsed at the bottom); right column presents an immersive summary, todos, and lazy-loaded transcript.
struct TranscriptTimelineView: View {
    let recorder: RecorderController
    @ObservedObject var transcript: TranscriptController
    @ObservedObject var updater: AppUpdateController
    var openSettings: () -> Void

    @State private var inlineFilter = ""
    @State private var selection: DetailSelection?
    @State private var showNoiseSnippets = false
    @State private var taggingTarget: TimelineTaggingTarget?
    @State private var newSpeakerName = ""
    @State private var enrollingSpeaker: SpeakerRecord?
    @State private var triggeredUpdateHere = false
    @AppStorage("aear.dismissedSelfVoicePrompt") private var dismissedSelfVoicePrompt = false

    var body: some View {
        VStack(spacing: 0) {
            topBanners

            HStack(spacing: 0) {
                leftListColumn
                    .frame(width: 292)
                    .frame(maxHeight: .infinity)

                Divider().opacity(0.35)

                rightDetailColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            syncSelectionIfNeeded()
        }
        .onChange(of: transcript.conversationItems) { _, _ in
            syncSelectionIfNeeded()
        }
        .onChange(of: transcript.day) { _, _ in
            if transcript.requestedConversationStartMS == nil {
                selection = nil
            }
            syncSelectionIfNeeded()
        }
        .onChange(of: transcript.requestedConversationStartMS) { _, requested in
            if let requested {
                selection = .conversation(requested)
                transcript.requestedConversationStartMS = nil
            }
        }
        .onChange(of: inlineFilter) { _, _ in
            syncSelectionIfNeeded()
        }
        .sheet(item: $taggingTarget) { target in
            newSpeakerSheet(for: target)
        }
        .sheet(item: $enrollingSpeaker) { speaker in
            VoiceEnrollmentSheet(speaker: speaker, recorder: recorder, transcript: transcript)
        }
    }

    // MARK: - Top Banners (Only rendered when needed)

    @ViewBuilder
    private var topBanners: some View {
        VStack(spacing: 0) {
            updateBannerView
            if transcript.readiness != .ready {
                ReadinessBanner(transcript: transcript)
            }
            if let autoSummary = transcript.recentAutoSummaryBanner {
                autoSummaryBanner(autoSummary)
            }
            if shouldShowSelfVoicePrompt {
                selfVoicePromptBanner
            }
            if let banner = transcript.linkBanner {
                linkBannerView(banner)
            }
            if let aiError = transcript.aiActionError {
                aiErrorBanner(aiError)
            }
            if let problem = transcript.playbackProblem {
                HStack(spacing: 8) {
                    Image(systemName: "speaker.slash.fill").foregroundStyle(.orange)
                    Text(problem).font(.callout).foregroundStyle(.orange)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 6)
            }
        }
    }

    // MARK: - Filtered Items

    private var filteredItems: [ConversationItemMeta] {
        let query = inlineFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return transcript.conversationItems }
        return transcript.conversationItems.compactMap { meta in
            if meta.displayTitle.localizedCaseInsensitiveContains(query)
                || (meta.summary?.summary.localizedCaseInsensitiveContains(query) ?? false) {
                return meta
            }
            let matching = meta.conversation.segments.filter {
                $0.displayText.localizedCaseInsensitiveContains(query)
                    || $0.text.localizedCaseInsensitiveContains(query)
                    || ($0.displaySpeaker?.localizedCaseInsensitiveContains(query) ?? false)
            }
            guard !matching.isEmpty else { return nil }
            let filteredConv = Conversation(
                startMS: meta.conversation.startMS,
                endMS: meta.conversation.endMS,
                segments: matching
            )
            return ConversationItemMeta(
                conversation: filteredConv,
                meeting: meta.meeting,
                sourceBadge: meta.sourceBadge,
                notes: meta.notes,
                summary: meta.summary,
                isAmbientBystander: meta.isAmbientBystander,
                isDualTrackCall: meta.isDualTrackCall,
                isNoiseSnippet: meta.isNoiseSnippet,
                displayTitle: meta.displayTitle,
                previewText: meta.previewText
            )
        }
    }

    private var filteredSubstantive: [ConversationItemMeta] {
        filteredItems.filter { !$0.isNoiseSnippet }
    }

    private var filteredNoise: [ConversationItemMeta] {
        filteredItems.filter { $0.isNoiseSnippet }
    }

    private var filteredStandaloneNotes: [NoteRecord] {
        let query = inlineFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return transcript.standaloneNotes }
        return transcript.standaloneNotes.filter { $0.text.localizedCaseInsensitiveContains(query) }
    }

    private var isTodayUnfiltered: Bool {
        inlineFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && transcript.day == DayTime.dayKey(for: Date())
    }

    private func syncSelectionIfNeeded() {
        if let requested = transcript.requestedConversationStartMS,
           filteredItems.contains(where: { $0.id == requested }) {
            selection = .conversation(requested)
            transcript.requestedConversationStartMS = nil
            return
        }
        switch selection {
        case .conversation(let id):
            if filteredItems.contains(where: { $0.id == id }) { return }
        case .live:
            if isTodayUnfiltered { return }
        case .standaloneNotes:
            if !filteredStandaloneNotes.isEmpty { return }
        case nil:
            break
        }
        if let first = filteredSubstantive.first {
            selection = .conversation(first.id)
        } else if let firstAny = filteredItems.first {
            selection = .conversation(firstAny.id)
        } else if !filteredStandaloneNotes.isEmpty {
            selection = .standaloneNotes
        } else if isTodayUnfiltered && (recorder.status == .recording || !transcript.live.isEmpty) {
            selection = .live
        } else {
            selection = nil
        }
    }

    // MARK: - Left Conversation List Column

    private var leftListColumn: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text(transcript.dayTitle)
                        .font(.system(size: 18, weight: .bold))
                        .lineLimit(1)
                    HStack(spacing: 2) {
                        Button { transcript.shiftDay(-1) } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 11.5, weight: .semibold))
                                .frame(width: 22, height: 22)
                                .background(Color.primary.opacity(0.055), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("前一天")

                        Button { transcript.shiftDay(1) } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11.5, weight: .semibold))
                                .frame(width: 22, height: 22)
                                .background(Color.primary.opacity(0.055), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!transcript.canGoForward)
                        .opacity(transcript.canGoForward ? 1 : 0.35)
                        .help("后一天")
                    }

                    Spacer(minLength: 4)

                    Button {
                        transcript.openQuickNote()
                    } label: {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)
                            .frame(width: 26, height: 26)
                            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("速记一条想法或要点（⌥⌘N）")
                }

                HStack(spacing: 6) {
                    Text("\(filteredSubstantive.count) 场主要记录")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                    if !filteredNoise.isEmpty {
                        Text("· \(filteredNoise.count) 零碎")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }
                    if transcript.pending > 0 {
                        Text("· 转写中 \(transcript.pending)")
                            .font(AearFont.meta)
                            .foregroundStyle(AearTheme.cerulean)
                    }
                    if transcript.failed > 0 {
                        Button {
                            transcript.retryFailed()
                        } label: {
                            Text("· \(transcript.failed) 失败（点此重试）")
                                .font(AearFont.meta)
                                .foregroundStyle(.orange)
                        }
                        .buttonStyle(.plain)
                        .help("重新转写失败的录音分段")
                    }
                    Spacer()
                }

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    TextField("筛选当天记录…", text: $inlineFilter)
                        .textFieldStyle(.plain)
                        .font(AearFont.callout)
                    if !inlineFilter.isEmpty {
                        Button { inlineFilter = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 10)

            Divider().opacity(0.35)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if isTodayUnfiltered {
                        TodayLiveListGate(
                            recorder: recorder,
                            live: transcript.live,
                            transcript: transcript,
                            isSelected: selection == .live,
                            onSelect: { selection = .live }
                        )
                    }

                    ForEach(filteredSubstantive) { meta in
                        ConversationListRow(
                            meta: meta,
                            isSelected: selection == .conversation(meta.id),
                            onSelect: { selection = .conversation(meta.id) }
                        )
                    }

                    if !filteredStandaloneNotes.isEmpty {
                        Button {
                            selection = .standaloneNotes
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color(red: 0.90, green: 0.52, blue: 0.14))
                                Text("我的速记")
                                    .font(AearFont.calloutMedium)
                                Spacer()
                                Text("\(filteredStandaloneNotes.count)")
                                    .font(AearFont.metaMedium)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 9)
                            .background(
                                selection == .standaloneNotes ? AearTheme.ceruleanSoft : Color.primary.opacity(0.03),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(selection == .standaloneNotes ? AearTheme.cerulean.opacity(0.45) : Color.clear, lineWidth: 1)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    if !filteredNoise.isEmpty {
                        DisclosureGroup(isExpanded: $showNoiseSnippets) {
                            VStack(spacing: 4) {
                                ForEach(filteredNoise) { meta in
                                    ConversationListRow(
                                        meta: meta,
                                        compact: true,
                                        isSelected: selection == .conversation(meta.id),
                                        onSelect: { selection = .conversation(meta.id) }
                                    )
                                }
                            }
                            .padding(.top, 4)
                        } label: {
                            Text("零碎片段（\(filteredNoise.count)）")
                                .font(AearFont.metaMedium)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.top, 6)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
            }
            .overlay {
                if filteredItems.isEmpty && filteredStandaloneNotes.isEmpty && (!isTodayUnfiltered || recorder.status != .recording) {
                    VStack(spacing: 6) {
                        Image(systemName: "waveform")
                            .font(.system(size: 24, weight: .light))
                            .foregroundStyle(.secondary.opacity(0.6))
                        Text(inlineFilter.isEmpty ? "当天暂无记录" : "无匹配内容")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }
                    .padding()
                }
            }
        }
    }

    // MARK: - Right Detail Column

    private var rightDetailColumn: some View {
        ZStack(alignment: .bottom) {
            Group {
                switch selection {
                case .live:
                    LiveDetailPane(live: transcript.live, transcript: transcript)
                case .standaloneNotes:
                    StandaloneNotesDetailPane(notes: filteredStandaloneNotes, transcript: transcript)
                case .conversation(let startMS):
                    if let meta = filteredItems.first(where: { $0.id == startMS }) {
                        ConversationDetailPane(
                            meta: meta,
                            transcript: transcript,
                            isRefining: transcript.refiningConversationIDs.contains(meta.id),
                            isSummarizing: transcript.summarizingConversationIDs.contains(meta.id),
                            nowPlayingID: transcript.nowPlayingID,
                            isPlayerPlaying: transcript.player.isPlaying,
                            isPlayerSingleSentence: transcript.player.isSingleSentence,
                            speakers: transcript.speakers,
                            hasSelfVoiceprint: transcript.hasSelfVoiceprint,
                            onTagTarget: { taggingTarget = $0 },
                            onEnrollSelf: { enrollingSpeaker = transcript.ensureSelfSpeaker() }
                        )
                    } else {
                        TimelineEmptyMessage(
                            inlineFilter: inlineFilter,
                            readiness: transcript.readiness,
                            isToday: transcript.day == DayTime.dayKey(for: Date())
                        )
                    }
                case nil:
                    TimelineEmptyMessage(
                        inlineFilter: inlineFilter,
                        readiness: transcript.readiness,
                        isToday: transcript.day == DayTime.dayKey(for: Date())
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            PlaybackCapsule(player: transcript.player)
                .padding(.bottom, 18)
                .animation(.spring(response: 0.3, dampingFraction: 0.85), value: transcript.player.segment != nil)
        }
    }

    // MARK: - Banners

    @ViewBuilder
    private var updateBannerView: some View {
        switch updater.state {
        case .available(let release) where updater.dismissedTag != release.tagName:
            let firstLine = release.notes
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-#* ")) }
                .first { !$0.isEmpty }
                ?? "点击一键下载、校验签名并自动重启升级。"
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(AearTheme.cerulean)

                VStack(alignment: .leading, spacing: 2) {
                    Text("发现新版本 v\(release.version.description)")
                        .font(AearFont.calloutMedium)
                    Text(firstLine)
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Link("更新日志", destination: release.htmlURL)
                    .font(AearFont.metaMedium)
                    .foregroundStyle(.secondary)

                Button("立即更新") {
                    triggeredUpdateHere = true
                    updater.downloadAndInstall(release)
                }
                .buttonStyle(.borderedProminent)
                .tint(AearTheme.cerulean)
                .controlSize(.small)

                Button("稍后") {
                    updater.dismissBanner(for: release.tagName)
                }
                .buttonStyle(.plain)
                .font(AearFont.meta)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(AearTheme.ceruleanSoft.opacity(0.65))

        case .downloading(let release, let progress):
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(AearTheme.cerulean)
                Text("正在下载 v\(release.version.description)…").font(AearFont.calloutMedium)
                ProgressView(value: progress).frame(width: 140).tint(AearTheme.cerulean)
                Text("\(Int((progress * 100).rounded()))%").font(AearFont.mono).foregroundStyle(AearTheme.cerulean)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(AearTheme.ceruleanSoft.opacity(0.65))

        case .installing(let release, let step):
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("正在更新至 v\(release.version.description)：\(step)")
                    .font(AearFont.callout)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(AearTheme.ceruleanSoft.opacity(0.65))

        case .error(let message) where triggeredUpdateHere:
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(message).font(AearFont.meta).foregroundStyle(.orange).lineLimit(2)
                Spacer()
                Button("重试") { updater.checkNow() }.buttonStyle(.bordered).controlSize(.small)
                Button("关闭") { triggeredUpdateHere = false }.buttonStyle(.plain).font(AearFont.meta)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.1))

        default:
            EmptyView()
        }
    }

    private var shouldShowSelfVoicePrompt: Bool {
        transcript.diarizationSettings.provider == .localModel
            && !transcript.hasSelfVoiceprint
            && !dismissedSelfVoicePrompt
    }

    private var selfVoicePromptBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform.badge.mic")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(AearTheme.cerulean)
            Text("还没记住你的声音：念 8 秒示例句创建本机声纹，之后自动标出所有「我」说的话。")
                .font(AearFont.meta)
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer()
            Button("念一段话（8 秒）") {
                enrollingSpeaker = transcript.ensureSelfSpeaker()
            }
            .buttonStyle(.borderedProminent)
            .tint(AearTheme.cerulean)
            .controlSize(.small)

            Button("稍后") {
                dismissedSelfVoicePrompt = true
            }
            .buttonStyle(.plain)
            .font(AearFont.meta)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(AearTheme.ceruleanSoft.opacity(0.5))
    }

    private func autoSummaryBanner(_ summary: ConversationSummaryRecord) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles").foregroundStyle(AearTheme.cerulean)
            let todoSuffix = summary.actionItems.isEmpty ? "" : " · 提取 \(summary.actionItems.count) 条待办"
            Text("刚完成纪要：《\(summary.title)》\(todoSuffix)")
                .font(AearFont.callout)
                .lineLimit(1)
            Spacer()
            Button("查看纪要") {
                transcript.jumpToConversation(day: summary.day, conversationStartMS: summary.conversationStartMS)
                transcript.dismissAutoSummaryBanner()
            }
            .buttonStyle(.borderedProminent)
            .tint(AearTheme.cerulean)
            .controlSize(.small)

            Button("知道了") {
                transcript.dismissAutoSummaryBanner()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(AearTheme.ceruleanSoft.opacity(0.55))
    }

    private func aiErrorBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(message).font(AearFont.callout).lineLimit(2)
            Spacer()
            Button("去配置") {
                transcript.aiActionError = nil
                openSettings()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button { transcript.aiActionError = nil } label: {
                Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.1))
    }

    private func linkBannerView(_ banner: TranscriptController.LinkBanner) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles").foregroundStyle(AearTheme.cerulean)
            Text(banner.message).font(AearFont.callout)
            Spacer()
            Button("撤销") { transcript.undoLastLink() }.buttonStyle(.bordered).controlSize(.small)
            Button { transcript.dismissLinkBanner() } label: {
                Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(AearTheme.ceruleanSoft.opacity(0.5))
    }

    // MARK: - Speaker Creation Sheet

    private func apply(speaker: SpeakerRecord?, to target: TimelineTaggingTarget) {
        switch target {
        case .segment(let segment):
            transcript.assignSpeaker(speaker, to: segment)
        case .conversation(let conversation):
            transcript.assignSpeaker(speaker, toConversation: conversation)
        }
    }

    private func newSpeakerSheet(for target: TimelineTaggingTarget) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("新建说话人")
                .font(.headline)
            TextField("例如：同事 A、产品经理", text: $newSpeakerName)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("取消") { taggingTarget = nil }
                Button("确定") {
                    if let created = transcript.addSpeaker(name: newSpeakerName) {
                        apply(speaker: created, to: target)
                    }
                    taggingTarget = nil
                }
                .keyboardShortcut(.defaultAction)
                .disabled(newSpeakerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 300)
    }
}

// MARK: - Left Column Rows

private struct TodayLiveListGate: View {
    @ObservedObject var recorder: RecorderController
    @ObservedObject var live: LiveTranscriptState
    let transcript: TranscriptController
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        if recorder.status == .recording || !live.isEmpty {
            LiveSidebarRow(
                live: live,
                transcript: transcript,
                isRecording: recorder.status == .recording,
                isSelected: isSelected,
                onSelect: onSelect
            )
        }
    }
}

private struct LiveSidebarRow: View {
    @ObservedObject var live: LiveTranscriptState
    let transcript: TranscriptController
    let isRecording: Bool
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(isRecording ? AearTheme.coralAmber : AearTheme.cerulean)
                        .frame(width: 7, height: 7)
                    Text(isRecording ? "正在录制 · 实时字幕" : "刚结束的实时片段")
                        .font(AearFont.calloutMedium)
                        .foregroundStyle(.primary)
                    Spacer()
                }
                if let last = live.utterances.last {
                    Text(last.text)
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                } else {
                    Text("开口后 1–2 秒内将在此实时显示")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? AearTheme.ceruleanSoft : AearTheme.coralAmberSoft.opacity(0.5),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isSelected ? AearTheme.cerulean.opacity(0.5) : AearTheme.coralAmber.opacity(0.25), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onAppear { transcript.beginLiveCaptionDemand() }
        .onDisappear { transcript.endLiveCaptionDemand() }
    }
}

private struct ConversationListRow: View {
    let meta: ConversationItemMeta
    var compact: Bool = false
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: compact ? 3 : 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(meta.displayTitle)
                        .font(compact ? AearFont.callout : AearFont.calloutMedium)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(DayTime.durationString(ms: meta.conversation.durationMS))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                HStack(spacing: 5) {
                    Text(String(DayTime.clockString(forMS: meta.conversation.startMS).prefix(5)))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)

                    if meta.isDualTrackCall {
                        miniTag("双轨通话", tint: AearTheme.cerulean)
                    } else if meta.meeting != nil {
                        miniTag("日历", tint: AearTheme.cerulean)
                    }

                    if let summary = meta.summary {
                        let openCount = summary.actionItems.filter { !$0.isDone }.count
                        if openCount > 0 {
                            miniTag("\(openCount) 待办", tint: AearTheme.coralAmber)
                        } else {
                            miniTag("纪要", tint: Color(red: 0.16, green: 0.68, blue: 0.56))
                        }
                    }

                    Spacer()
                }

                if !compact && !meta.previewText.isEmpty {
                    Text(meta.previewText)
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, compact ? 7 : 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? AearTheme.ceruleanSoft : Color.primary.opacity(0.025),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isSelected ? AearTheme.cerulean.opacity(0.45) : Color.primary.opacity(0.05), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func miniTag(_ title: String, tint: Color) -> some View {
        Text(title)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(tint.opacity(0.12), in: Capsule())
    }
}

// MARK: - Right Detail Panes

private struct ConversationDetailPane: View {
    let meta: ConversationItemMeta
    let transcript: TranscriptController
    let isRefining: Bool
    let isSummarizing: Bool
    let nowPlayingID: Int64?
    let isPlayerPlaying: Bool
    let isPlayerSingleSentence: Bool
    let speakers: [SpeakerRecord]
    let hasSelfVoiceprint: Bool
    let onTagTarget: (TimelineTaggingTarget) -> Void
    let onEnrollSelf: () -> Void

    @State private var copied = false
    @State private var copiedSummary = false
    @State private var isAnnotating = false
    @State private var annotationDraft = ""
    @State private var isTranscriptExpanded = true

    var body: some View {
        let attendees = meta.meeting?.attendees ?? []
        VStack(spacing: 0) {
            detailHeader(attendees: attendees)
            Divider().opacity(0.35)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if let summary = meta.summary {
                            summaryCard(summary)
                        } else if !meta.isNoiseSnippet {
                            summarizePromptBar
                        }

                        if !meta.notes.isEmpty || isAnnotating {
                            notesSection
                        }

                        transcriptHeader

                        if isTranscriptExpanded {
                            ForEach(meta.conversation.segments) { segment in
                                TimelineSentenceRow(
                                    segment: segment,
                                    transcript: transcript,
                                    conversation: meta.conversation,
                                    attendees: attendees,
                                    speakers: speakers,
                                    hasSelfVoiceprint: hasSelfVoiceprint,
                                    isPlaying: nowPlayingID == segment.id,
                                    isPlayerPlaying: isPlayerPlaying,
                                    isPlayerSingleSentence: isPlayerSingleSentence,
                                    onTagSegment: { onTagTarget(.segment(segment)) },
                                    onEnrollSelf: onEnrollSelf
                                )
                            }
                        }
                    }
                    .padding(.horizontal, 26)
                    .padding(.top, 18)
                    .padding(.bottom, transcript.player.segment != nil ? 92 : 28)
                }
                .onChange(of: nowPlayingID) { _, id in
                    guard let id, isPlayerPlaying, isTranscriptExpanded else { return }
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
        }
    }

    private func detailHeader(attendees: [String]) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(meta.displayTitle)
                    .font(.system(size: 20, weight: .bold))
                    .lineLimit(1)

                HStack(spacing: 8) {
                    Text("\(shortTime(meta.conversation.startMS)) – \(shortTime(meta.conversation.endMS))")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Text("· \(DayTime.durationString(ms: meta.conversation.durationMS))")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                    if meta.isDualTrackCall {
                        Text("双轨通话")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AearTheme.cerulean)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(AearTheme.ceruleanSoft, in: Capsule())
                    }
                    if let source = meta.sourceBadge {
                        Label(source.label, systemImage: source.symbol)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AearTheme.cerulean)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(AearTheme.ceruleanSoft, in: Capsule())
                            .help(source.help)
                    }
                    if meta.isAmbientBystander {
                        Text("旁听")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                            .help("未检测到「我」发言，已自动跳过 AI 总结与待办提取")
                    }
                }
            }

            Spacer(minLength: 10)

            Button {
                transcript.summarizeConversation(meta.conversation)
            } label: {
                HStack(spacing: 5) {
                    if isSummarizing {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "sparkles")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    Text(meta.summary == nil ? "AI 纪要" : "重生成")
                        .font(AearFont.metaMedium)
                }
                .foregroundStyle(meta.summary == nil ? Color.white : AearTheme.cerulean)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(meta.summary == nil ? AearTheme.cerulean : AearTheme.ceruleanSoft, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isSummarizing)
            .help("AI 生成纪要、要点与待办")

            Button {
                if isAnnotating {
                    isAnnotating = false
                } else {
                    annotationDraft = ""
                    isAnnotating = true
                }
            } label: {
                Label("记要点", systemImage: "square.and.pencil")
                    .font(AearFont.metaMedium)
                    .foregroundStyle(isAnnotating ? AearTheme.cerulean : .primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.055), in: Capsule())
            }
            .buttonStyle(.plain)

            Button {
                let payload = meta.summary != nil
                    ? transcript.formatFullConversationMarkdown(meta)
                    : transcript.formatConversation(meta.conversation)
                copyText(payload)
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
            } label: {
                Label(copied ? "已复制" : (meta.summary != nil ? "复制全文" : "复制原话"), systemImage: copied ? "checkmark" : "doc.on.doc")
                    .font(AearFont.metaMedium)
                    .foregroundStyle(copied ? AearTheme.cerulean : .primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.055), in: Capsule())
            }
            .buttonStyle(.plain)
            .help(meta.summary != nil ? "复制完整 AI 纪要与原话逐字稿" : "复制本场原话逐字稿")

            Menu {
                if let summary = meta.summary {
                    Button {
                        copyText(TranscriptController.formatSummaryText(
                            title: meta.displayTitle,
                            day: meta.conversation.segments.first?.day ?? transcript.day,
                            startMS: meta.conversation.startMS,
                            endMS: meta.conversation.endMS,
                            summary: summary,
                            notes: meta.notes
                        ))
                    } label: {
                        Label("仅复制 AI 纪要（适合发群）", systemImage: "doc.text")
                    }
                }
                Button {
                    copyText(transcript.formatConversation(meta.conversation))
                } label: {
                    Label("仅复制原话逐字稿", systemImage: "text.alignleft")
                }
                Button {
                    exportMarkdown(meta)
                } label: {
                    Label("导出 Markdown 文件…", systemImage: "square.and.arrow.up")
                }

                Divider()

                Button {
                    transcript.refineConversation(meta.conversation)
                } label: {
                    Label(isRefining ? "AI 纠错中…" : "AI 融合纠错", systemImage: "wand.and.stars")
                }
                .disabled(isRefining)

                Divider()

                Menu("标记整场说话人") {
                    SpeakerMenuItems(
                        attendees: attendees,
                        speakers: speakers,
                        hasSelfVoiceprint: hasSelfVoiceprint,
                        onAssign: { speaker in
                            transcript.assignSpeaker(speaker, toConversation: meta.conversation)
                        },
                        onEnrollSelf: onEnrollSelf,
                        onEnsureAttendee: { attendee in
                            transcript.assignSpeaker(transcript.ensureSpeaker(named: attendee), toConversation: meta.conversation)
                        },
                        onCreateNew: {
                            onTagTarget(.conversation(meta.conversation))
                        }
                    )
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .background(Color.primary.opacity(0.055), in: Circle())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 14)
    }

    private var summarizePromptBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(AearTheme.cerulean)
            Text("还没有为这场记录生成 AI 纪要与待办")
                .font(AearFont.callout)
                .foregroundStyle(.secondary)
            Spacer()
            Button(isSummarizing ? "正在生成…" : "立即生成") {
                transcript.summarizeConversation(meta.conversation)
            }
            .buttonStyle(.borderedProminent)
            .tint(AearTheme.cerulean)
            .controlSize(.small)
            .disabled(isSummarizing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(AearTheme.cerulean.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(AearTheme.cerulean.opacity(0.16), lineWidth: 1)
        )
    }

    private func summaryCard(_ summary: ConversationSummaryRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(AearTheme.cerulean)
                Text("AI 纪要")
                    .font(AearFont.calloutMedium)
                    .foregroundStyle(.primary)
                Text("· \(summary.model)")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    copyText(TranscriptController.formatSummaryText(
                        title: meta.displayTitle,
                        day: meta.conversation.segments.first?.day ?? transcript.day,
                        startMS: meta.conversation.startMS,
                        endMS: meta.conversation.endMS,
                        summary: summary,
                        notes: meta.notes
                    ))
                    copiedSummary = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copiedSummary = false }
                } label: {
                    Label(copiedSummary ? "已复制纪要" : "复制纪要", systemImage: copiedSummary ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(AearTheme.cerulean)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(AearTheme.ceruleanSoft, in: Capsule())
                }
                .buttonStyle(.plain)
                .help("一键复制结构化纪要、要点与待办，可直接粘贴发群")

                Button {
                    transcript.summarizeConversation(meta.conversation)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("重新生成 AI 纪要")

                Button {
                    transcript.deleteConversationSummary(for: meta.conversation)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("移除这条 AI 纪要")
            }

            if !summary.summary.isEmpty {
                Text(summary.summary)
                    .font(AearFont.body)
                    .foregroundStyle(.primary.opacity(0.94))
                    .lineSpacing(3)
                    .textSelection(.enabled)
            }

            if !summary.keyPoints.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(summary.keyPoints, id: \.self) { point in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("•")
                                .font(AearFont.callout)
                                .foregroundStyle(AearTheme.cerulean)
                            Text(point)
                                .font(AearFont.callout)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }

            if !summary.actionItems.isEmpty {
                Divider().opacity(0.3)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(summary.actionItems) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Button {
                                transcript.toggleActionItem(in: summary, item: item)
                            } label: {
                                Image(systemName: item.isDone ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 14))
                                    .foregroundStyle(item.isDone ? AearTheme.cerulean : Color.secondary.opacity(0.75))
                            }
                            .buttonStyle(.plain)
                            .help(item.isDone ? "标记为未完成" : "标记为已完成")

                            Text(item.owner)
                                .font(AearFont.metaMedium)
                                .foregroundStyle(item.isDone ? .secondary : AearTheme.cerulean)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(item.isDone ? Color.primary.opacity(0.05) : AearTheme.ceruleanSoft, in: Capsule())

                            Text(item.task)
                                .font(AearFont.callout)
                                .foregroundStyle(item.isDone ? .secondary : .primary)
                                .strikethrough(item.isDone, color: .secondary)
                                .textSelection(.enabled)

                            Spacer(minLength: 6)

                            if let ms = item.timeMS {
                                Button {
                                    transcript.jumpToTimeMS(ms, segmentID: item.segmentID, in: meta.conversation)
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "play.fill").font(.system(size: 8))
                                        Text(DayTime.clockString(forMS: ms)).font(AearFont.mono)
                                    }
                                    .foregroundStyle(AearTheme.cerulean)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(AearTheme.cerulean.opacity(0.10), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .help("点击回听此处原音")
                            }
                        }
                    }
                }
            }
        }
        .padding(16)
        .background(AearTheme.cerulean.opacity(0.055), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(AearTheme.cerulean.opacity(0.18), lineWidth: 1)
        )
    }

    private var notesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(meta.notes) { note in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Color(red: 0.90, green: 0.52, blue: 0.14))
                    Text(note.text)
                        .font(AearFont.callout)
                        .textSelection(.enabled)
                    Spacer()
                    Button {
                        transcript.deleteNote(note)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(Color(red: 0.97, green: 0.72, blue: 0.24).opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            if isAnnotating {
                HStack(spacing: 8) {
                    TextField("输入本场会议要点 / 结论 / 待办…", text: $annotationDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { saveAnnotation() }
                    Button("保存", action: saveAnnotation)
                        .buttonStyle(.borderedProminent)
                        .tint(AearTheme.cerulean)
                        .controlSize(.small)
                        .disabled(annotationDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private var transcriptHeader: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                isTranscriptExpanded.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Text("原话逐字稿 · \(meta.conversation.segments.count) 句")
                    .font(AearFont.metaMedium)
                    .foregroundStyle(.secondary)
                Image(systemName: isTranscriptExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("点击任意句从此处连续播放")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary.opacity(0.75))
            }
            .padding(.top, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func saveAnnotation() {
        transcript.addNote(annotationDraft, conversationStartMS: meta.conversation.startMS)
        annotationDraft = ""
        isAnnotating = false
    }

    private func shortTime(_ ms: Int64) -> String {
        String(DayTime.clockString(forMS: ms).prefix(5))
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func exportMarkdown(_ meta: ConversationItemMeta) {
        let dayKey = meta.conversation.segments.first?.day ?? transcript.day
        let sanitizedTitle = meta.displayTitle
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "\(dayKey)-\(sanitizedTitle.isEmpty ? "会议纪要" : sanitizedTitle).md"
        panel.prompt = "导出"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let content = transcript.formatFullConversationMarkdown(meta)
        try? content.write(to: url, atomically: true, encoding: .utf8)
    }
}

private struct LiveDetailPane: View {
    @ObservedObject var live: LiveTranscriptState
    let transcript: TranscriptController
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                HStack(spacing: 8) {
                    Circle().fill(AearTheme.coralAmber).frame(width: 9, height: 9)
                    Text("实时转写中")
                        .font(.system(size: 20, weight: .bold))
                    Text("· 封块或挂断后自动精校并生成纪要")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    let count = transcript.copyRecent(minutes: 5)
                    copied = count > 0
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
                } label: {
                    Label(copied ? "已复制" : "复制近 5 分钟", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(AearFont.metaMedium)
                        .foregroundStyle(AearTheme.cerulean)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(AearTheme.ceruleanSoft, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 16)

            Divider().opacity(0.35)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if live.isEmpty {
                        Text("正在监听麦克风 / 通话声音，开口后 1–2 秒内会逐句显示在这里…")
                            .font(AearFont.body)
                            .foregroundStyle(.secondary)
                            .padding(.top, 24)
                    } else {
                        ForEach(live.utterances) { item in
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text(DayTime.clockString(forMS: item.startMS))
                                    .font(AearFont.mono)
                                    .foregroundStyle(item.isFinal ? Color.secondary : AearTheme.cerulean)
                                    .frame(width: 74, alignment: .leading)
                                Text(item.text)
                                    .font(AearFont.body)
                                    .foregroundStyle(item.isFinal ? Color.primary : AearTheme.cerulean)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                        }
                    }
                }
                .padding(.horizontal, 26)
                .padding(.vertical, 18)
            }
        }
    }
}

private struct StandaloneNotesDetailPane: View {
    let notes: [NoteRecord]
    let transcript: TranscriptController

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color(red: 0.90, green: 0.52, blue: 0.14))
                    Text("我的速记")
                        .font(.system(size: 20, weight: .bold))
                    Text("· \(notes.count) 条")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("记一条") {
                    transcript.openQuickNote()
                }
                .buttonStyle(.borderedProminent)
                .tint(AearTheme.cerulean)
                .controlSize(.small)
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 16)

            Divider().opacity(0.35)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(notes) { note in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(DayTime.clockString(forMS: note.createdMS))
                                .font(AearFont.mono)
                                .foregroundStyle(.secondary)
                            Text(note.text)
                                .font(AearFont.body)
                                .textSelection(.enabled)
                            Spacer()
                            Button {
                                transcript.deleteNote(note)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(Color(red: 0.97, green: 0.72, blue: 0.24).opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
                .padding(.horizontal, 26)
                .padding(.vertical, 18)
            }
        }
    }
}

private struct TimelineEmptyMessage: View {
    let inlineFilter: String
    let readiness: TranscriptController.Readiness
    let isToday: Bool

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: inlineFilter.isEmpty ? "waveform.and.magnifyingglass" : "magnifyingglass")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(AearTheme.cerulean.opacity(0.6))
            if !inlineFilter.isEmpty {
                Text("当天没有包含「\(inlineFilter)」的内容")
                    .font(AearFont.body)
                    .foregroundStyle(.secondary)
            } else if readiness == .ready {
                Text(isToday ? "接入通话或开始录音后，纪要与原话会按场次出现在这里" : "这一天没有转写文字")
                    .font(AearFont.body)
                    .foregroundStyle(.secondary)
            } else {
                Text("录音先存着，中文语音识别就绪后会自动转写")
                    .font(AearFont.body)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
    }
}

// MARK: - Transcript Sentence Row

private struct TimelineSentenceRow: View {
    let segment: SegmentRecord
    let transcript: TranscriptController
    let conversation: Conversation
    let attendees: [String]
    let speakers: [SpeakerRecord]
    let hasSelfVoiceprint: Bool
    let isPlaying: Bool
    let isPlayerPlaying: Bool
    let isPlayerSingleSentence: Bool
    let onTagSegment: () -> Void
    let onEnrollSelf: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(DayTime.clockString(forMS: segment.startMS))
                .font(AearFont.mono)
                .foregroundStyle(isPlaying ? AearTheme.cerulean : .secondary)
                .frame(width: 72, alignment: .leading)

            speakerChip

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(segment.displayText)
                    .font(AearFont.body)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                if segment.isAIRefined {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(AearTheme.cerulean.opacity(0.75))
                        .help("AI 已融合纠错 · 原始转写：\(segment.text)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isHovered || (isPlaying && isPlayerSingleSentence) {
                Button {
                    transcript.play(segment, onlyThis: true)
                } label: {
                    Image(systemName: isPlaying && isPlayerSingleSentence && isPlayerPlaying
                          ? "speaker.wave.2.fill" : "play.circle")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(AearTheme.cerulean)
                        .frame(width: 24, height: 20)
                }
                .buttonStyle(.plain)
                .help("单独听这一句")
            } else {
                Color.clear.frame(width: 24, height: 20)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            isPlaying ? AearTheme.ceruleanSoft : (isHovered ? Color.primary.opacity(0.04) : Color.clear),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .contentShape(Rectangle())
        .onTapGesture { transcript.play(segment) }
        .onHover { inside in
            if isHovered != inside { isHovered = inside }
        }
        .id(segment.id)
        .contextMenu {
            Button("单独听这一句") { transcript.play(segment, onlyThis: true) }
            Button("从这句开始播放") { transcript.play(segment) }
            Divider()
            if segment.speakerSource == .auto, let speaker = segment.displaySpeaker {
                Button("确认是「\(speaker)」") { transcript.confirmSuggestion(for: segment) }
            } else if let suggested = segment.suggestedSpeaker {
                Button("确认是「\(suggested)」") { transcript.confirmSuggestion(for: segment) }
                Button("不是「\(suggested)」") { transcript.rejectSuggestion(for: segment) }
            }
            Button("拷贝这句话") { copyText(segment.displayText) }
            Button("拷贝带时间戳的原话") { copyText(TranscriptController.formatSegment(segment)) }
            if segment.isAIRefined {
                Button("拷贝原始转写") { copyText(segment.text) }
                Button("还原为原始转写") { transcript.revertRefinement(for: segment) }
            }
            Divider()
            Menu("标记说话人") {
                segmentSpeakerMenuItems
            }
        }
    }

    @ViewBuilder
    private var speakerChip: some View {
        if let speaker = segment.displaySpeaker {
            Menu {
                if segment.speakerSource == .auto {
                    Button("确认是「\(speaker)」") { transcript.confirmSuggestion(for: segment) }
                    Divider()
                }
                segmentSpeakerMenuItems
            } label: {
                SpeakerPill(
                    speakerID: segment.speakerID,
                    label: speaker,
                    isAuto: segment.speakerSource == .auto,
                    score: segment.speakerScore
                )
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
        } else if let suggested = segment.suggestedSpeaker {
            HStack(spacing: 4) {
                Menu {
                    segmentSpeakerMenuItems
                } label: {
                    Text("\(suggested)?")
                        .font(AearFont.metaMedium)
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)

                Button {
                    transcript.confirmSuggestion(for: segment)
                } label: {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(AearTheme.cerulean)
                        .frame(width: 16, height: 16)
                        .background(AearTheme.ceruleanSoft, in: Circle())
                }
                .buttonStyle(.plain)
                .help("确认是「\(suggested)」")

                Button {
                    transcript.rejectSuggestion(for: segment)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                        .background(Color.primary.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .help("不是「\(suggested)」")
            }
            .padding(.leading, 8)
            .padding(.trailing, 4)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.04), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), style: StrokeStyle(lineWidth: 0.8, dash: [3, 2])))
            .fixedSize()
            .help(segment.speakerScore.map { "声纹猜测是「\(suggested)」（相似度 \(Int(($0 * 100).rounded()))%）" } ?? "声纹猜测是「\(suggested)」")
        } else if isHovered || isPlaying {
            Menu {
                segmentSpeakerMenuItems
            } label: {
                Label("标注", systemImage: "person.crop.circle.badge.plus")
                    .font(AearFont.metaMedium)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.05), in: Capsule())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .frame(minWidth: 62, alignment: .leading)
            .help("标注这句是谁说的")
        } else {
            Color.clear.frame(width: 62, height: 20)
        }
    }

    private var segmentSpeakerMenuItems: some View {
        SpeakerMenuItems(
            attendees: attendees,
            speakers: speakers,
            hasSelfVoiceprint: hasSelfVoiceprint,
            onAssign: { speaker in
                transcript.assignSpeaker(speaker, to: segment)
            },
            onEnrollSelf: onEnrollSelf,
            onEnsureAttendee: { attendee in
                transcript.assignSpeaker(transcript.ensureSpeaker(named: attendee), to: segment)
            },
            onCreateNew: onTagSegment
        )
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func exportMarkdown(_ meta: ConversationItemMeta) {
        let dayKey = meta.conversation.segments.first?.day ?? transcript.day
        let sanitizedTitle = meta.displayTitle
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "\(dayKey)-\(sanitizedTitle.isEmpty ? "会议纪要" : sanitizedTitle).md"
        panel.prompt = "导出"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let content = transcript.formatFullConversationMarkdown(meta)
        try? content.write(to: url, atomically: true, encoding: .utf8)
    }
}

private struct SpeakerMenuItems: View {
    let attendees: [String]
    let speakers: [SpeakerRecord]
    let hasSelfVoiceprint: Bool
    let onAssign: (SpeakerRecord?) -> Void
    let onEnrollSelf: () -> Void
    let onEnsureAttendee: (String) -> Void
    let onCreateNew: () -> Void

    var body: some View {
        Button("标记为「我」") {
            let selfSpeaker = speakers.first(where: { $0.isSelf })
            if let selfSpeaker {
                onAssign(selfSpeaker)
            } else {
                onEnrollSelf()
            }
        }
        if !hasSelfVoiceprint {
            Button("念一段话，录入「我」的声纹…") {
                onEnrollSelf()
            }
        }
        if !attendees.isEmpty {
            Divider()
            Section("本场日历参会人") {
                ForEach(attendees, id: \.self) { attendee in
                    Button(attendee) {
                        onEnsureAttendee(attendee)
                    }
                }
            }
        }
        ForEach(speakers.filter { !$0.isSelf && !attendees.contains($0.name) }) { speaker in
            Button(speaker.name) {
                onAssign(speaker)
            }
        }
        Divider()
        Button("新建说话人…") {
            onCreateNew()
        }
        Button("清除说话人标记") {
            onAssign(nil)
        }
    }
}

/// Compact banner shown only when speech recognition needs attention.
struct ReadinessBanner: View {
    @ObservedObject var transcript: TranscriptController

    var body: some View {
        Group {
            switch transcript.readiness {
            case .ready, .checking:
                EmptyView()
            case .missingModel:
                banner("还没有安装中文离线语音模型，录音暂时无法转写") {
                    Button("立即下载语言包") { transcript.installModel() }
                        .buttonStyle(.borderedProminent)
                        .tint(AearTheme.cerulean)
                        .controlSize(.small)
                }
            case .installing(let progress):
                banner("正在下载中文语音模型（\(Int(progress * 100))%）…") {
                    ProgressView(value: progress).frame(width: 140)
                }
            case .notAllowed:
                banner("A-ear 尚未获得语音识别权限，请在「系统设置 › 隐私与安全性 › 语音识别」开启") {
                    HStack(spacing: 8) {
                        Button("打开系统设置") { Self.openSpeechSettings() }.controlSize(.small)
                        Button("重新检查") { transcript.start() }.controlSize(.small)
                    }
                }
            case .unavailable(let reason):
                banner(reason) { EmptyView() }
            }
        }
    }

    private func banner<Actions: View>(_ text: String, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(AearTheme.cerulean)
            Text(text)
                .font(AearFont.callout)
                .foregroundStyle(.primary)
            Spacer()
            actions()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(AearTheme.ceruleanSoft.opacity(0.45))
    }

    static func openSpeechSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition") {
            NSWorkspace.shared.open(url)
        }
    }
}
