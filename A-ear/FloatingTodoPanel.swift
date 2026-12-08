import AearCore
import AppKit
import SwiftUI

/// Borderless floating panel that stays above all Spaces and can accept keyboard input
/// for quick-adding todos without stealing full app activation unless clicked.
private final class FloatingTodoWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Shared state so `FloatingTodoPanelController` and SwiftUI animate in lockstep
/// without ever stretching the collapsed pill to the expanded window frame.
@MainActor
private final class FloatingTodoOverlayState: ObservableObject {
    @Published var isExpanded = false
}

/// Manages the top-of-screen floating Todo List overlay supporting two modes:
/// 1. Hover mode: docks as a slim translucent capsule under the menu bar and expands smoothly on hover.
/// 2. Pinned mode: stays expanded as a draggable frosted-glass card floating on screen.
@MainActor
final class FloatingTodoPanelController {
    private let transcript: TranscriptController
    private let overlayState = FloatingTodoOverlayState()
    private var panel: FloatingTodoWindow?
    private var isPinned = false
    private var collapseWork: DispatchWorkItem?
    private var shrinkFrameWork: DispatchWorkItem?

    private let collapsedSize = NSSize(width: 176, height: 30)
    private let expandedSize = NSSize(width: 392, height: 400)

    init(transcript: TranscriptController) {
        self.transcript = transcript
    }

    func show(pinned: Bool) {
        cancelTimers()
        isPinned = pinned
        overlayState.isExpanded = pinned
        let win = ensurePanel()
        win.isMovableByWindowBackground = pinned
        applyFrame(expanded: pinned, recenterTop: true)
        win.orderFrontRegardless()
    }

    func hide() {
        cancelTimers()
        overlayState.isExpanded = false
        panel?.orderOut(nil)
    }

