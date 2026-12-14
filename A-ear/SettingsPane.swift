import AearAudio
import AearCore
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Grouped Liquid Glass settings workspace with generous readable typography,
/// in-app input device selector + live mic level meter, storage settings, and speaker voiceprint management.
struct SettingsPane: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var controller: RecorderController
    @ObservedObject var transcript: TranscriptController
    @ObservedObject var updater: AppUpdateController

    @State private var newSpeakerName = ""
    @State private var showEvents = false
    @State private var enrollingSpeaker: SpeakerRecord?
    @State private var onlineAPIKey = ""
    @State private var apiKeySaved = false
    @State private var llmAPIKey = ""
    @State private var llmKeySaved = false
    @State private var copiedPairingCode = false
    @State private var showFullPairingCode = false
    @State private var showPairingQR = false
    @State private var showMultiDeviceSync = false
    @State private var selectedTab: SettingsTab = .recording

    private enum SettingsTab: String, CaseIterable, Identifiable {
        case recording
        case intelligence
        case storage
        case advanced

        var id: String { rawValue }

        var title: String {
            switch self {
            case .recording: return "录音与通话"
            case .intelligence: return "AI 与声纹"
            case .storage: return "存储与更新"
            case .advanced: return "高级扩展"
            }
        }

        var symbol: String {
            switch self {
            case .recording: return "mic.fill"
            case .intelligence: return "sparkles"
            case .storage: return "externaldrive.fill"
            case .advanced: return "puzzlepiece.extension"
            }
        }
    }

    private enum RetentionChoice: Hashable {
        case days(Int?)
        case custom
    }

    var body: some View {
        VStack(spacing: 0) {
            // Fixed clean header + segmented tab bar
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("设置")
                            .font(AearFont.pageTitle)
                        Text("所有配置即时生效，数据默认仅保存在你的本机设备。")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        openWindow(id: AearApp.onboardingWindowID)
                    } label: {
                        Label("新手引导", systemImage: "sparkles")
                            .font(AearFont.metaMedium)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }

                HStack(spacing: 6) {
                    ForEach(SettingsTab.allCases) { tab in
                        let active = selectedTab == tab
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                selectedTab = tab
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: tab.symbol)
                                    .font(.system(size: 12, weight: .semibold))
                                Text(tab.title)
                                    .font(.system(size: 13, weight: active ? .semibold : .medium))
                                if tab == .storage, updater.availableRelease != nil {
                                    Circle()
                                        .fill(active ? Color.white : AearTheme.cerulean)
                                        .frame(width: 6, height: 6)
                                }
                            }
                            .foregroundStyle(active ? Color.white : Color.primary.opacity(0.78))
                            .padding(.horizontal, 13)
                            .padding(.vertical, 7)
                            .background(
                                active ? AnyShapeStyle(AearTheme.cerulean) : AnyShapeStyle(Color.primary.opacity(0.055)),
                                in: Capsule()
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 34)
            .padding(.bottom, 14)

            Divider().opacity(0.35)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch selectedTab {
                    case .recording:
                        recordingCard
                    case .intelligence:
                        aiModelCard
                        speakersCard
                    case .storage:
                        softwareUpdateCard
                        storageCard
                        retentionAndTranscriptionCard
                    case .advanced:
                        SkillHubContent(recorder: controller, transcript: transcript)
                        multiDeviceSyncSection
                        eventsCard
                    }
                }
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 28)
                .padding(.vertical, 22)
            }
        }
        .tint(AearTheme.cerulean)
        .task {
            controller.refreshInputDevices()
            transcript.refreshVoiceprintModelStatus()
            transcript.loadSpeakers()
            if updater.pendingOpenUpdateTab {
                selectedTab = .storage
                updater.pendingOpenUpdateTab = false
            }
            let (loadedOnline, loadedLLM) = await Task.detached(priority: .utility) {
                (
                    KeychainSecret.load(account: OnlineDiarizer.keychainAccount) ?? "",
                    KeychainSecret.load(account: LLMClient.keychainAccount) ?? ""
                )
            }.value
            if onlineAPIKey.isEmpty { onlineAPIKey = loadedOnline }
            if llmAPIKey.isEmpty { llmAPIKey = loadedLLM }
        }
        .onChange(of: updater.pendingOpenUpdateTab) { _, shouldOpen in
            if shouldOpen {
                selectedTab = .storage
                updater.pendingOpenUpdateTab = false
            }
        }
        .sheet(item: $enrollingSpeaker) { speaker in
            VoiceEnrollmentSheet(speaker: speaker, recorder: controller, transcript: transcript)
        }
    }

    // MARK: - Recording & Input Device Card

    private var aiModelCard: some View {
        GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    cardTitle("AI 大模型（融合纠错与纪要）", symbol: "sparkles")
                    Spacer()
                    if controller.settings.llm.enabled {
                        let ready = controller.settings.llm.isReady(apiKey: llmAPIKey)
                        Text(ready ? (controller.settings.llm.preset == .ollama ? "本机离线模式" : "已配置") : "待填 Key")
                            .font(AearFont.meta)
                            .foregroundStyle(ready ? AearTheme.cerulean : .orange)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background((ready ? AearTheme.cerulean : Color.orange).opacity(0.14), in: Capsule())
                    }
                }

                Toggle("启用 App 内置 AI 大模型", isOn: setting(\.llm.enabled))
                    .font(AearFont.body)
                    .toggleStyle(.switch)

                Text("使用你自己的 API Key（或本机 Ollama），在电脑通话挂断或日常对话结束后自动整理纪要、提取可回听待办，并支持同音错字智能纠错。")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)

                if controller.settings.llm.enabled {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("服务预设")
                                .font(AearFont.body)
                            Spacer()
                            Picker("", selection: llmPresetBinding) {
                                ForEach(LLMPreset.allCases, id: \.self) { preset in
                                    Text(preset.label).tag(preset)
                                }
                            }
                            .labelsHidden()
                            .controlSize(.large)
                            .frame(width: 220)
                        }

                        HStack(spacing: 10) {
                            Text("Base URL")
                                .font(AearFont.callout)
                                .frame(width: 82, alignment: .leading)
                            TextField(controller.settings.llm.preset.defaultBaseURL, text: setting(\.llm.baseURL))
                                .textFieldStyle(.roundedBorder)
                                .font(AearFont.mono)
                        }

                        HStack(spacing: 10) {
                            Text("模型名称")
                                .font(AearFont.callout)
                                .frame(width: 82, alignment: .leading)
                            TextField(controller.settings.llm.preset.defaultModel, text: setting(\.llm.model))
                                .textFieldStyle(.roundedBorder)
                                .font(AearFont.mono)
                        }

                        if controller.settings.llm.requiresAPIKey {
                            HStack(spacing: 10) {
                                Text("API Key")
                                    .font(AearFont.callout)
                                    .frame(width: 82, alignment: .leading)
                                SecureField("仅保存在系统钥匙串中…", text: $llmAPIKey)
                                    .textFieldStyle(.roundedBorder)
                                    .font(AearFont.mono)

                                Button(llmKeySaved ? "已保存" : "保存 Key") {
                                    let trimmed = llmAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
                                    Task.detached(priority: .utility) {
                                        if trimmed.isEmpty {
                                            KeychainSecret.delete(account: LLMClient.keychainAccount)
                                        } else {
                                            KeychainSecret.save(trimmed, account: LLMClient.keychainAccount)
                                        }
                                        await MainActor.run {
                                            transcript.refreshLLMReadiness()
                                        }
                                    }
                                    llmKeySaved = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { llmKeySaved = false }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(AearTheme.cerulean)
                            }
                        } else {
                            Text("当前为本机 Ollama 模式，无需 API Key；请确保本地 `ollama serve` 已启动。")
                                .font(AearFont.meta)
                                .foregroundStyle(AearTheme.cerulean)
                        }

                        HStack(spacing: 10) {
                            Button {
                                let trimmed = llmAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !trimmed.isEmpty {
                                    Task.detached(priority: .utility) {
                                        KeychainSecret.save(trimmed, account: LLMClient.keychainAccount)
                                        await MainActor.run {
                                            transcript.refreshLLMReadiness()
                                        }
                                    }
                                }
                                transcript.testLLMConnection(settings: controller.settings.llm, apiKey: trimmed)
                            } label: {
                                HStack(spacing: 6) {
                                    if transcript.isTestingLLM { ProgressView().controlSize(.small) }
                                    Text(transcript.isTestingLLM ? "测试中…" : "测试连接")
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(transcript.isTestingLLM)

                            if let result = transcript.llmTestResult {
                                Label(result.message, systemImage: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .font(AearFont.meta)
                                    .foregroundStyle(result.ok ? Color(red: 0.16, green: 0.68, blue: 0.56) : .orange)
                                    .lineLimit(2)
                            }
                            Spacer()
                        }

                        Divider().opacity(0.4)

                        Toggle("多设备重叠录音转写后自动 AI 融合纠错", isOn: setting(\.llm.autoOptimizeOverlaps))
                            .font(AearFont.callout)
                            .toggleStyle(.switch)

                        VStack(alignment: .leading, spacing: 3) {
                            Toggle("情景结束后自动生成 AI 纪要与待办", isOn: setting(\.llm.autoSummarizeConversations))
                                .font(AearFont.callout)
                                .toggleStyle(.switch)
                            Text("通话挂断、日历会议结束或对话安静 5 分钟后自动总结 1 次，自动过滤零碎闲聊，不重复消耗 Token。")
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(14)
                    .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
    }

    private var llmPresetBinding: Binding<LLMPreset> {
        Binding(
            get: { controller.settings.llm.preset },
            set: { newPreset in
                controller.updateSettings { $0.llm.applyPreset(newPreset) }
            }
        )
    }

    private var multiDeviceSyncSection: some View {
        GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 12) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { showMultiDeviceSync.toggle() }
                } label: {
                    HStack(spacing: 10) {
                        cardTitle("多端协同（iPhone / Apple Watch，可选）", symbol: "iphone.and.arrow.forward")
                        Spacer()
                        if controller.settings.lanSyncEnabled {
                            Text("已开启 · 指纹 \(controller.lanFingerprint)")
                                .font(AearFont.meta)
                                .foregroundStyle(Color(red: 0.16, green: 0.68, blue: 0.56))
                        }
                        Image(systemName: showMultiDeviceSync ? "chevron.up" : "chevron.down")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showMultiDeviceSync {
                    Divider().opacity(0.45)
                    lanSyncBody
                }
            }
        }
    }

    private var lanSyncBody: some View {
        VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Text("局域网互传加密")
                        .font(AearFont.bodyMedium)
                    Spacer()
                    if controller.settings.lanSyncEnabled {
                        HStack(spacing: 5) {
                            Image(systemName: "checkmark.shield.fill")
                                .font(.system(size: 11))
                            Text("TLS-PSK 双向加密 · 指纹 \(controller.lanFingerprint)")
                                .font(AearFont.meta)
                        }
                        .foregroundStyle(Color(red: 0.16, green: 0.68, blue: 0.56))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color(red: 0.16, green: 0.68, blue: 0.56).opacity(0.14), in: Capsule())
                    }
                }

                Toggle("允许已配对的 iPhone / Watch 通过局域网把录音交给本机处理", isOn: setting(\.lanSyncEnabled))
                    .font(AearFont.body)
                    .toggleStyle(.switch)

                Text("全程纯局域网直连不上云：采用 256 位预共享密钥 TLS-PSK 双向认证加密 + HMAC 防重放校验 + 音频格式魔数校验，且广播仅暴露匿名指纹，不泄露电脑名称。")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)

                if controller.settings.lanSyncEnabled {
                    HStack(spacing: 10) {
                        Text(showFullPairingCode
                             ? controller.lanPairingCode
                             : "AEAR-••••-••••-••••-••••-••••-••••-••••-\(controller.lanPairingCode.suffix(4))")
                            .font(AearFont.mono)
                            .textSelection(.enabled)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                        Button(showPairingQR ? "收起二维码" : "扫码配对") {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                showPairingQR.toggle()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AearTheme.cerulean)

                        Button(showFullPairingCode ? "隐藏" : "显示") {
                            showFullPairingCode.toggle()
                        }
                        .buttonStyle(.bordered)

                        Button(copiedPairingCode ? "已复制" : "复制") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(controller.lanPairingCode, forType: .string)
                            copiedPairingCode = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                copiedPairingCode = false
                            }
                        }
                        .buttonStyle(.bordered)

                        Button("重新生成") {
                            controller.regenerateLanPairingCode()
                        }
                        .buttonStyle(.bordered)
                    }

                    if showPairingQR, let qrImage = Self.makeQRCodeImage(LanSecurity.pairingURI(for: controller.lanPairingCode)) {
                        HStack(spacing: 16) {
                            Image(nsImage: qrImage)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 148, height: 148)
                                .padding(10)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                            VStack(alignment: .leading, spacing: 6) {
                                Text("用 iPhone A-ear 扫码即可完成安全配对")
                                    .font(AearFont.calloutMedium)
                                Text("打开 iPhone 端「设备与同步 → 扫码配对」，对准左侧二维码。配对码仅保存在两台设备的系统钥匙串中，不经过任何云端。")
                                    .font(AearFont.meta)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.top, 4)
                    }
                }

                Divider().opacity(0.45)

                Toggle("同时开启 iCloud 临时邮局（外出跨网络时自动接力）", isOn: setting(\.iCloudInboxEnabled))
                    .font(AearFont.body)
                    .toggleStyle(.switch)

                Text(ICloudInbox.isAvailable
                     ? "外出不在同 Wi-Fi 时，iPhone 将录音投递到你个人 iCloud Drive 临时收件箱；Mac 自动拉取转写并立即删除云端临时文件，不占 iCloud 空间。"
                     : "未检测到本机 iCloud Drive，外出录音将在回家连上同一 Wi-Fi 后通过局域网自动补传。")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
        }
    }

    private static func makeQRCodeImage(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }

    private var recordingCard: some View {
        GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 16) {
                cardTitle("录音与收音设备", symbol: "mic.fill")

                VStack(alignment: .leading, spacing: 8) {
                    Text("录音模式")
                        .font(AearFont.bodyMedium)
                    HStack(spacing: 10) {
                        ForEach(RecordingMode.allCases, id: \.self) { mode in
                            let selected = controller.settings.recordingMode == mode
                            Button {
                                controller.setRecordingMode(mode)
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack(spacing: 6) {
                                        Image(systemName: mode == .continuous ? "waveform" : "phone.badge.waveform")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(selected ? AearTheme.cerulean : .secondary)
                                        Text(mode.displayName)
                                            .font(AearFont.calloutMedium)
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        if selected {
                                            Image(systemName: "checkmark.circle.fill")
                                                .font(.system(size: 13))
                                                .foregroundStyle(AearTheme.cerulean)
                                        }
                                    }
                                    Text(mode.subtitle)
                                        .font(AearFont.meta)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, minHeight: 84, alignment: .topLeading)
                                .background(
                                    selected ? AearTheme.ceruleanSoft.opacity(0.65) : Color.primary.opacity(0.035),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(selected ? AearTheme.cerulean : AearTheme.glassBorder, lineWidth: selected ? 1.4 : 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Divider().opacity(0.45)

                Toggle("登录 Mac 时自动启动 A-ear", isOn: setting(\.startAtLogin))
                    .font(AearFont.body)
                    .toggleStyle(.switch)

                Toggle(controller.settings.recordingMode == .meetingsOnly ? "启动后自动进入通话监听状态" : "启动后自动开始录音", isOn: setting(\.startRecordingAtLaunch))
                    .font(AearFont.body)
                    .toggleStyle(.switch)

                Divider().opacity(0.45)

                VStack(alignment: .leading, spacing: 10) {
                    if controller.settings.recordingMode == .meetingsOnly {
                        Text("当前为「仅通话/开会时自动录」模式，全天候按需自动触发，无需设置定时排班。")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    } else {
                        Toggle("定时自动开启 / 暂停录音", isOn: Binding(
                            get: { controller.settings.recordingSchedule.enabled },
                            set: { val in
                                controller.updateSettings { $0.recordingSchedule.enabled = val }
                            }
                        ))
                        .font(AearFont.body)
                        .toggleStyle(.switch)

                        if controller.settings.recordingSchedule.enabled {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 8) {
                                    Text("生效日期")
                                        .font(AearFont.meta)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button("工作日") {
                                        controller.updateSettings { $0.recordingSchedule.weekdays = RecordingSchedule.workdays }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    Button("每天") {
                                        controller.updateSettings { $0.recordingSchedule.weekdays = RecordingSchedule.everyDay }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }

                                HStack(spacing: 6) {
                                    ForEach([(2, "一"), (3, "二"), (4, "三"), (5, "四"), (6, "五"), (7, "六"), (1, "日")], id: \.0) { dayNum, label in
                                        let selected = controller.settings.recordingSchedule.weekdays.contains(dayNum)
                                        Button {
                                            controller.updateSettings { settings in
                                                if settings.recordingSchedule.weekdays.contains(dayNum) {
                                                    if settings.recordingSchedule.weekdays.count > 1 {
                                                        settings.recordingSchedule.weekdays.remove(dayNum)
                                                    }
                                                } else {
                                                    settings.recordingSchedule.weekdays.insert(dayNum)
                                                }
                                            }
                                        } label: {
                                            Text(label)
                                                .font(.system(size: 12.5, weight: .semibold))
                                                .foregroundStyle(selected ? Color.white : Color.primary)
                                                .frame(width: 32, height: 28)
                                                .background(
                                                    selected ? AnyShapeStyle(AearTheme.cerulean) : AnyShapeStyle(Color.primary.opacity(0.07)),
                                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                )
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    Spacer()
                                }

                                HStack(spacing: 12) {
                                    HStack(spacing: 6) {
                                        Text("开始")
                                            .font(AearFont.meta)
                                            .foregroundStyle(.secondary)
                                        DatePicker("", selection: scheduleTimeBinding(\.startMinutes), displayedComponents: .hourAndMinute)
                                            .labelsHidden()
                                            .datePickerStyle(.compact)
                                            .frame(width: 86)
                                    }
                                    Text("至")
                                        .font(AearFont.meta)
                                        .foregroundStyle(.secondary)
                                    HStack(spacing: 6) {
                                        Text("结束")
                                            .font(AearFont.meta)
                                            .foregroundStyle(.secondary)
                                        DatePicker("", selection: scheduleTimeBinding(\.endMinutes), displayedComponents: .hourAndMinute)
                                            .labelsHidden()
                                            .datePickerStyle(.compact)
                                            .frame(width: 86)
                                    }
                                    Spacer()
                                    Text(controller.settings.recordingSchedule.summaryText)
                                        .font(AearFont.meta)
                                        .foregroundStyle(AearTheme.cerulean)
                                }

                                Text("到点自动开录、结束自动暂停；非计划时段你仍可随时手动开启，本轮不会被强行打断。")
                                    .font(AearFont.meta)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(12)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        } else {
                            Text("关闭时将全天持续录音；开启后可设为「工作日 09:00 – 20:00」等定时段。")
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                        }

                        Divider().opacity(0.35)

                        Toggle("锁屏且环境安静 2 分钟后自动暂停录音（解锁即恢复）", isOn: setting(\.pauseOnScreenLock))
                            .font(AearFont.body)
                            .toggleStyle(.switch)
                        Text("离开工位锁屏后省电并避免空录；若锁屏时你仍在桌边当面交谈或正在通话中，不会中断录音。")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider().opacity(0.45)

                HotkeyRecorderRow(controller: controller)

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("收音设备")
                                .font(AearFont.body)
                            Text("可独立指定麦克风（如外接领夹麦/USB 麦），不改电脑系统默认")
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        InputDeviceMenu(controller: controller) {
                            HStack(spacing: 8) {
                                Image(systemName: "mic.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(AearTheme.cerulean)
                                Text(controller.selectedInputLabel)
                                    .font(AearFont.calloutMedium)
                                    .lineLimit(1)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(AearTheme.glassBorder, lineWidth: 1))
                        }
                    }

                    if controller.isUsingFallbackInput {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text("已选设备「\(controller.settings.inputDeviceName ?? "指定麦克风")」当前未连接，正临时使用「\(controller.deviceName)」，重新连上后自动切回。")
                                .font(AearFont.meta)
                                .foregroundStyle(.orange)
                        }
                    }

                    // Real-time input level test bar isolated into its own leaf view.
                    SettingsInputMeterSection(
                        meter: controller.meter,
                        isRecording: controller.status == .recording,
                        deviceName: controller.deviceName
                    )

                    Divider().opacity(0.45)

                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("同时录制电脑系统声音（双轨分声道）")
                                .font(AearFont.body)
                            Text("戴耳机开会也能录到对方声音。左声道录麦克风（自动标「我」）、右声道录系统音（自动标「对方」），双方同时说话不串音。")
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Picker("", selection: Binding(
                            get: { controller.settings.systemAudioMode },
                            set: { controller.setSystemAudioMode($0) }
                        )) {
                            ForEach(SystemAudioMode.allCases, id: \.self) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 155)
                    }

                    if controller.settings.systemAudioMode != .off {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                if let error = controller.systemAudioError {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                    Text(error)
                                        .font(AearFont.meta)
                                        .foregroundStyle(.orange)
                                } else if controller.isSystemAudioActive {
                                    Circle()
                                        .fill(AearTheme.cerulean)
                                        .frame(width: 7, height: 7)
                                    if let meeting = controller.activeMeeting {
                                        Text("检测到正在「\(meeting.app.displayName)」中 · 已自动混录对方声音")
                                            .font(AearFont.meta)
                                            .foregroundStyle(AearTheme.cerulean)
                                    } else {
                                        Text("正在混录电脑系统声音（已自动排除音乐/视频播放器与系统提示音）")
                                            .font(AearFont.meta)
                                            .foregroundStyle(AearTheme.cerulean)
                                    }
                                } else if controller.settings.systemAudioMode == .autoInMeeting {
                                    Image(systemName: "waveform.badge.magnifyingglass")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                    Text("自动监测已开启 · 腾讯/飞书/微信语音/FaceTime 等通话时自动双轨录制")
                                        .font(AearFont.meta)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }

                            if controller.settings.systemAudioMode == .always {
                                HStack(alignment: .center, spacing: 10) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.orange)
                                    Text("「始终开启」会把网页视频等电脑外放也持续录进「对方」声道；日常办公推荐用「通话/开会时自动开启」，闭麦听课/看直播可在菜单栏点「电脑声」。")
                                        .font(AearFont.meta)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 4)
                                    Button("切回仅通话开启") {
                                        controller.setSystemAudioMode(.autoInMeeting)
                                    }
                                    .font(AearFont.metaMedium)
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                .padding(10)
                                .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.orange.opacity(0.28), lineWidth: 1))
                            }

                            HStack(spacing: 8) {
                                Button {
                                    controller.testAndAuthorizeSystemAudio()
                                } label: {
                                    HStack(spacing: 5) {
                                        if controller.isTestingSystemAudio {
                                            ProgressView().controlSize(.mini)
                                        }
                                        Text(controller.isTestingSystemAudio ? "正在检测…" : "授权 / 测试系统声音")
                                            .font(AearFont.metaMedium)
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(AearTheme.cerulean)
                                .controlSize(.small)
                                .disabled(controller.isTestingSystemAudio)

                                Button("打开隐私设置") {
                                    controller.openSystemAudioPrivacySettings()
                                }
                                .font(AearFont.metaMedium)
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }

                            if let message = controller.systemAudioTestMessage {
                                Text(message)
                                    .font(AearFont.meta)
                                    .foregroundStyle(controller.systemAudioError == nil ? Color.secondary : Color.orange)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }

                    Divider().opacity(0.45)

                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("日历会议自动关联")
                                .font(AearFont.body)
                            Text("纯本地读取 Mac 日历，自动给时间轴对话冠上会议标题，并将参会人置顶到说话人快捷菜单（不上云）。")
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if transcript.calendarAuthorized {
                            HStack(spacing: 5) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 12))
                                Text("已关联")
                                    .font(AearFont.metaMedium)
                            }
                            .foregroundStyle(Color(red: 0.16, green: 0.68, blue: 0.56))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color(red: 0.16, green: 0.68, blue: 0.56).opacity(0.14), in: Capsule())
                        } else {
                            Button("授权读取本地日历") {
                                transcript.requestCalendarAccess()
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Software Update Card

    private var softwareUpdateCard: some View {
        GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 12) {
                    cardTitle("软件更新", symbol: "arrow.down.circle.fill")
                    Text("v\(updater.currentVersion)")
                        .font(AearFont.mono)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                    Spacer()

                    Link(destination: updater.releasesPageURL) {
                        Label("GitHub Releases", systemImage: "arrow.up.right.square")
                            .font(AearFont.metaMedium)
                    }
                    .foregroundStyle(AearTheme.cerulean)

                    Button {
                        updater.checkNow()
                    } label: {
                        if case .checking = updater.state {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("检查中…")
                            }
                        } else {
                            Text("检查更新")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(updater.isBusy)
                }

                switch updater.state {
                case .idle:
                    Text("通过 GitHub Releases（\(updater.repository)）检查并安装已公证新版。")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)

                case .checking:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在从 GitHub 查询最新发布版本…")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }

                case .upToDate(let checkedAt):
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color(red: 0.16, green: 0.68, blue: 0.56))
                        Text("已是最新版本 · 上次检查 \(Self.clock.string(from: checkedAt))")
                            .font(AearFont.callout)
                            .foregroundStyle(.secondary)
                    }

                case .available(let release):
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Text("发现新版本 v\(release.version.description)")
                                .font(AearFont.bodySemibold)
                                .foregroundStyle(AearTheme.cerulean)
                            if release.dmgByteCount > 0 {
                                Text("· \(ByteSize.string(release.dmgByteCount))")
                                    .font(AearFont.meta)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Link("前往下载页", destination: release.htmlURL)
                                .font(AearFont.metaMedium)
                                .foregroundStyle(.secondary)
                            Button {
                                updater.downloadAndInstall(release)
                            } label: {
                                Label("下载并更新", systemImage: "arrow.down.circle.fill")
                                    .font(AearFont.calloutMedium)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(AearTheme.cerulean, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        if !release.notes.isEmpty {
                            ScrollView {
                                Text(release.notes)
                                    .font(AearFont.meta)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                            .frame(maxHeight: 110)
                            .padding(10)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }

                case .downloading(let release, let progress):
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("正在下载 \(release.dmgAssetName)…")
                                .font(AearFont.calloutMedium)
                            Spacer()
                            Text("\(Int((progress * 100).rounded()))%")
                                .font(AearFont.mono)
                                .foregroundStyle(AearTheme.cerulean)
                        }
                        ProgressView(value: progress)
                            .tint(AearTheme.cerulean)
                    }

                case .installing(let release, let step):
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在更新至 v\(release.version.description)：\(step)")
                            .font(AearFont.callout)
                            .foregroundStyle(.secondary)
                    }

                case .error(let message):
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(message)
                            .font(AearFont.meta)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    // MARK: - Storage Card

    private var storageCard: some View {
        GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 14) {
                cardTitle("存储位置", symbol: "folder.fill")

                HStack {
                    Text("当前位置")
                        .font(AearFont.body)
                    Spacer()
                    Text(locationName)
                        .font(AearFont.bodyMedium)
                }

                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("目录路径")
                        .font(AearFont.body)
                    Spacer()
                    Text(controller.currentStoragePath)
                        .font(AearFont.mono)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                }

                switch controller.storageStatus.route {
                case .primary:
                    if let free = controller.storageStatus.primaryFreeBytes {
                        HStack {
                            Text("剩余可用空间")
                                .font(AearFont.body)
                            Spacer()
                            Text(ByteSize.string(free))
                                .font(AearFont.callout)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                case .staging:
                    Text("目标存储位置当前不可用，正暂存到本机：\(controller.storageStatus.primaryProblem ?? "")")
                        .font(AearFont.callout)
                        .foregroundStyle(.orange)
                case .paused(let reason):
                    Text("已暂停录音：\(reason)")
                        .font(AearFont.callout)
                        .foregroundStyle(.orange)
                }

                HStack(spacing: 10) {
                    Button("更改位置…") { controller.chooseStorageLocation() }
                        .font(AearFont.callout)
                        .disabled(controller.isMigrating)
                    Button("在访达中打开") { controller.revealStorageLocation() }
                        .font(AearFont.callout)
                    Button("恢复默认") { controller.useDefaultStorageLocation() }
                        .font(AearFont.callout)
                        .disabled(controller.settings.storageLocation == nil || controller.isMigrating)
                }
                .controlSize(.large)

                if controller.isMigrating {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在校验并迁移已有录音到新位置…")
                            .font(AearFont.callout)
                            .foregroundStyle(AearTheme.cerulean)
                    }
                } else if let migrationMsg = controller.migrationStatusMessage {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(AearTheme.cerulean)
                        Text(migrationMsg)
                            .font(AearFont.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                Text("录音文件保存在这里，可选择本机任意文件夹或外置硬盘。转写文字和数据库始终留在应用数据目录；目标位置暂时不可用时会先暂存到本机，恢复后自动搬回。")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Retention & Transcription Card

    private var retentionAndTranscriptionCard: some View {
        GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 14) {
                cardTitle("录音保留与本机转写", symbol: "clock.arrow.circlepath")

                HStack {
                    Text("录音音频保留周期")
                        .font(AearFont.body)
                    Spacer()
                    Picker("", selection: retention) {
                        ForEach(RetentionPolicy.presets, id: \.self) { days in
                            Text(RetentionPolicy(days: days).label()).tag(RetentionChoice.days(days))
                        }
                        Text("自定义…").tag(RetentionChoice.custom)
                    }
                    .labelsHidden()
                    .controlSize(.large)
                    .frame(width: 150)
                }

                if retention.wrappedValue == .custom {
                    Stepper("自定义保留 \(controller.settings.retention.days ?? 1) 天", value: customDays, in: 1...3650)
                        .font(AearFont.body)
                }

                Text("过了保留期仅清理音频文件，转写文字和时间戳永久保留。目标盘剩余空间低于 5 GB 时会提前清理最旧录音（保留最近 24 小时）。")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)

                Divider().opacity(0.45)

                HStack {
                    Text("离线中文语音识别")
                        .font(AearFont.body)
                    Spacer()
                    switch transcript.readiness {
                    case .ready:
                        Label("已就绪", systemImage: "checkmark.circle.fill")
                            .font(AearFont.calloutMedium)
                            .foregroundStyle(AearTheme.cerulean)
                    case .checking:
                        Text("正在检查…")
                            .font(AearFont.callout)
                            .foregroundStyle(.secondary)
                    case .missingModel:
                        Button("下载中文语言包") { transcript.installModel() }
                            .controlSize(.large)
                    case .installing(let progress):
                        ProgressView(value: progress).frame(width: 140)
                    case .notAllowed:
                        Button("前往系统设置授权") { ReadinessBanner.openSpeechSettings() }
                            .controlSize(.large)
                    case .unavailable(let reason):
                        Text(reason).font(AearFont.meta).foregroundStyle(.orange)
                    }
                }

                Toggle("转写后自动删除没有语音的录音块（推荐开启）", isOn: setting(\.deleteSilentAudio))
                    .font(AearFont.body)
                    .toggleStyle(.switch)

                HStack(spacing: 10) {
                    Text(controller.silentCleanupMessage ?? "可手动清理之前保留的无声历史音频以释放空间")
                        .font(AearFont.meta)
                        .foregroundStyle(controller.silentCleanupMessage != nil ? AearTheme.cerulean : .secondary)
                    Spacer()
                    Button("清理历史静音块") {
                        controller.cleanExistingSilentAudio()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if transcript.failed > 0 {
                    HStack {
                        Text("\(transcript.failed) 块录音转写失败")
                            .font(AearFont.callout)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("全部重试") { transcript.retryFailed() }
                            .controlSize(.large)
                    }
                }
            }
        }
    }

    // MARK: - Speakers Card

    private var speakersCard: some View {
        GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 16) {
                cardTitle("说话人区分与声纹识别", symbol: "person.2.wave.2.fill")

                // 1. Engine Selector
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("区分方式")
                            .font(AearFont.body)
                        Spacer()
                        segmentedPills(
                            options: [
                                (SpeakerDiarizationProvider.off, "关闭"),
                                (SpeakerDiarizationProvider.localModel, "本机小模型"),
                                (SpeakerDiarizationProvider.onlineAPI, "在线 API"),
                            ],
                            selection: diarizationProvider
                        )
                    }
                    Text(providerSummary)
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                }

                // 2. Provider-specific configuration panel
                switch controller.settings.diarization.provider {
                case .off:
                    EmptyView()
                case .localModel:
                    localModelPanel
                case .onlineAPI:
                    onlineAPIPanel
                }

                Divider().opacity(0.45)

                // 3. Dedicated "My Voice" enrollment block
                myVoicePanel

                Divider().opacity(0.45)

                // 4. Speaker directory + per-speaker enrollment + relink all
                VStack(alignment: .leading, spacing: 10) {
                    Text("常见说话人名单")
                        .font(AearFont.bodySemibold)

                    HStack(spacing: 10) {
                        TextField("添加常见说话人（例如：产品经理、老张）", text: $newSpeakerName)
                            .textFieldStyle(.roundedBorder)
                            .font(AearFont.callout)
                            .controlSize(.large)
                            .onSubmit(addSpeakerAction)
                        Button("添加", action: addSpeakerAction)
                            .controlSize(.large)
                            .disabled(newSpeakerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if transcript.speakers.isEmpty {
                        Text("暂未添加说话人。可先录制「我的声音」，或在时间轴右键任意句子直接标记。")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    } else {
                        FlowSpeakerList(
                            speakers: transcript.speakers,
                            sampleCounts: transcript.speakerSampleCounts,
                            onEnroll: { speaker in enrollingSpeaker = speaker },
                            onDelete: { transcript.deleteSpeaker($0) }
                        )
                    }
                }

                Divider().opacity(0.45)

                HStack(spacing: 12) {
                    Button {
                        transcript.relinkAllSpeakersNow()
                    } label: {
                        HStack(spacing: 6) {
                            if transcript.isRelinking {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "sparkles")
                            }
                            Text(transcript.isRelinking ? "正在识别…" : "重新识别全部录音")
                        }
                        .font(AearFont.calloutMedium)
                    }
                    .controlSize(.large)
                    .disabled(transcript.isRelinking || controller.settings.diarization.provider == .off)

                    if let status = transcript.relinkStatusMessage {
                        Text(status)
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
        }
    }

    private var localModelPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("CAM++ 中文声纹小模型（CoreML · ANE 加速）")
                        .font(AearFont.bodyMedium)
                    Text("3D-Speaker 开源中文声纹模型，下载一次后完全本机离线运行，零费用。")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                switch transcript.voiceprintModelStatus {
                case .notDownloaded:
                    Button {
                        transcript.downloadVoiceprintModel()
                    } label: {
                        Label("下载模型 (28 MB)", systemImage: "arrow.down.circle")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(AearTheme.cerulean)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(AearTheme.ceruleanSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(AearTheme.cerulean.opacity(0.25), lineWidth: 0.8)
                            )
                    }
                    .buttonStyle(.plain)

                case .downloading:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在下载并编译模型…")
                            .font(AearFont.callout)
                            .foregroundStyle(AearTheme.cerulean)
                    }

                case .ready(let bytes):
                    HStack(spacing: 10) {
                        Label("已就绪 · \(ByteSize.string(bytes))", systemImage: "checkmark.circle.fill")
                            .font(AearFont.calloutMedium)
                            .foregroundStyle(AearTheme.cerulean)
                        Button("删除缓存") {
                            transcript.deleteVoiceprintModel()
                        }
                        .font(AearFont.meta)
                        .controlSize(.small)
                    }

                case .failed(let reason):
                    VStack(alignment: .trailing, spacing: 4) {
                        Button("重试下载") { transcript.downloadVoiceprintModel() }
                            .controlSize(.small)
                        Text(reason)
                            .font(AearFont.meta)
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                    }
                }
            }

            HStack {
                Text("声纹匹配灵敏度")
                    .font(AearFont.body)
                Spacer()
                segmentedPills(
                    options: SpeakerSensitivity.allCases.map { ($0, $0.label) },
                    selection: diarizationSensitivity
                )
            }
        }
        .padding(14)
        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8))
    }

    private var onlineAPIPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("服务商协议")
                    .font(AearFont.body)
                Spacer()
                Picker("", selection: onlinePreset) {
                    ForEach(OnlineDiarizationPreset.allCases, id: \.self) { preset in
                        Text(preset.label).tag(preset)
                    }
                }
                .labelsHidden()
                .controlSize(.large)
                .frame(width: 200)
            }

            HStack(spacing: 10) {
                Text("Base URL")
                    .font(AearFont.callout)
                    .frame(width: 82, alignment: .leading)
                TextField("https://api.openai.com/v1", text: setting(\.diarization.onlineBaseURL))
                    .textFieldStyle(.roundedBorder)
                    .font(AearFont.mono)
            }

            HStack(spacing: 10) {
                Text("模型名称")
                    .font(AearFont.callout)
                    .frame(width: 82, alignment: .leading)
                TextField("gpt-4o-transcribe-diarize", text: setting(\.diarization.onlineModel))
                    .textFieldStyle(.roundedBorder)
                    .font(AearFont.mono)
            }

            HStack(spacing: 10) {
                Text("API Key")
                    .font(AearFont.callout)
                    .frame(width: 82, alignment: .leading)
                SecureField("输入密钥（安全保存在 macOS 钥匙串）", text: $onlineAPIKey)
                    .textFieldStyle(.roundedBorder)
                    .font(AearFont.mono)
                Button(apiKeySaved ? "已保存" : "保存密钥") {
                    KeychainSecret.save(onlineAPIKey, account: OnlineDiarizer.keychainAccount)
                    apiKeySaved = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { apiKeySaved = false }
                }
                .controlSize(.large)
            }

            Toggle("用在线返回的高精度文字覆盖本机转写", isOn: setting(\.diarization.onlineReplaceText))
                .font(AearFont.callout)
                .toggleStyle(.switch)

            HStack(spacing: 10) {
                Button {
                    KeychainSecret.save(onlineAPIKey, account: OnlineDiarizer.keychainAccount)
                    transcript.testOnlineDiarization(apiKey: onlineAPIKey)
                } label: {
                    HStack(spacing: 6) {
                        if transcript.isTestingOnlineAPI {
                            ProgressView().controlSize(.small)
                        }
                        Text(transcript.isTestingOnlineAPI ? "测试中…" : "测试连接")
                    }
                }
                .controlSize(.large)
                .disabled(transcript.isTestingOnlineAPI || onlineAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if let result = transcript.onlineTestResult {
                    Text(result.message)
                        .font(AearFont.meta)
                        .foregroundStyle(result.ok ? AearTheme.cerulean : .orange)
                }
                Spacer()
            }

            Text("开启在线模式后，新录完的音频块会单次直传至上述接口获取说话人标签；API Key 仅保存在本机钥匙串，不写入数据库。")
                .font(AearFont.meta)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var myVoicePanel: some View {
        let selfSpeaker = transcript.speakers.first(where: { $0.isSelf })
        let counts = selfSpeaker.flatMap { transcript.speakerSampleCounts[$0.id] } ?? (0, 0)
        let totalSamples = counts.enrolled + counts.labelled

        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    SpeakerPill(speakerID: "spk_self", label: selfSpeaker?.name ?? "我")
                    Text("我的声音识别")
                        .font(AearFont.bodySemibold)
                }
                if totalSamples > 0 {
                    Text("已学习 \(totalSamples) 段声音特征（直接录入 \(counts.enrolled) 段，时间轴标注 \(counts.labelled) 句），新录音会自动区分「我」和他人。")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                } else {
                    Text("录 8 秒自然说话声，让 A-ear 记住你的声纹，之后自动标出哪些话是你说的。")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            HStack(spacing: 8) {
                Button {
                    let me = transcript.ensureSelfSpeaker()
                    enrollingSpeaker = me
                } label: {
                    Label(counts.enrolled > 0 ? "补充 / 重录声纹" : "录制我的声音 (8 秒)", systemImage: "mic.badge.plus")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(AearTheme.cerulean)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(AearTheme.ceruleanSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(AearTheme.cerulean.opacity(0.25), lineWidth: 0.8)
                        )
                }
                .buttonStyle(.plain)

                if let me = selfSpeaker, counts.enrolled > 0 {
                    Button("清除") {
                        transcript.clearEnrollments(for: me)
                    }
                    .font(AearFont.callout)
                    .controlSize(.large)
                }
            }
        }
        .padding(14)
        .background(AearTheme.ceruleanSoft.opacity(0.45), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var providerSummary: String {
        switch controller.settings.diarization.provider {
        case .off:
            return "已关闭自动区分；仍可在时间轴右键任意句子手动标记说话人。"
        case .localModel:
            return "使用本机 CAM++ 轻量声纹小模型离线比对声纹，自动区分「我」与常见联系人，数据不离开电脑。"
        case .onlineAPI:
            return "调用你配置的在线语音接口对每个录音块区分说话人，适合多人快速插话和远场会议。"
        }
    }

    private var diarizationProvider: Binding<SpeakerDiarizationProvider> {
        Binding(
            get: { controller.settings.diarization.provider },
            set: { value in controller.updateSettings { $0.diarization.provider = value } }
        )
    }

    private var diarizationSensitivity: Binding<SpeakerSensitivity> {
        Binding(
            get: { controller.settings.diarization.sensitivity },
            set: { value in controller.updateSettings { $0.diarization.sensitivity = value } }
        )
    }

    private var onlinePreset: Binding<OnlineDiarizationPreset> {
        Binding(
            get: { controller.settings.diarization.onlinePreset },
            set: { preset in
                controller.updateSettings {
                    $0.diarization.onlinePreset = preset
                    $0.diarization.onlineBaseURL = preset.defaultBaseURL
                    $0.diarization.onlineModel = preset.defaultModel
                }
            }
        )
    }

    // MARK: - Diagnostics / Events Card

    private var eventsCard: some View {
        GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 12) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showEvents.toggle() }
                } label: {
                    HStack {
                        cardTitle("运行诊断与最近事件", symbol: "list.bullet.rectangle")
                        Spacer()
                        Image(systemName: showEvents ? "chevron.up" : "chevron.down")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showEvents {
                    Divider().opacity(0.45)
                    SettingsEventsList(eventLog: controller.eventLog)
                }
            }
        }
    }

    // MARK: - Helpers

    private func segmentedPills<T: Hashable>(
        options: [(T, String)],
        selection: Binding<T>
    ) -> some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { value, title in
                let active = selection.wrappedValue == value
                Button {
                    selection.wrappedValue = value
                } label: {
                    Text(title)
                        .font(.system(size: 12, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? AearTheme.cerulean : Color.primary.opacity(0.72))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            active ? AnyShapeStyle(Color(nsColor: .controlBackgroundColor)) : AnyShapeStyle(Color.clear),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .shadow(color: active ? Color.black.opacity(0.06) : .clear, radius: 2, x: 0, y: 1)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func cardTitle(_ title: String, symbol: String) -> some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(AearTheme.cerulean.opacity(0.14))
                    .frame(width: 28, height: 28)
                Image(systemName: symbol)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(AearTheme.cerulean)
            }
            Text(title)
                .font(.system(size: 15.5, weight: .semibold))
        }
    }

    private func addSpeakerAction() {
        let trimmed = newSpeakerName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        _ = transcript.addSpeaker(name: trimmed, isSelf: trimmed == "我")
        newSpeakerName = ""
    }

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    private var locationName: String {
        controller.storageStatus.primaryName.isEmpty ? "正在检查…" : controller.storageStatus.primaryName
    }

    private func setting<Value>(_ keyPath: WritableKeyPath<AppSettings, Value>) -> Binding<Value> {
        Binding(
            get: { controller.settings[keyPath: keyPath] },
            set: { value in controller.updateSettings { $0[keyPath: keyPath] = value } }
        )
    }

    private func scheduleTimeBinding(_ keyPath: WritableKeyPath<RecordingSchedule, Int>) -> Binding<Date> {
        Binding(
            get: {
                let mins = controller.settings.recordingSchedule[keyPath: keyPath]
                var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
                comps.hour = mins / 60
                comps.minute = mins % 60
                return Calendar.current.date(from: comps) ?? Date()
            },
            set: { date in
                let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
                let total = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
                controller.updateSettings { $0.recordingSchedule[keyPath: keyPath] = total }
            }
        )
    }

    private var retention: Binding<RetentionChoice> {
        Binding(
            get: {
                let days = controller.settings.retention.days
                return RetentionPolicy.presets.contains(days) ? .days(days) : .custom
            },
            set: { choice in
                switch choice {
                case .days(let days):
                    controller.updateSettings { $0.retention = RetentionPolicy(days: days) }
                case .custom:
                    let current = controller.settings.retention.days
                    let days = current.flatMap { RetentionPolicy.presets.contains($0) ? nil : $0 } ?? 14
                    controller.updateSettings { $0.retention = RetentionPolicy(days: days) }
                }
            }
        )
    }

    private var customDays: Binding<Int> {
        Binding(
            get: { controller.settings.retention.days ?? 1 },
            set: { days in controller.updateSettings { $0.retention = RetentionPolicy(days: days) } }
        )
    }
}

