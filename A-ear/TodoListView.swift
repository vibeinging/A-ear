import AearCore
import SwiftUI

/// Dedicated Todo List workspace aggregating AI-extracted action items from conversations
/// and user-created manual todos, with one-click audio replay and desktop floating overlay toggle.
struct TodoListView: View {
    let transcript: TranscriptController
    @ObservedObject var todoState: TodoUIState
    var onOpenRecords: () -> Void = {}

    private enum Filter: String, CaseIterable {
        case open = "未完成"
        case all = "全部"
        case done = "已完成"
    }

    @State private var filter: Filter = .open
    @State private var newTaskText = ""
    @State private var copiedNotice = false
    @State private var expandedSummaryID: String?

    private var filteredTodos: [TodoEntry] {
        switch filter {
        case .open: return todoState.openTodos
        case .all: return todoState.todos
        case .done: return todoState.doneTodos
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                headerBar
                quickAddBar
                    .padding(.horizontal, 24)
                    .padding(.bottom, 12)

                if filteredTodos.isEmpty {
                    emptyState
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(Array(filteredTodos.enumerated()), id: \.element.id) { index, item in
                                TodoListRowView(
                                    item: item,
                                    transcript: transcript,
                                    isExpanded: expandedSummaryID == item.id,
                                    onToggleSummary: {
                                        withAnimation(.easeInOut(duration: 0.16)) {
                                            expandedSummaryID = (expandedSummaryID == item.id) ? nil : item.id
                                        }
                                    },
                                    onJumpToConversation: { summary in
                                        transcript.jumpToConversation(day: summary.day, conversationStartMS: summary.conversationStartMS)
                                        onOpenRecords()
                                    }
                                )
                                if index < filteredTodos.count - 1 {
                                    Divider().opacity(0.32).padding(.leading, 40)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.85))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(AearTheme.glassBorder, lineWidth: 1)
                        )
                        .padding(.horizontal, 24)
                        .padding(.bottom, 96)
                    }
                }
            }

            PlaybackCapsule(player: transcript.player)
                .padding(.bottom, 18)
                .animation(.spring(response: 0.3, dampingFraction: 0.85), value: transcript.player.segment != nil)
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text("待办清单")
                        .font(AearFont.pageTitle)
                    if todoState.openCount > 0 {
                        Text("\(todoState.openCount) 项待处理")
                            .font(AearFont.metaMedium)
                            .foregroundStyle(AearTheme.cerulean)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(AearTheme.ceruleanSoft, in: Capsule())
                    }
                }
                Text("自动汇总 AI 从每日对话提取的待办，勾选状态与记录详情及桌面悬浮条实时同步。")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            // Filter pill group
            HStack(spacing: 2) {
                ForEach(Filter.allCases, id: \.self) { tab in
                    Button {
                        withAnimation(.easeInOut(duration: 0.14)) { filter = tab }
                    } label: {
                        Text(tab.rawValue)
                            .font(AearFont.metaMedium)
                            .foregroundStyle(filter == tab ? Color.white : Color.primary.opacity(0.75))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                filter == tab ? AearTheme.cerulean : Color.clear,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(Color.primary.opacity(0.055), in: Capsule())
            .overlay(Capsule().strokeBorder(AearTheme.glassBorder, lineWidth: 1))

            Button {
                transcript.setFloatingTodoVisible(!todoState.isFloatingVisible)
            } label: {
                Label(
                    todoState.isFloatingVisible ? "关闭桌面悬浮" : "桌面悬浮待办",
                    systemImage: todoState.isFloatingVisible ? "pin.slash" : "rectangle.topthird.inset.filled"
                )
                .font(AearFont.calloutMedium)
                .foregroundStyle(todoState.isFloatingVisible ? Color.white : AearTheme.cerulean)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    todoState.isFloatingVisible ? AearTheme.cerulean : AearTheme.ceruleanSoft,
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .help("在屏幕最上方显示悬浮待办条（支持鼠标移入展开或图钉固定）")

            Button {
                transcript.copyOpenTodosMarkdown()
                copiedNotice = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    copiedNotice = false
                }
            } label: {
                Label(copiedNotice ? "已复制" : "复制清单", systemImage: copiedNotice ? "checkmark" : "doc.on.doc")
                    .font(AearFont.calloutMedium)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.primary.opacity(0.055), in: Capsule())
                    .overlay(Capsule().strokeBorder(AearTheme.glassBorder, lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .padding(.bottom, 14)
    }

    private var quickAddBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "plus.circle.fill")
                .font(.system(size: 16))
                .foregroundStyle(AearTheme.cerulean)
            TextField("手动添加一条待办，按回车保存…", text: $newTaskText)
                .textFieldStyle(.plain)
                .font(AearFont.body)
                .onSubmit(submitNewTodo)
            if !newTaskText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button("添加", action: submitNewTodo)
                    .buttonStyle(.borderedProminent)
                    .tint(AearTheme.cerulean)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(AearTheme.glassBorder, lineWidth: 1)
        )
    }

    private func submitNewTodo() {
        let trimmed = newTaskText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        transcript.addManualTodo(trimmed)
        newTaskText = ""
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: filter == .done ? "checkmark.seal" : "checklist")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(AearTheme.cerulean.opacity(0.65))
            Text(filter == .open ? "目前没有未完成的待办" : "暂无待办记录")
                .font(AearFont.bodyMedium)
            Text("开启 AI 大模型后，每场对话结束会自动提取待办；你也可以在上方手动新增。")
                .font(AearFont.callout)
                .foregroundStyle(.secondary)
        }
    }
}