    func updateMode(pinned: Bool) {
        cancelTimers()
        isPinned = pinned
        guard let win = panel else { return }
        win.isMovableByWindowBackground = pinned
        if pinned {
            applyFrame(expanded: true, recenterTop: false)
            withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                overlayState.isExpanded = true
            }
        } else {
            withAnimation(.easeInOut(duration: 0.16)) {
                overlayState.isExpanded = false
            }
            scheduleFrameShrink(recenterTop: true)
        }
    }

    fileprivate func setHovering(_ hovering: Bool, keepOpen: Bool) {
        guard !isPinned else { return }
        cancelTimers()
        if hovering || keepOpen {
            if !overlayState.isExpanded {
                applyFrame(expanded: true, recenterTop: false)
                withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                    overlayState.isExpanded = true
                }
            }
        } else {
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isPinned else { return }
                withAnimation(.easeInOut(duration: 0.16)) {
                    self.overlayState.isExpanded = false
                }
                self.scheduleFrameShrink(recenterTop: false)
            }
            collapseWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
        }
    }

    private func scheduleFrameShrink(recenterTop: Bool) {
        shrinkFrameWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.overlayState.isExpanded else { return }
            self.applyFrame(expanded: false, recenterTop: recenterTop)
        }
        shrinkFrameWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
    }

    private func cancelTimers() {
        collapseWork?.cancel()
        collapseWork = nil
        shrinkFrameWork?.cancel()
        shrinkFrameWork = nil
    }

    private func ensurePanel() -> FloatingTodoWindow {
        if let panel { return panel }
        let win = FloatingTodoWindow(
            contentRect: NSRect(origin: .zero, size: collapsedSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.level = .floating
        win.hidesOnDeactivate = false
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        win.isMovableByWindowBackground = isPinned

        let host = NSHostingView(
            rootView: FloatingTodoPanelContent(
                transcript: transcript,
                state: overlayState,
                collapsedSize: collapsedSize,
                expandedSize: expandedSize,
                onHoverChanged: { [weak self] hovering, keepOpen in
                    self?.setHovering(hovering, keepOpen: keepOpen)
                }
            )
        )
        win.contentView = host
        panel = win
        return win
    }

    private func applyFrame(expanded: Bool, recenterTop: Bool) {
        guard let win = panel else { return }
        let targetSize = expanded ? expandedSize : collapsedSize
        let screen = win.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let targetOrigin: NSPoint
        if recenterTop || win.frame.width == 0 {
            let x = visible.midX - targetSize.width / 2
            let y = visible.maxY - targetSize.height - 6
            targetOrigin = NSPoint(x: round(x), y: round(y))
        } else {
            // Keep top-center anchored while switching between pill and card.
            let midX = win.frame.midX
            let topY = win.frame.maxY
            let rawX = midX - targetSize.width / 2
            let clampedX = min(max(rawX, visible.minX + 8), visible.maxX - targetSize.width - 8)
            let clampedY = max(visible.minY + 8, topY - targetSize.height)
            targetOrigin = NSPoint(x: round(clampedX), y: round(clampedY))
        }

        win.setFrame(NSRect(origin: targetOrigin, size: targetSize), display: true)
    }
}

private struct FloatingTodoPanelContent: View {
    @ObservedObject var transcript: TranscriptController
    @ObservedObject var state: FloatingTodoOverlayState
    let collapsedSize: NSSize
    let expandedSize: NSSize
    let onHoverChanged: (Bool, Bool) -> Void

    private enum Tab: Equatable {
        case open
        case done
    }

    @State private var activeTab: Tab = .open
    @State private var selectedTodoID: String?
    @State private var isHovering = false
    @State private var hoveredItemID: String?
    @State private var newTask = ""
    @FocusState private var inputFocused: Bool

    private var selectedTodo: TodoEntry? {
        guard let id = selectedTodoID else { return nil }
        return transcript.todos.first { $0.id == id }
    }

    private var openTodos: [TodoEntry] {
        transcript.todos.filter { !$0.isDone }
    }

    private var doneTodos: [TodoEntry] {
        transcript.todos.filter { $0.isDone }
    }

    private var visibleTodos: [TodoEntry] {
        activeTab == .open ? openTodos : doneTodos
    }

    var body: some View {
        ZStack(alignment: .top) {
            if state.isExpanded {
                expandedCard
                    .frame(width: expandedSize.width, height: expandedSize.height)
                    .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .top)))
            } else {
                collapsedPill
                    .frame(width: collapsedSize.width, height: collapsedSize.height)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onHover { hovering in
            isHovering = hovering
            onHoverChanged(hovering, inputFocused)
        }
        .onChange(of: inputFocused) { _, focused in
            onHoverChanged(isHovering, focused)
        }
    }

    private var collapsedPill: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(openTodos.isEmpty ? Color(red: 0.16, green: 0.68, blue: 0.56) : AearTheme.cerulean)
                .frame(width: 7, height: 7)
            Text(openTodos.isEmpty ? "A-ear 待办 · 已清空" : "A-ear 待办 · \(openTodos.count)")
                .font(AearFont.metaMedium)
                .foregroundStyle(.primary)
                .monospacedDigit()
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .frame(width: collapsedSize.width, height: collapsedSize.height)
        .background(
            ZStack {
                Capsule().fill(.regularMaterial)
                Capsule().fill(Color(nsColor: .windowBackgroundColor).opacity(0.92))
            }
        )
        .overlay(Capsule().strokeBorder(AearTheme.cerulean.opacity(0.35), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.16), radius: 8, y: 2)
    }

    private var expandedCard: some View {
        Group {
            if let item = selectedTodo, let summary = transcript.summary(for: item) {
                detailCard(item: item, summary: summary)
            } else {
                listCard
            }
        }
        .padding(14)
        .frame(width: expandedSize.width, height: expandedSize.height)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.regularMaterial)
                RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(nsColor: .windowBackgroundColor).opacity(0.94))
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.22), radius: 18, y: 8)
    }

    private var listCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Top bar
            HStack(spacing: 8) {
                Image(systemName: "checklist")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AearTheme.cerulean)
                Text("A-ear 待办")
                    .font(AearFont.calloutMedium)
                if !openTodos.isEmpty {
                    Text("\(openTodos.count)")
                        .font(AearFont.metaMedium)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(AearTheme.cerulean, in: Capsule())
                        .monospacedDigit()
                }

                Spacer()

                windowControls
            }

            // Quick add row
            HStack(spacing: 6) {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(AearTheme.cerulean)
                TextField("快速记一条待办，回车添加…", text: $newTask)
                    .textFieldStyle(.plain)
                    .font(AearFont.callout)
                    .focused($inputFocused)
                    .onSubmit(submitQuickTodo)
                if !newTask.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("添加", action: submitQuickTodo)
                        .font(AearFont.metaMedium)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(AearTheme.cerulean, in: Capsule())
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            // Todo list
            if visibleTodos.isEmpty {
                VStack(spacing: 6) {
                    Spacer()
                    Image(systemName: activeTab == .open ? "checkmark.seal" : "tray")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(AearTheme.cerulean.opacity(0.65))
                    Text(activeTab == .open ? "待办已全部清空" : "还没有已完成的待办")
                        .font(AearFont.callout)
                        .foregroundStyle(Color.primary.opacity(0.55))
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(visibleTodos.enumerated()), id: \.element.id) { index, item in
                            compactTodoRow(item)
                            if index < visibleTodos.count - 1 {
                                Divider().opacity(0.22).padding(.leading, 30)
                            }
                        }
                    }
                    .padding(.top, 2)
                    .padding(.bottom, 12)
                }
                .mask(
                    VStack(spacing: 0) {
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: 16)
                    }
                )
            }

            // Pinned bottom bar for instant 1-click switching between Open & Completed
            Divider().opacity(0.28)

            HStack(spacing: 6) {
                footerTabButton(title: "待办", count: openTodos.count, tab: .open)
                footerTabButton(title: "已完成", count: doneTodos.count, tab: .done)
                Spacer()
                if activeTab == .done && !doneTodos.isEmpty {
                    Text("点圆圈可恢复")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.primary.opacity(0.42))
                } else if activeTab == .open && !openTodos.isEmpty {
                    Text("点击待办看对话总结")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.primary.opacity(0.42))
                }
            }
            .padding(.top, 2)
        }
    }

    private var windowControls: some View {
        HStack(spacing: 6) {
            Button {
                transcript.setFloatingTodoPinned(!transcript.isFloatingTodoPinned)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: transcript.isFloatingTodoPinned ? "pin.fill" : "pin")
                        .font(.system(size: 10, weight: .semibold))
                    Text(transcript.isFloatingTodoPinned ? "已固定" : "固定")
                        .font(AearFont.metaMedium)
                }
                .foregroundStyle(transcript.isFloatingTodoPinned ? Color.white : Color.primary.opacity(0.82))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    transcript.isFloatingTodoPinned ? AearTheme.cerulean : Color.primary.opacity(0.08),
                    in: Capsule()
                )
                .overlay(
                    Capsule().strokeBorder(
                        transcript.isFloatingTodoPinned ? Color.clear : Color.primary.opacity(0.12),
                        lineWidth: 0.8
                    )
                )
            }
            .buttonStyle(.plain)
            .help(transcript.isFloatingTodoPinned ? "点击切回顶部 Hover 自动收起模式" : "点击固定显示在桌面（支持拖动位置）")

            Button {
                transcript.setFloatingTodoVisible(false)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "eye.slash")
                        .font(.system(size: 10, weight: .semibold))
                    Text("隐藏")
                        .font(AearFont.metaMedium)
                }
                .foregroundStyle(Color.primary.opacity(0.82))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.08), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .help("彻底隐藏桌面悬浮待办（可随时从菜单栏或待办清单重新开启）")
        }
    }

    private func detailCard(item: TodoEntry, summary: ConversationSummaryRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // Back bar
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        selectedTodoID = nil
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text("返回待办")
                            .font(AearFont.calloutMedium)
                    }
                    .foregroundStyle(AearTheme.cerulean)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(AearTheme.ceruleanSoft, in: Capsule())
                }
                .buttonStyle(.plain)

                Spacer()

                windowControls
            }

            // Current todo highlight
            HStack(alignment: .top, spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        transcript.toggleTodo(item)
                    }
                } label: {
                    Image(systemName: item.isDone ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 15))
                        .foregroundStyle(item.isDone ? AearTheme.cerulean : Color.primary.opacity(0.45))
                        .padding(.top, 1)
                }
                .buttonStyle(.plain)

                Text(item.task)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(item.isDone ? Color.primary.opacity(0.45) : Color.primary)
                    .strikethrough(item.isDone, color: Color.primary.opacity(0.55))
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 4)

                Button {
                    transcript.playTodoAudio(item)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 8))
                        Text(DayTime.clockString(forMS: item.timeMS))
                            .font(.system(size: 10.5, design: .monospaced))
                    }
                    .foregroundStyle(AearTheme.cerulean)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(AearTheme.ceruleanSoft, in: Capsule())
                }
                .buttonStyle(.plain)
                .help("回听原话")
            }
            .padding(10)
            .background(AearTheme.ceruleanSoft.opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            // Scrollable conversation summary & key points
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(AearTheme.cerulean)
                            Text(summary.title)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text("\(TranscriptController.shortDayLabel(for: summary.day)) · \(shortClock(summary.conversationStartMS)) – \(shortClock(summary.conversationEndMS))")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.primary.opacity(0.5))
                            .monospacedDigit()
                    }

                    if !summary.summary.isEmpty {
                        Text(summary.summary)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color.primary.opacity(0.88))
                            .lineSpacing(3.5)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }

                    if !summary.keyPoints.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("核心要点")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Color.primary.opacity(0.55))
                            ForEach(summary.keyPoints, id: \.self) { point in
                                HStack(alignment: .top, spacing: 6) {
                                    Text("·")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(AearTheme.cerulean)
                                    Text(point)
                                        .font(.system(size: 12))
                                        .foregroundStyle(Color.primary.opacity(0.82))
                                        .lineSpacing(2.5)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
                .padding(.bottom, 8)
            }
        }
    }

    private func shortClock(_ ms: Int64) -> String {
        String(DayTime.clockString(forMS: ms).prefix(5))
    }

    private func compactTodoRow(_ item: TodoEntry) -> some View {
        let rowHovered = hoveredItemID == item.id
        return HStack(alignment: .top, spacing: 9) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    transcript.toggleTodo(item)
                }
            } label: {
                Image(systemName: item.isDone ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(item.isDone ? AearTheme.cerulean : Color.primary.opacity(0.35))
                    .padding(.top, 1)
            }
            .buttonStyle(.plain)

            Button {
                guard item.isAI, transcript.summary(for: item) != nil else { return }
                withAnimation(.easeInOut(duration: 0.16)) {
                    selectedTodoID = item.id
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.task)
                        .font(.system(size: 13, weight: item.isDone ? .regular : .medium))
                        .foregroundStyle(item.isDone ? Color.primary.opacity(0.42) : Color.primary)
                        .strikethrough(item.isDone, color: Color.primary.opacity(0.55))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)

                    if let subtitle = compactSubtitle(for: item) {
                        HStack(spacing: 3) {
                            Text(subtitle)
                                .font(.system(size: 11))
                                .foregroundStyle(Color.primary.opacity(item.isDone ? 0.32 : 0.52))
                                .lineLimit(1)
                            if item.isAI && rowHovered {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(AearTheme.cerulean.opacity(0.8))
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(item.isAI ? "点击查看所属对话的完整总结与要点" : "")

            Spacer(minLength: 4)

            if rowHovered {
                HStack(spacing: 4) {
                    if item.isAI {
                        Button {
                            transcript.playTodoAudio(item)
                        } label: {
                            Image(systemName: "play.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(AearTheme.cerulean)
                                .frame(width: 22, height: 22)
                                .background(AearTheme.ceruleanSoft, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("回听原话（\(DayTime.clockString(forMS: item.timeMS))）")
                    }

                    Button {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            transcript.deleteTodo(item)
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color.primary.opacity(0.65))
                            .frame(width: 22, height: 22)
                            .background(Color.primary.opacity(0.08), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("移除这条不需要的待办")
                }
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 8)
        .background(
            rowHovered ? Color.primary.opacity(0.05) : Color.clear,
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) {
                hoveredItemID = hovering ? item.id : (hoveredItemID == item.id ? nil : hoveredItemID)
            }
        }
    }

    private func footerTabButton(title: String, count: Int, tab: Tab) -> some View {
        let selected = activeTab == tab
        return Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                activeTab = tab
            }
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                Text("\(count)")
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        selected ? Color.white.opacity(0.22) : Color.primary.opacity(0.08),
                        in: Capsule()
                    )
            }
            .foregroundStyle(selected ? Color.white : Color.primary.opacity(0.72))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                selected ? AearTheme.cerulean : Color.primary.opacity(0.06),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
    }

    private func compactSubtitle(for item: TodoEntry) -> String? {
        var parts: [String] = []
        if !item.owner.isEmpty && item.owner != "待定" {
            parts.append(item.owner)
        }
        if let title = item.sourceTitle, !title.isEmpty {
            parts.append(title)
        }
        if parts.isEmpty { return nil }
        return parts.joined(separator: " · ")
    }

    private func submitQuickTodo() {
        let trimmed = newTask.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        transcript.addManualTodo(trimmed)
        newTask = ""
    }
}
