import AearCore
import AppKit
import SwiftUI

/// Global cross-day full-text search over all transcribed sentences.
struct SearchView: View {
    @ObservedObject var transcript: TranscriptController
    var onJumpToTimeline: () -> Void

    private let dayRanges: [(label: String, days: Int)] = [
        ("近 7 天", 7),
        ("近 30 天", 30),
        ("全部时间", 0),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
                Text("全部搜索")
                    .font(AearFont.pageTitle)

                HStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                        TextField("搜索说过的话，例如会议结论、项目名、待办…", text: $transcript.searchQuery)
                            .textFieldStyle(.plain)
                            .font(AearFont.body)
                            .onSubmit { transcript.runSearch() }
                        if !transcript.searchQuery.isEmpty {
                            Button {
                                transcript.searchQuery = ""
                                transcript.runSearch()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(AearTheme.glassBorder, lineWidth: 1))
                }

                HStack(spacing: 8) {
                    ForEach(dayRanges, id: \.days) { item in
                        filterChip(item.label, selected: transcript.searchDaysLimit == item.days) {
                            transcript.searchDaysLimit = item.days
                            transcript.runSearch()
                        }
                    }

                    if !transcript.speakers.isEmpty {
                        Divider().frame(height: 14)
                        filterChip("所有说话人", selected: transcript.searchSpeakerID == nil) {
                            transcript.searchSpeakerID = nil
                            transcript.runSearch()
                        }
                        ForEach(transcript.speakers) { speaker in
                            filterChip(speaker.name, selected: transcript.searchSpeakerID == speaker.id) {
                                transcript.searchSpeakerID = speaker.id
                                transcript.runSearch()
                            }
                        }
                    }
                    Spacer()
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 18)
            .onChange(of: transcript.searchQuery) { _, _ in
                transcript.runSearch()
            }

            ScrollView {
                LazyVStack(spacing: 10) {
                    if !transcript.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        HStack {
                            Text("找到 \(transcript.searchResults.count) 条匹配记录")
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 4)

                        ForEach(transcript.searchResults) { segment in
                            resultCard(segment)
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
            .overlay {
                if transcript.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "text.magnifyingglass")
                            .font(.system(size: 32, weight: .light))
                            .foregroundStyle(AearTheme.cerulean.opacity(0.6))
                        Text("输入关键词检索历史转写，点击结果可直接回听原音")
                            .font(AearFont.body)
                            .foregroundStyle(.secondary)
                    }
                } else if transcript.searchResults.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 32, weight: .light))
                            .foregroundStyle(.secondary.opacity(0.6))
                        Text("没有找到包含「\(transcript.searchQuery)」的记录")
                            .font(AearFont.body)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func resultCard(_ segment: SegmentRecord) -> some View {
        Button {
            transcript.jumpToAndPlay(segment)
            onJumpToTimeline()
        } label: {
            GlassCard(cornerRadius: 14, padding: 15) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text("\(segment.day)  \(DayTime.clockString(forMS: segment.startMS))")
                            .font(AearFont.mono)
                            .foregroundStyle(AearTheme.cerulean)
                        if let speaker = segment.displaySpeaker {
                            SpeakerPill(speakerID: segment.speakerID, label: speaker)
                        }
                        Spacer()
                        Label("跳转并回听", systemImage: "play.circle")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }
                    highlightedText(segment.displayText, query: transcript.searchQuery)
                        .font(AearFont.body)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("拷贝原话") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(TranscriptController.formatSegment(segment), forType: .string)
            }
        }
    }

    private func filterChip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(selected ? AearFont.metaMedium : AearFont.meta)
                .foregroundStyle(selected ? AearTheme.cerulean : .secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(selected ? AnyShapeStyle(AearTheme.ceruleanSoft) : AnyShapeStyle(.regularMaterial), in: Capsule())
                .overlay(Capsule().strokeBorder(selected ? AearTheme.cerulean.opacity(0.3) : AearTheme.glassBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func highlightedText(_ text: String, query: String) -> Text {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Text(text) }
        var attributed = AttributedString(text)
        var searchStart = attributed.startIndex
        while searchStart < attributed.endIndex,
              let range = attributed[searchStart..<attributed.endIndex].range(of: trimmed, options: .caseInsensitive) {
            attributed[range].backgroundColor = AearTheme.ceruleanSoft
            attributed[range].foregroundColor = AearTheme.cerulean
            searchStart = range.upperBound
        }
        return Text(attributed)
    }
}