private struct TodoListRowView: View {
    let item: TodoEntry
    let transcript: TranscriptController
    let isExpanded: Bool
    let onToggleSummary: () -> Void
    let onJumpToConversation: (ConversationSummaryRecord) -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    transcript.toggleTodo(item)
                }
            } label: {
                Image(systemName: item.isDone ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(item.isDone ? AearTheme.cerulean : Color.secondary.opacity(0.75))
                    .padding(.top, 1)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if !item.owner.isEmpty && item.owner != "待定" {
                        Text(item.owner)
                            .font(AearFont.metaMedium)
                            .foregroundStyle(item.isDone ? .secondary : AearTheme.cerulean)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(item.isDone ? Color.primary.opacity(0.05) : AearTheme.ceruleanSoft, in: Capsule())
                    }
                    Text(item.task)
                        .font(.system(size: 13.5, weight: item.isDone ? .regular : .medium))
                        .foregroundStyle(item.isDone ? Color.primary.opacity(0.42) : Color.primary)
                        .strikethrough(item.isDone, color: Color.primary.opacity(0.55))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }

                HStack(spacing: 6) {
                    Text(TranscriptController.shortDayLabel(for: item.day))
                        .font(AearFont.meta)
                        .foregroundStyle(Color.primary.opacity(item.isDone ? 0.32 : 0.5))
                    if let title = item.sourceTitle, !title.isEmpty {
                        Button(action: onToggleSummary) {
                            HStack(spacing: 3) {
                                Text("· \(title)")
                                    .font(AearFont.meta)
                                    .lineLimit(1)
                                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 8.5, weight: .semibold))
                            }
                            .foregroundStyle(AearTheme.cerulean.opacity(item.isDone ? 0.55 : 0.85))
                        }
                        .buttonStyle(.plain)
                        .help("点击展开/收起这场对话的 AI 总结")
                    } else if !item.isAI {
                        Text("· 手动添加")
                            .font(AearFont.meta)
                            .foregroundStyle(Color.primary.opacity(item.isDone ? 0.32 : 0.5))
                    }
                }

                if isExpanded, let summary = transcript.summary(for: item) {
                    VStack(alignment: .leading, spacing: 6) {
                        if !summary.summary.isEmpty {
                            Text(summary.summary)
                                .font(AearFont.callout)
                                .foregroundStyle(Color.primary.opacity(0.85))
                                .lineSpacing(3)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                        if !summary.keyPoints.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(summary.keyPoints, id: \.self) { pt in
                                    HStack(alignment: .top, spacing: 5) {
                                        Text("·").foregroundStyle(AearTheme.cerulean)
                                        Text(pt)
                                            .font(AearFont.meta)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                        }
                        HStack {
                            Spacer()
                            Button("查看完整对话与原话") {
                                onJumpToConversation(summary)
                            }
                            .font(AearFont.metaMedium)
                            .foregroundStyle(AearTheme.cerulean)
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AearTheme.ceruleanSoft.opacity(0.35), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(.top, 4)
                }
            }

            Spacer(minLength: 8)

            if item.isAI {
                Button {
                    transcript.playTodoAudio(item)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 8))
                        Text(DayTime.clockString(forMS: item.timeMS))
                            .font(AearFont.mono)
                    }
                    .foregroundStyle(AearTheme.cerulean)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(AearTheme.ceruleanSoft, in: Capsule())
                }
                .buttonStyle(.plain)
                .help("回听原话")
            }

            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    transcript.deleteTodo(item)
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.55))
                    .frame(width: 24, height: 24)
                    .background(Color.primary.opacity(0.05), in: Circle())
            }
            .buttonStyle(.plain)
            .opacity(isHovered ? 1 : 0.25)
            .help("删除此待办")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(isHovered ? Color.primary.opacity(0.035) : Color.clear)
        .contentShape(Rectangle())
        .onHover { hovering in
            if isHovered != hovering { isHovered = hovering }
        }
    }
}
