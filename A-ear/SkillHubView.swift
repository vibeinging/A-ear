import AearCore
import AppKit
import SwiftUI

/// Dedicated Agent Skill hub: explains where A-ear writes daily transcripts, lets users
/// edit `SKILL.md` directly, and install/export the `a-ear` Skill in one click.
struct SkillHubView: View {
    @ObservedObject var recorder: RecorderController
    @ObservedObject var transcript: TranscriptController

    @State private var draftSkill = ""
    @State private var copiedSkill = false
    @State private var savedFeedback = false
    @State private var showAdvancedPaths = false

    private var hasUnsavedChanges: Bool {
        draftSkill != recorder.activeSkillMarkdown
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header

                GlassCard(cornerRadius: 16, padding: 20) {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("一键对接外部 Agent")
                                    .font(AearFont.cardTitle)
                                Text("导出标准 Skill（含 SKILL.md 与纯 Python 只读查询脚本），让 Antigravity、Claude Code、Codex、ZCode 等直接读取和总结你的录音。")
                                    .font(AearFont.callout)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }

                        HStack(spacing: 10) {
                            Button {
                                commitDraftIfNeeded()
                                recorder.installSkillToDefaultLocation()
                            } label: {
                                Label("安装到 ~/.agents/skills/a-ear", systemImage: "arrow.down.circle.fill")
                                    .font(AearFont.calloutMedium)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 15)
                                    .padding(.vertical, 9)
                                    .background(AearTheme.cerulean, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            }
                            .buttonStyle(.plain)

                            Button {
                                commitDraftIfNeeded()
                                recorder.exportSkillToFolder()
                            } label: {
                                Label("导出到文件夹…", systemImage: "folder.badge.plus")
                                    .font(AearFont.calloutMedium)
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 9)
                                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(AearTheme.glassBorder, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }

                        if let message = recorder.skillStatusMessage {
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(AearTheme.cerulean)
                                Text(message)
                                    .font(AearFont.callout)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }

                        Divider().opacity(0.45)

                        HStack(spacing: 8) {
                            Image(systemName: "lock.shield")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            let days = max(transcript.syncedDaysCount, transcript.daySummaries.filter { $0.sentenceCount > 0 }.count)
                            Text("已自动同步 \(days) 天转写（含实时内容）· 外部 Agent 仅限只读访问")
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("打开转写目录") {
                                recorder.revealTranscriptsDirectory()
                            }
                            .font(AearFont.metaMedium)
                            .buttonStyle(.plain)
                            .foregroundStyle(AearTheme.cerulean)
                        }

                        DisclosureGroup("查看数据路径（高级）", isExpanded: $showAdvancedPaths) {
                            VStack(alignment: .leading, spacing: 8) {
                                infoRow("每日转写目录", StorageLayout.transcriptsDirectory.path)
                                infoRow("SQLite 索引", StorageLayout.databaseURL.path)
                                infoRow("实时转写快照", StorageLayout.liveTranscriptURL.path)
                                infoRow("当前录音位置", recorder.currentStoragePath)
                            }
                            .padding(.top, 6)
                        }
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                    }
                }

                GlassCard(cornerRadius: 16, padding: 20) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 8) {
                            Text("SKILL.md（可直接编辑）")
                                .font(AearFont.cardTitle)
                            if recorder.hasCustomSkillMarkdown {
                                Text("已自定义")
                                    .font(AearFont.metaMedium)
                                    .foregroundStyle(AearTheme.cerulean)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(AearTheme.ceruleanSoft, in: Capsule())
                            }
                            Spacer()

                            if hasUnsavedChanges {
                                Button {
                                    saveDraft()
                                } label: {
                                    Text("保存修改")
                                        .font(AearFont.metaMedium)
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(AearTheme.cerulean, in: Capsule())
                                }
                                .buttonStyle(.plain)
                            } else if savedFeedback {
                                Text("已保存")
                                    .font(AearFont.metaMedium)
                                    .foregroundStyle(AearTheme.cerulean)
                            }

                            if recorder.hasCustomSkillMarkdown || hasUnsavedChanges {
                                Button {
                                    recorder.resetSkillMarkdownToDefault()
                                    draftSkill = recorder.activeSkillMarkdown
                                } label: {
                                    Text("恢复默认")
                                        .font(AearFont.metaMedium)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(.thinMaterial, in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }

                            Button {
                                copy(draftSkill)
                                copiedSkill = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { copiedSkill = false }
                            } label: {
                                Label(copiedSkill ? "已复制" : "复制", systemImage: copiedSkill ? "checkmark" : "doc.on.doc")
                                    .font(AearFont.metaMedium)
                                    .foregroundStyle(AearTheme.cerulean)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .background(AearTheme.ceruleanSoft, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        Text("可以直接按你的习惯修改总结风格、输出格式或额外指令；点击上方「安装」或「导出」时会自动写入修改后的内容。")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)

                        TextEditor(text: $draftSkill)
                            .font(AearFont.mono)
                            .scrollContentBackground(.hidden)
                            .padding(10)
                            .frame(minHeight: 320, maxHeight: 420)
                            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(hasUnsavedChanges ? AearTheme.cerulean.opacity(0.45) : AearTheme.glassBorder, lineWidth: 1)
                            )
                    }
                }
            }
            .padding(28)
        }
        .onAppear {
            if draftSkill.isEmpty {
                draftSkill = recorder.activeSkillMarkdown
            }
        }
        .onChange(of: recorder.settings.storageLocation) { _, _ in
            if !recorder.hasCustomSkillMarkdown {
                draftSkill = recorder.activeSkillMarkdown
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Agent Skill")
                .font(AearFont.pageTitle)
            Text("A-ear 专注把录音与离线转写结构化落盘；可自由编辑 Skill 提示词，装好后任意外部 Agent 都能直接读取并总结。")
                .font(AearFont.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(AearFont.callout)
                .foregroundStyle(.secondary)
                .frame(width: 110, alignment: .leading)
            Text(value)
                .font(AearFont.mono)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
    }

    private func statBadge(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(AearFont.meta)
                .foregroundStyle(.secondary)
            Text(value)
                .font(AearFont.bodySemibold)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func saveDraft() {
        recorder.saveCustomSkillMarkdown(draftSkill)
        savedFeedback = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { savedFeedback = false }
    }

    private func commitDraftIfNeeded() {
        if hasUnsavedChanges {
            recorder.saveCustomSkillMarkdown(draftSkill)
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
