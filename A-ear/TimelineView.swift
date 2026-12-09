import AearCore
import AppKit
import SwiftUI

/// Daily conversation timeline with Liquid Glass conversation cards, speaker tagging,
/// click-to-play audio sync, and the floating bottom playback capsule.
struct TranscriptTimelineView: View {
    @ObservedObject var recorder: RecorderController
    @ObservedObject var transcript: TranscriptController
    @ObservedObject var updater: AppUpdateController
    var openSkillHub: () -> Void
    var openSettings: () -> Void

    @State private var inlineFilter = ""
    @State private var copiedConversationID: Int64?
    @State private var annotatingConversationID: Int64?
    @State private var annotationDraft = ""
    @State private var taggingTarget: TaggingTarget?
    @State private var newSpeakerName = ""
    @State private var hoveredSegmentID: Int64?
    @State private var enrollingSpeaker: SpeakerRecord?
    @State private var triggeredUpdateHere = false
    @AppStorage("aear.dismissedSelfVoicePrompt") private var dismissedSelfVoicePrompt = false

    private enum TaggingTarget: Identifiable {
        case segment(SegmentRecord)
        case conversation(Conversation)

        var id: String {
            switch self {
            case .segment(let s): return "seg-\(s.id)"
            case .conversation(let c): return "conv-\(c.startMS)"
            }
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                headerBar
                updateBannerView
                if transcript.readiness != .ready {
                    ReadinessBanner(transcript: transcript)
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
                    .padding(.horizontal, 24)
                    .padding(.vertical, 6)
                }
                conversationList
            }