private struct HotkeyRecorderRow: View {
    @ObservedObject var controller: RecorderController
    @State private var isRecording = false
    @State private var monitor: Any?

    private var currentBinding: HotkeyBinding {
        controller.settings.hotkey ?? .toggleRecording
    }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("全局暂停 / 继续快捷键")
                    .font(AearFont.body)
                if isRecording {
                    Text("请按下新组合键（含 ⌘/⌥/⌃ 或 F1–F12），按 Esc 取消")
                        .font(AearFont.meta)
                        .foregroundStyle(AearTheme.cerulean)
                }
            }
            Spacer()
            if controller.settings.hotkey != nil && controller.settings.hotkey != .toggleRecording && !isRecording {
                Button("恢复默认") {
                    controller.updateSettings { $0.hotkey = nil }
                }
                .font(AearFont.meta)
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            Button {
                if isRecording {
                    stopRecording()
                } else {
                    startRecording()
                }
            } label: {
                Text(isRecording ? "等待按键…" : currentBinding.label)
                    .font(AearFont.mono)
                    .foregroundStyle(isRecording ? Color.white : Color.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        isRecording ? AnyShapeStyle(AearTheme.cerulean) : AnyShapeStyle(Color.primary.opacity(0.055)),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(isRecording ? AearTheme.cerulean : AearTheme.glassBorder, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .help("点击后按下新快捷键即可修改")
        }
        .onDisappear {
            stopRecording()
        }
    }

    private func startRecording() {
        stopRecording()
        isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Esc cancels
                stopRecording()
                return nil
            }
            if let binding = HotkeyBinding.from(keyCode: event.keyCode, modifierFlags: event.modifierFlags) {
                controller.updateSettings { $0.hotkey = binding }
                stopRecording()
                return nil
            }
            return nil
        }
    }

    private func stopRecording() {
        isRecording = false
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}

