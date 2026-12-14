import AearCore
import AppKit
import SwiftUI

/// Global cross-day full-text search sheet (⌘K), observing `SearchUIState` with debounced
/// off-MainActor SQLite queries.
struct SearchView: View {
    let transcript: TranscriptController
    @ObservedObject var search: SearchUIState
    var onJumpToTimeline: () -> Void
    var onClose: () -> Void = {}

    @FocusState private var queryFocused: Bool

    private let dayRanges: [(label: String, days: Int)] = [
        ("近 7 天", 7),
        ("近 30 天", 30),
        ("全部时间", 0),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("全局搜索")
                        .font(AearFont.cardTitle)
                    Spacer()
                    Button {
                        onClose()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .background(Color.primary.opacity(0.06), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.escape, modifiers: [])
                }

                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                    TextField("搜索说过的话、会议结论、待办或关键词…", text: $search.query)
                        .textFieldStyle(.plain)
                        .font(AearFont.body)
                        .focused($queryFocused)
                        .onSubmit { transcript.runSearch() }
                    if search.isSearching {
                        ProgressView().controlSize(.small)
                    } else if !search.query.isEmpty {
                        Button {
                            search.query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(AearTheme.glassBorder, lineWidth: 1))

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(dayRanges, id: \.days) { item in
                            filterChip(item.label, selected: search.daysLimit == item.days) {
                                search.daysLimit = item.days
                            }
                        }

                        if !transcript.speakers.isEmpty {
                            Divider().frame(height: 14)
                            filterChip("所有说话人", selected: search.speakerID == nil) {
                                search.speakerID = nil
                            }
                            ForEach(transcript.speakers) { speaker in
                                filterChip(speaker.name, selected: search.speakerID == speaker.id) {
                                    search.speakerID = speaker.id
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)

            Divider().opacity(0.35)

            ScrollView {
                LazyVStack(spacing: 8) {
                    if !search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        HStack {
                            Text("找到 \(search.hits.count) 条匹配记录")
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 4)

                        ForEach(search.hits) { hit in
                            hitCard(hit)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
            .overlay {
                if search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "text.magnifyingglass")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(AearTheme.cerulean.opacity(0.6))
                        Text("输入关键词（支持空格多词）跨天搜原话、AI 纪要、待办与速记")
                            .font(AearFont.callout)
                            .foregroundStyle(.secondary)
                    }
                } else if !search.isSearching && search.hits.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(.secondary.opacity(0.6))
                        Text("没有找到包含「\(search.query)」的记录")
                            .font(AearFont.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .onAppear {
            queryFocused = true
        }
    }

    private func hitCard(_ hit: GlobalSearchHit) -> some View {
        Button {
            switch hit.kind {
            case .segment:
                if let seg = hit.segment {
                    transcript.jumpToConversation(day: seg.day, conversationStartMS: nil, playSegment: seg)
                } else {
                    transcript.jumpToConversation(day: hit.day, conversationStartMS: hit.conversationStartMS)
                }
            case .todo:
                transcript.jumpToConversation(day: hit.day, conversationStartMS: hit.conversationStartMS, playSegment: hit.segment)
            case .summary, .note:
                transcript.jumpToConversation(day: hit.day, conversationStartMS: hit.conversationStartMS)
            }
            onJumpToTimeline()
        } label: {
            GlassCard(cornerRadius: 12, padding: 13) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("\(hit.day)  \(DayTime.clockString(forMS: hit.timeMS))")
                            .font(AearFont.mono)
                            .foregroundStyle(AearTheme.cerulean)

                        switch hit.kind {
                        case .summary:
                            kindBadge("AI 纪要", symbol: "sparkles", tint: AearTheme.cerulean)
                        case .todo:
                            kindBadge("待办", symbol: "checklist", tint: Color(red: 0.16, green: 0.68, blue: 0.56))
                        case .note:
                            kindBadge("速记", symbol: "pin.fill", tint: Color(red: 0.90, green: 0.52, blue: 0.14))
                        case .segment:
                            if let speaker = hit.speakerLabel {
                                SpeakerPill(speakerID: hit.speakerID, label: speaker)
                            }
                        }

                        Spacer()

                        if hit.segment != nil {
                            Label("回听原音", systemImage: "play.circle")
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                        } else {
                            Label("查看记录", systemImage: "arrow.right.circle")
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if !hit.title.isEmpty && hit.kind != .segment {
                        highlightedText(hit.title, query: search.query)
                            .font(AearFont.calloutMedium)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }

                    highlightedText(hit.snippet, query: search.query)
                        .font(hit.kind == .summary ? AearFont.callout : AearFont.body)
                        .foregroundStyle(hit.kind == .summary ? .secondary : .primary)
                        .lineLimit(hit.kind == .summary ? 3 : 4)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("拷贝内容") {
                let text = hit.segment.map(TranscriptController.formatSegment) ?? (hit.title.isEmpty ? hit.snippet : "\(hit.title)\n\(hit.snippet)")
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
    }

    private func kindBadge(_ label: String, symbol: String, tint: Color) -> some View {
        Label(label, systemImage: symbol)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.13), in: Capsule())
    }

    private func filterChip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(selected ? AearFont.metaMedium : AearFont.meta)
                .foregroundStyle(selected ? AearTheme.cerulean : .secondary)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(selected ? AearTheme.ceruleanSoft : Color.primary.opacity(0.055), in: Capsule())
                .overlay(Capsule().strokeBorder(selected ? AearTheme.cerulean.opacity(0.3) : Color.clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func highlightedText(_ text: String, query: String) -> Text {
        let tokens = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !tokens.isEmpty else { return Text(text) }
        var attributed = AttributedString(text)
        for token in tokens {
            var searchStart = attributed.startIndex
            while searchStart < attributed.endIndex,
                  let range = attributed[searchStart..<attributed.endIndex].range(of: token, options: .caseInsensitive) {
                attributed[range].backgroundColor = AearTheme.ceruleanSoft
                attributed[range].foregroundColor = AearTheme.cerulean
                searchStart = range.upperBound
            }
        }
        return Text(attributed)
    }
}