            PlaybackCapsule(player: transcript.player)
                .padding(.bottom, 18)
                .animation(.spring(response: 0.3, dampingFraction: 0.85), value: transcript.player.segment != nil)
        }
        .sheet(item: $taggingTarget) { target in
            newSpeakerSheet(for: target)
        }
        .sheet(item: $enrollingSpeaker) { speaker in
            VoiceEnrollmentSheet(speaker: speaker, recorder: recorder, transcript: transcript)
        }
    }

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
                ZStack {
                    Circle()
                        .fill(AearTheme.ceruleanSoft)
                        .frame(width: 34, height: 34)
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(AearTheme.cerulean)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("发现新版本 v\(release.version.description)")
                            .font(AearFont.bodySemibold)
                            .foregroundStyle(.primary)
                        if release.dmgByteCount > 0 {
                            Text("· \(ByteSize.string(release.dmgByteCount))")
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(firstLine)
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 10)

                Link("更新日志", destination: release.htmlURL)
                    .font(AearFont.metaMedium)
                    .foregroundStyle(.secondary)

                Button {
                    triggeredUpdateHere = true
                    updater.downloadAndInstall(release)
                } label: {
                    Label("立即更新", systemImage: "arrow.down")
                        .font(AearFont.metaMedium)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(AearTheme.cerulean, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        updater.dismissBanner(for: release.tagName)
                    }
                } label: {
                    Text("稍后")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(AearTheme.cerulean.opacity(0.28), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.04), radius: 6, y: 2)
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 4)

        case .downloading(let release, let progress):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(AearTheme.cerulean)
                    Text("正在下载 v\(release.version.description)…")
                        .font(AearFont.calloutMedium)
                    Spacer()
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(AearFont.mono)
                        .foregroundStyle(AearTheme.cerulean)
                }
                ProgressView(value: progress)
                    .tint(AearTheme.cerulean)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(AearTheme.cerulean.opacity(0.28), lineWidth: 1)
            )
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 4)

        case .installing(let release, let step):
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("正在更新至 v\(release.version.description)：\(step)")
                    .font(AearFont.callout)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(AearTheme.cerulean.opacity(0.28), lineWidth: 1)
            )
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 4)

        case .error(let message) where triggeredUpdateHere:
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(message)
                    .font(AearFont.meta)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                Spacer()
                Button("重试") {
                    updater.checkNow()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("关闭") {
                    triggeredUpdateHere = false
                }
                .buttonStyle(.plain)
                .font(AearFont.meta)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 4)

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
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(AearTheme.ceruleanSoft)
                    .frame(width: 34, height: 34)
                Image(systemName: "waveform.badge.mic")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(AearTheme.cerulean)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("还没记住你的声音")
                    .font(AearFont.bodySemibold)
                    .foregroundStyle(.primary)
                Text("念一段 8 秒示例句创建本机声纹，之后自动标出所有「我」说的话（含历史录音，不上云）。")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 10)

            Button {
                enrollingSpeaker = transcript.ensureSelfSpeaker()
            } label: {
                Label("念一段话（8 秒）", systemImage: "mic.fill")
                    .font(AearFont.metaMedium)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(AearTheme.cerulean, in: Capsule())
            }
            .buttonStyle(.plain)

            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    dismissedSelfVoicePrompt = true
                }
            } label: {
                Text("稍后")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.plain)
            .help("稍后可以在「设置 → 声纹与 AI」中随时录入")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(AearTheme.cerulean.opacity(0.28), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.04), radius: 6, y: 2)
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    // MARK: - Top Header Bar

    private var headerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(transcript.dayTitle)
                        .font(AearFont.pageTitle)
                    HStack(spacing: 4) {
                        Button { transcript.shiftDay(-1) } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 13, weight: .semibold))
                                .frame(width: 26, height: 26)
                        }
                        .buttonStyle(.plain)
                        .help("前一天")

                        Button { transcript.shiftDay(1) } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .semibold))
                                .frame(width: 26, height: 26)
                        }
                        .buttonStyle(.plain)
                        .disabled(!transcript.canGoForward)
                        .opacity(transcript.canGoForward ? 1 : 0.35)
                        .help("后一天")
                    }
                }
                HStack(spacing: 8) {
                    Text("\(filteredConversations.count) 场对话 · \(transcript.sentenceCountOnCurrentDay) 句")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                    if transcript.pending > 0 {
                        Text("· \(transcript.pending) 块等待转写")
                            .font(AearFont.meta)
                            .foregroundStyle(AearTheme.cerulean)
                    }
                    if transcript.failed > 0 {
                        Text("· \(transcript.failed) 块失败")
                            .font(AearFont.meta)
                            .foregroundStyle(.orange)
                    }
                }
            }

            Spacer()

            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                TextField("筛选当天内容…", text: $inlineFilter)
                    .textFieldStyle(.plain)
                    .font(AearFont.callout)
                    .frame(width: 155)
                if !inlineFilter.isEmpty {
                    Button { inlineFilter = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(AearTheme.glassBorder, lineWidth: 1))

            Button {
                transcript.openQuickNote()
            } label: {
                Label("速记 ⌥⌘N", systemImage: "square.and.pencil")
                    .font(AearFont.calloutMedium)
                    .foregroundStyle(Color.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(AearTheme.glassBorder, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("随时按 ⌥⌘N 记下想法、待办或粘贴内容")

            Button(action: openSkillHub) {
                Label("导出 Skill", systemImage: "sparkles")
                    .font(AearFont.calloutMedium)
                    .foregroundStyle(AearTheme.cerulean)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(AearTheme.ceruleanSoft, in: Capsule())
                    .overlay(Capsule().strokeBorder(AearTheme.cerulean.opacity(0.25), lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 28)
        .padding(.top, 18)
        .padding(.bottom, 14)
    }

    // MARK: - Conversation Cards

    private var filteredConversations: [Conversation] {
        let query = inlineFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return transcript.conversations }
        return transcript.conversations.compactMap { conv in
            let matching = conv.segments.filter {
                $0.displayText.localizedCaseInsensitiveContains(query) ||
                $0.text.localizedCaseInsensitiveContains(query) ||
                ($0.displaySpeaker?.localizedCaseInsensitiveContains(query) ?? false)
            }
            return matching.isEmpty ? nil : Conversation(startMS: conv.startMS, endMS: conv.endMS, segments: matching)
        }
    }

    private var showLiveCard: Bool {
        inlineFilter.isEmpty
            && transcript.day == DayTime.dayKey(for: Date())
            && !transcript.liveUtterances.isEmpty
    }

    private var conversationList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 14) {
                    if !transcript.standaloneNotes.isEmpty {
                        standaloneNotesCard
                    }
                    ForEach(filteredConversations, id: \.startMS) { conversation in
                        conversationCard(conversation)
                    }
                    if showLiveCard {
                        liveConversationCard
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 4)
                .padding(.bottom, transcript.player.segment != nil ? 86 : 24)
            }
            .onChange(of: transcript.nowPlayingID) { _, id in
                guard let id, transcript.player.isPlaying else { return }
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
            .overlay {
                if filteredConversations.isEmpty && !showLiveCard && transcript.standaloneNotes.isEmpty { emptyState }
            }
        }
    }

    private var liveConversationCard: some View {
        GlassCard(cornerRadius: 16, padding: 18) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(AearTheme.coralAmber)
                        .frame(width: 8, height: 8)
                    Text("实时转写中")
                        .font(AearFont.cardTitle)
                    Text("· 封块后自动精校时间戳与声纹")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                    Spacer()
                }

                VStack(alignment: .leading, spacing: 6) {
                    ForEach(transcript.liveUtterances) { live in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(DayTime.clockString(forMS: live.startMS))
                                .font(AearFont.mono)
                                .foregroundStyle(live.isFinal ? Color.secondary : AearTheme.cerulean)
                                .frame(width: 74, alignment: .leading)
                            Text(live.text)
                                .font(AearFont.body)
                                .foregroundStyle(live.isFinal ? Color.primary : AearTheme.cerulean)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                    }
                }
            }
        }
    }

    private var standaloneNotesCard: some View {
        GlassCard(cornerRadius: 16, padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(red: 0.90, green: 0.52, blue: 0.14))
                    Text("我的速记")
                        .font(AearFont.cardTitle)
                    Text("· \(transcript.standaloneNotes.count) 条")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        transcript.openQuickNote()
                    } label: {
                        Label("记一条", systemImage: "plus")
                            .font(AearFont.metaMedium)
                            .foregroundStyle(AearTheme.cerulean)
                    }
                    .buttonStyle(.plain)
                }

                VStack(alignment: .leading, spacing: 6) {
                    ForEach(transcript.standaloneNotes) { note in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(DayTime.clockString(forMS: note.createdMS))
                                .font(AearFont.mono)
                                .foregroundStyle(.secondary)
                            Text(note.text)
                                .font(AearFont.body)
                                .textSelection(.enabled)
                            Spacer(minLength: 8)
                            Button {
                                transcript.deleteNote(note)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("删除这条速记")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color(red: 0.97, green: 0.72, blue: 0.24).opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
        }
    }

    private func conversationCard(_ conversation: Conversation) -> some View {
        GlassCard(cornerRadius: 16, padding: 18) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    if let meeting = transcript.calendarMeeting(for: conversation) {
                        HStack(spacing: 5) {
                            Image(systemName: "calendar")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(AearTheme.cerulean)
                            Text(meeting.title)
                                .font(AearFont.cardTitle)
                                .lineLimit(1)
                        }
                        Text("\(shortTime(conversation.startMS)) – \(shortTime(conversation.endMS))")
                            .font(AearFont.callout)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    } else {
                        Text("\(shortTime(conversation.startMS)) – \(shortTime(conversation.endMS))")
                            .font(AearFont.cardTitle)
                            .monospacedDigit()
                    }
                    Text("· \(DayTime.durationString(ms: conversation.durationMS))")
                        .font(AearFont.callout)
                        .foregroundStyle(.secondary)
                    if let source = transcript.sourceBadge(for: conversation) {
                        HStack(spacing: 4) {
                            Image(systemName: source.symbol)
                                .font(.system(size: 11, weight: .semibold))
                            Text(source.label)
                                .font(AearFont.meta)
                        }
                        .foregroundStyle(AearTheme.cerulean)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(AearTheme.cerulean.opacity(0.12), in: Capsule())
                        .help(source.help)
                    }
                    if isAmbientBystander(conversation) {
                        Text("旁听")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                            .help("未检测到「我」发言，已自动跳过 AI 总结与待办提取（需要时可点右侧 ✨ 手动生成）")
                    }
                    Spacer()
                    let isRefining = transcript.refiningConversationIDs.contains(conversation.startMS)
                    let isSummarizing = transcript.summarizingConversationIDs.contains(conversation.startMS)

                    Button {
                        transcript.refineConversation(conversation)
                    } label: {
                        Group {
                            if isRefining {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "wand.and.stars")
                                    .font(.system(size: 13, weight: .medium))
                            }
                        }
                        .foregroundStyle(isRefining ? AearTheme.cerulean : .secondary)
                        .frame(width: 30, height: 30)
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(isRefining)
                    .help("AI 融合纠错（互补修正双端原话与同音错字）")

                    Button {
                        transcript.summarizeConversation(conversation)
                    } label: {
                        Group {
                            if isSummarizing {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 13, weight: .medium))
                            }
                        }
                        .foregroundStyle(transcript.daySummariesMap[conversation.startMS] != nil || isSummarizing ? AearTheme.cerulean : .secondary)
                        .frame(width: 30, height: 30)
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(isSummarizing)
                    .help("AI 生成纪要、要点与待办")

                    Button {
                        if annotatingConversationID == conversation.startMS {
                            annotatingConversationID = nil
                        } else {
                            annotationDraft = ""
                            annotatingConversationID = conversation.startMS
                        }
                    } label: {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(annotatingConversationID == conversation.startMS ? AearTheme.cerulean : .secondary)
                            .frame(width: 30, height: 30)
                            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("给这场对话记要点")

                    Button {
                        copyText(transcript.formatConversation(conversation))
                        copiedConversationID = conversation.startMS
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                            if copiedConversationID == conversation.startMS { copiedConversationID = nil }
                        }
                    } label: {
                        Image(systemName: copiedConversationID == conversation.startMS ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(copiedConversationID == conversation.startMS ? AearTheme.cerulean : .secondary)
                            .frame(width: 30, height: 30)
                            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("拷贝这场对话")
                }
                .contextMenu {
                    Button("拷贝这场对话") { copyText(transcript.formatConversation(conversation)) }
                    Button("添加本场要点…") {
                        annotationDraft = ""
                        annotatingConversationID = conversation.startMS
                    }
                    Divider()
                    Menu("标记整场说话人") {
                        speakerMenuItems(for: .conversation(conversation))
                    }
                }

                if let summary = transcript.daySummariesMap[conversation.startMS] {
                    summaryCard(summary, in: conversation)
                }

                let convNotes = transcript.notes(for: conversation)
                if !convNotes.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(convNotes) { note in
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
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color(red: 0.97, green: 0.72, blue: 0.24).opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }

                if annotatingConversationID == conversation.startMS {
                    HStack(spacing: 8) {
                        TextField("输入本场会议要点 / 结论 / 待办…", text: $annotationDraft)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit {
                                transcript.addNote(annotationDraft, conversationStartMS: conversation.startMS)
                                annotationDraft = ""
                                annotatingConversationID = nil
                            }
                        Button("保存") {
                            transcript.addNote(annotationDraft, conversationStartMS: conversation.startMS)
                            annotationDraft = ""
                            annotatingConversationID = nil
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AearTheme.cerulean)
                        .controlSize(.small)
                        .disabled(annotationDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    ForEach(conversation.segments) { segment in
                        sentenceRow(segment)
                    }
                }
            }
        }
    }

    private func sentenceRow(_ segment: SegmentRecord) -> some View {
        let playing = transcript.nowPlayingID == segment.id
        let hovered = hoveredSegmentID == segment.id
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(DayTime.clockString(forMS: segment.startMS))
                .font(AearFont.mono)
                .foregroundStyle(playing ? AearTheme.cerulean : .secondary)
                .frame(width: 74, alignment: .leading)

            speakerChip(for: segment, visible: hovered || playing)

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

            // Plays this sentence alone and pauses after it; the play button in the capsule
            // carries on from there.
            Button {
                transcript.play(segment, onlyThis: true)
            } label: {
                Image(systemName: playing && transcript.player.isSingleSentence && transcript.player.isPlaying
                      ? "speaker.wave.2.fill" : "play.circle")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(AearTheme.cerulean)
                    .frame(width: 24, height: 20)
            }
            .buttonStyle(.plain)
            .help("单独听这一句")
            .opacity(hovered || (playing && transcript.player.isSingleSentence) ? 1 : 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            playing ? AearTheme.ceruleanSoft : (hovered ? Color.primary.opacity(0.04) : Color.clear),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .contentShape(Rectangle())
        .onTapGesture { transcript.play(segment) }
        .onHover { inside in
            if inside { hoveredSegmentID = segment.id } else if hoveredSegmentID == segment.id { hoveredSegmentID = nil }
        }
        .help("点击从这句开始连续播放")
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
                speakerMenuItems(for: .segment(segment))
            }
        }
    }

    private func aiErrorBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(AearFont.callout)
                .foregroundStyle(.primary)
            Spacer()
            Button("去配置") {
                transcript.aiActionError = nil
                openSettings()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button { transcript.aiActionError = nil } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.orange.opacity(0.3), lineWidth: 1))
        .padding(.horizontal, 24)
        .padding(.bottom, 8)
    }

    private func summaryCard(_ summary: ConversationSummaryRecord, in conversation: Conversation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(AearTheme.cerulean)
                Text(summary.title)
                    .font(AearFont.calloutMedium)
                    .foregroundStyle(.primary)
                Text("· \(summary.model)")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    transcript.summarizeConversation(conversation)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("重新生成 AI 纪要")

                Button {
                    transcript.deleteConversationSummary(for: conversation)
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
                    .font(AearFont.callout)
                    .foregroundStyle(.primary.opacity(0.92))
                    .textSelection(.enabled)
            }

            if !summary.keyPoints.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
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
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(summary.actionItems) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Button {
                                transcript.toggleActionItem(in: summary, item: item)
                            } label: {
                                Image(systemName: item.isDone ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 13))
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
                                    transcript.jumpToTimeMS(ms, segmentID: item.segmentID, in: conversation)
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "play.fill")
                                            .font(.system(size: 8))
                                        Text(DayTime.clockString(forMS: ms))
                                            .font(AearFont.mono)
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
                .padding(.top, 2)
            }
        }
        .padding(12)
        .background(AearTheme.cerulean.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(AearTheme.cerulean.opacity(0.18), lineWidth: 1)
        )
    }

    private func linkBannerView(_ banner: TranscriptController.LinkBanner) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .foregroundStyle(AearTheme.cerulean)
            Text(banner.message)
                .font(AearFont.callout)
                .foregroundStyle(.primary)
            Spacer()
            Button("撤销") { transcript.undoLastLink() }
                .buttonStyle(.bordered)
                .controlSize(.small)
            Button { transcript.dismissLinkBanner() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(AearTheme.cerulean.opacity(0.25), lineWidth: 1))
        .padding(.horizontal, 24)
        .padding(.bottom, 8)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    /// The speaker of a sentence: confirmed/auto pill (opens speaker menu), a voice suggestion
    /// with one-click ✓/✕, or a faint 「标注」 on hover for unlabelled sentences.
    @ViewBuilder
    private func speakerChip(for segment: SegmentRecord, visible: Bool) -> some View {
        if let speaker = segment.displaySpeaker {
            Menu {
                if segment.speakerSource == .auto {
                    Button("确认是「\(speaker)」") { transcript.confirmSuggestion(for: segment) }
                    Divider()
                }
                speakerMenuItems(for: .segment(segment))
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
                    speakerMenuItems(for: .segment(segment))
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
        } else {
            Menu {
                speakerMenuItems(for: .segment(segment))
            } label: {
                Label("标注", systemImage: "person.crop.circle.badge.plus")
                    .font(AearFont.metaMedium)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.05), in: Capsule())
                    .opacity(visible ? 1 : 0)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("标注这句是谁说的")
        }
    }

    @ViewBuilder
    private func speakerMenuItems(for target: TaggingTarget) -> some View {
        let attendees = meetingAttendees(for: target)
        Button("标记为「我」") {
            let me = transcript.ensureSelfSpeaker()
            apply(speaker: me, to: target)
        }
        if !transcript.hasSelfVoiceprint {
            Button("念一段话，录入「我」的声纹…") {
                enrollingSpeaker = transcript.ensureSelfSpeaker()
            }
        }
        if !attendees.isEmpty {
            Divider()
            Section("本场日历参会人") {
                ForEach(attendees, id: \.self) { attendee in
                    Button(attendee) {
                        let speaker = transcript.ensureSpeaker(named: attendee)
                        apply(speaker: speaker, to: target)
                    }
                }
            }
        }
        ForEach(transcript.speakers.filter { !$0.isSelf && !attendees.contains($0.name) }) { speaker in
            Button(speaker.name) {
                apply(speaker: speaker, to: target)
            }
        }
        Divider()
        Button("新建说话人…") {
            newSpeakerName = ""
            taggingTarget = target
        }
        Button("清除说话人标记") {
            apply(speaker: nil, to: target)
        }
    }

    private func meetingAttendees(for target: TaggingTarget) -> [String] {
        switch target {
        case .conversation(let conv):
            return transcript.calendarMeeting(for: conv)?.attendees ?? []
        case .segment(let seg):
            guard let conv = transcript.conversations.first(where: { $0.startMS <= seg.startMS && $0.endMS >= seg.startMS }) else {
                return []
            }
            return transcript.calendarMeeting(for: conv)?.attendees ?? []
        }
    }

    private func isAmbientBystander(_ conversation: Conversation) -> Bool {
        guard transcript.hasSelfVoiceprint,
              conversation.segments.count >= 4,
              transcript.calendarMeeting(for: conversation) == nil else {
            return false
        }
        let isCall = conversation.segments.contains { $0.speakerLabel == "对方" }
        if isCall { return false }
        let selfID = transcript.speakers.first(where: { $0.isSelf })?.id
        let userSpoke = conversation.segments.contains { seg in
            if let selfID, seg.speakerID == selfID { return true }
            return seg.displaySpeaker == "我"
        }
        return !userSpoke
    }

    private func apply(speaker: SpeakerRecord?, to target: TaggingTarget) {
        switch target {
        case .segment(let segment):
            transcript.assignSpeaker(speaker, to: segment)
        case .conversation(let conversation):
            transcript.assignSpeaker(speaker, toConversation: conversation)
        }
    }

    private func newSpeakerSheet(for target: TaggingTarget) -> some View {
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

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: inlineFilter.isEmpty ? "waveform.and.magnifyingglass" : "magnifyingglass")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(AearTheme.cerulean.opacity(0.6))
            if !inlineFilter.isEmpty {
                Text("当天没有包含「\(inlineFilter)」的内容")
                    .font(AearFont.body)
                    .foregroundStyle(.secondary)
            } else if transcript.readiness == .ready {
                Text(transcript.day == DayTime.dayKey(for: Date()) ? "今天的录音转出文字后，会按对话自动出现在这里" : "这一天没有转写文字")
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

    private func shortTime(_ ms: Int64) -> String {
        String(DayTime.clockString(forMS: ms).prefix(5))
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Compact glass banner shown only when speech recognition needs attention.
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
                }
            case .installing(let progress):
                banner("正在下载中文语音模型（\(Int(progress * 100))%）…") {
                    ProgressView(value: progress).frame(width: 140)
                }
            case .notAllowed:
                banner("A-ear 尚未获得语音识别权限，请在「系统设置 › 隐私与安全性 › 语音识别」开启") {
                    HStack(spacing: 8) {
                        Button("打开系统设置") { Self.openSpeechSettings() }
                        Button("重新检查") { transcript.start() }
                    }
                }
            case .unavailable(let reason):
                banner(reason) { EmptyView() }
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 8)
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
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(AearTheme.cerulean.opacity(0.25), lineWidth: 1))
    }

    static func openSpeechSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition") {
            NSWorkspace.shared.open(url)
        }
    }
}