private struct FlowSpeakerList: View {
    let speakers: [SpeakerRecord]
    let sampleCounts: [String: (enrolled: Int, labelled: Int)]
    let onEnroll: (SpeakerRecord) -> Void
    let onDelete: (SpeakerRecord) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(speakers) { speaker in
                let counts = sampleCounts[speaker.id] ?? (0, 0)
                HStack(spacing: 10) {
                    SpeakerPill(speakerID: speaker.id, label: speaker.name)
                    if speaker.isSelf {
                        Text("本人")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }
                    Text(sampleBadgeText(counts))
                        .font(AearFont.meta)
                        .foregroundStyle((counts.enrolled + counts.labelled) > 0 ? AearTheme.cerulean : .secondary)
                    Spacer()
                    Button {
                        onEnroll(speaker)
                    } label: {
                        Label("录声纹", systemImage: "waveform.badge.plus")
                            .font(AearFont.metaMedium)
                    }
                    .controlSize(.small)
                    Button(role: .destructive) {
                        onDelete(speaker)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("移除此说话人")
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func sampleBadgeText(_ counts: (enrolled: Int, labelled: Int)) -> String {
        let total = counts.enrolled + counts.labelled
        if total == 0 { return "暂无声纹" }
        var parts: [String] = []
        if counts.enrolled > 0 { parts.append("录入 \(counts.enrolled) 段") }
        if counts.labelled > 0 { parts.append("标注 \(counts.labelled) 句") }
        return "已学声纹（\(parts.joined(separator: " + "))）"
    }
}

private struct SettingsInputMeterSection: View {
    @ObservedObject var meter: AudioMeterState
    let isRecording: Bool
    let deviceName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Text("当前收音电平")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
                InputLevelMeter(
                    level: meter.currentLevel,
                    isRecording: isRecording && !meter.isAudioStalled
                )
                if isRecording, meter.isAudioStalled {
                    Text("无输入信号")
                        .font(AearFont.metaMedium)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                } else {
                    Text(isRecording ? (deviceName.isEmpty ? "无设备" : deviceName) : "未在录音")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.top, 2)

            if isRecording, meter.isAudioStalled {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("「\(deviceName)」没有送来声音：蓝牙音频流可能已断流或麦克风已休眠，请重连设备或改用 USB 接收器。")
                        .font(AearFont.meta)
                        .foregroundStyle(.orange)
                }
            }
        }
        .onAppear { meter.beginObserving() }
        .onDisappear { meter.endObserving() }
    }
}

private struct SettingsEventsList: View {
    @ObservedObject var eventLog: EventLogState

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    var body: some View {
        if eventLog.events.isEmpty {
            Text("还没有事件记录")
                .font(AearFont.callout)
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(eventLog.events.prefix(30)) { event in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(Self.clock.string(from: Date(timeIntervalSince1970: Double(event.timeMS) / 1000)))
                                .font(AearFont.mono)
                                .foregroundStyle(.secondary)
                            Text(event.kind.label)
                                .font(AearFont.calloutMedium)
                        }
                        if !event.message.isEmpty {
                            Text(event.message)
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }
}
