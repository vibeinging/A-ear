import AearCore
import AppKit
import SwiftUI

/// Borderless NSPanel subclass that can still become key window so Chinese IME & keyboard
/// shortcuts work seamlessly without any ugly double macOS window chrome.
private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Spotlight / Raycast-style floating quick-note bar (`⌥⌘N`) for instant text capture
/// straight into today's timeline and Agent Skill memory.
@MainActor
final class QuickNotePanelController: NSObject, NSWindowDelegate {
    private var panel: KeyablePanel?
    private let onSave: (String) -> Void

    init(onSave: @escaping (String) -> Void) {
        self.onSave = onSave
    }

    func toggle() {
        if let panel, panel.isVisible {
            close()
        } else {
            show()
        }
    }

    func close() {
        panel?.orderOut(nil)
    }

    func show() {
        let host = NSHostingController(rootView: QuickNoteContentView(
            onSubmit: { [weak self] text in
                self?.onSave(text)
                self?.close()
            },
            onCancel: { [weak self] in
                self?.close()
            }
        ))
        host.view.wantsLayer = true
        host.view.layer?.backgroundColor = NSColor.clear.cgColor

        let p: KeyablePanel
        if let existing = panel {
            existing.contentViewController = host
            p = existing
        } else {
            p = KeyablePanel(
                contentRect: NSRect(x: 0, y: 0, width: 580, height: 164),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isMovableByWindowBackground = true
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = true
            p.hidesOnDeactivate = false
            p.delegate = self
            p.contentViewController = host
            panel = p
        }

        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            let x = visible.midX - p.frame.width / 2
            let y = visible.maxY - p.frame.height - 140
            p.setFrameOrigin(NSPoint(x: x, y: y))
        }

        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
    }

    /// Dismiss smoothly when clicking outside the floating bar (just like Spotlight).
    func windowDidResignKey(_ notification: Notification) {
        close()
    }
}

private struct QuickNoteContentView: View {
    let onSubmit: (String) -> Void
    let onCancel: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var text = ""
    @State private var pastedFeedback = false
    @FocusState private var isFocused: Bool

    private var canSubmit: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            // Main seamless Spotlight-style input area
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(AearTheme.cerulean.opacity(scheme == .dark ? 0.22 : 0.14))
                        .frame(width: 34, height: 34)
                    Image(systemName: "sparkles")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(AearTheme.cerulean)
                }
                .padding(.top, 2)

                ZStack(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("记下此刻的想法、会议结论或待办…")
                            .font(.system(size: 16, weight: .regular))
                            .foregroundStyle(.tertiary)
                            .padding(.top, 6)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                    TextEditor(text: $text)
                        .font(.system(size: 16, weight: .regular))
                        .lineSpacing(4)
                        .scrollContentBackground(.hidden)
                        .focused($isFocused)
                        .padding(.top, 2)
                        .frame(height: 82)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 10)

            Divider()
                .opacity(scheme == .dark ? 0.25 : 0.35)
                .padding(.horizontal, 14)

            // Compact bottom action bar
            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(AearTheme.cerulean)
                        .frame(width: 6, height: 6)
                    Text("\(DayTime.clockString(forMS: DayTime.nowMS()).prefix(5)) · 写入今天时间轴与 Agent 记忆")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    if let clip = NSPasteboard.general.string(forType: .string), !clip.isEmpty {
                        text = text.isEmpty ? clip : (text + "\n" + clip)
                        pastedFeedback = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                            pastedFeedback = false
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: pastedFeedback ? "checkmark" : "doc.on.clipboard")
                            .font(.system(size: 11, weight: .medium))
                        Text(pastedFeedback ? "已填入" : "剪贴板")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(pastedFeedback ? AearTheme.cerulean : .secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("将剪贴板内容填入输入框")

                Button {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    onSubmit(trimmed)
                } label: {
                    HStack(spacing: 5) {
                        Text("保存")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text("⌘↵")
                            .font(.system(size: 10.5, weight: .medium, design: .rounded))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.white.opacity(0.22), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    .foregroundStyle(canSubmit ? Color.white : Color.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(
                        canSubmit ? AnyShapeStyle(AearTheme.cerulean) : AnyShapeStyle(Color.primary.opacity(0.08)),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canSubmit)

                // Hidden Esc shortcut for instant dismissal
                Button("") { onCancel() }
                    .keyboardShortcut(.escape, modifiers: [])
                    .frame(width: 0, height: 0)
                    .opacity(0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .frame(width: 580, height: 164)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.ultraThickMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(scheme == .dark ? 0.22 : 0.65),
                            Color.primary.opacity(scheme == .dark ? 0.12 : 0.08),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                isFocused = true
            }
        }
    }
}
