import AVFoundation
import AearCore
import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

/// First-launch onboarding wizard for macOS A-ear: walks new users through privacy principles,
/// microphone & offline speech model setup, dual-track meeting/calendar enhancements, and optional
/// iPhone/Watch QR pairing.
struct OnboardingView: View {
    @ObservedObject var recorder: RecorderController
    @ObservedObject var transcript: TranscriptController
    let onFinish: () -> Void

    @State private var step = 0
    @State private var micStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var showQR = false
    @State private var llmAPIKey = ""
    @State private var enrollingSpeaker: SpeakerRecord?

    private let totalSteps = 5

    var body: some View {
        VStack(spacing: 0) {
            // Top progress indicator
            HStack(spacing: 8) {
                ForEach(0..<totalSteps, id: \.self) { idx in
                    Capsule()
                        .fill(idx <= step ? AearTheme.cerulean : Color.primary.opacity(0.12))
                        .frame(height: 4)
                }
            }
            .padding(.horizontal, 32)
            .padding(.top, 24)
            .padding(.bottom, 16)

            // Main step content
            Group {
                switch step {
                case 0: welcomeStep
                case 1: permissionsStep
                case 2: meetingEnhancementsStep
                case 3: aiModelStep
                default: readyStep
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 32)

            Divider().opacity(0.35)

            // Bottom navigation bar
            HStack {
                if step > 0 {
                    Button("上一步") {
                        withAnimation(.easeInOut(duration: 0.18)) { step -= 1 }
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button("跳过引导") {
                        recorder.completeOnboarding(startRecording: false)
                        onFinish()
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }

                Spacer()

                if step < totalSteps - 1 {
                    Button(step == 0 ? "开始配置" : "下一步") {
                        withAnimation(.easeInOut(duration: 0.18)) { step += 1 }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AearTheme.cerulean)
                    .controlSize(.large)
                } else {
                    Button("开始使用 A-ear") {
                        recorder.completeOnboarding(startRecording: true)
                        onFinish()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AearTheme.cerulean)
                    .controlSize(.large)
                }
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 18)
        }
        .frame(width: 580, height: 560)
        .background(
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                LinearGradient(
                    colors: [
                        AearTheme.cerulean.opacity(0.08),
                        Color.clear,
                    ],
                    startPoint: .topLeading,
                    endPoint: .center
                )
            }
        )
        .onAppear {
            refreshMicStatus()
        }
        .task {
            let loaded = await Task.detached(priority: .utility) {
                KeychainSecret.load(account: LLMClient.keychainAccount) ?? ""
            }.value
            if llmAPIKey.isEmpty {
                llmAPIKey = loaded
            }
        }
        .sheet(item: $enrollingSpeaker) { speaker in
            VoiceEnrollmentSheet(speaker: speaker, recorder: recorder, transcript: transcript)
        }
    }

    // MARK: - Step 0: Welcome

    private var welcomeStep: some View {
        VStack(spacing: 20) {
            Spacer(minLength: 6)

            ZStack {
                Circle()
                    .fill(AearTheme.cerulean.opacity(0.14))
                    .frame(width: 82, height: 82)
                Image(systemName: "ear.badge.waveform")
                    .font(.system(size: 38, weight: .medium))
                    .foregroundStyle(AearTheme.cerulean)
            }

            VStack(spacing: 8) {
                Text("欢迎使用 A-ear")
                    .font(.system(size: 26, weight: .bold))
                Text("你的全天本机离线语音记忆与会议助手")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 12) {
                featureRow(
                    symbol: "waveform.and.person.filled",
                    color: AearTheme.cerulean,
                    title: "免费自动录制电脑通话并出纪要",
                    detail: "自动监测微信语音、腾讯会议、飞书、钉钉、Zoom 与浏览器通话；戴耳机也能左轨「我」右轨「对方」双轨录清，挂断自动整理纪要，不惊动任何人。"
                )
                featureRow(
                    symbol: "lock.shield.fill",
                    color: Color(red: 0.16, green: 0.68, blue: 0.56),
                    title: "100% 本机离线处理",
                    detail: "人声检测、离线语音转写、声纹识别全部在你的 Mac 本地运行，无需买会议软件会员，不传第三方云端。"
                )
                featureRow(
                    symbol: "wand.and.stars",
                    color: Color(red: 0.55, green: 0.38, blue: 0.92),
                    title: "支持「仅通话自动录」与桌面悬浮待办",
                    detail: "平时可静默待命不录环境音，一接通话自动开录；挂断后自动提取待办与总结，随时回听原声。"
                )
            }
            .padding(18)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            Spacer(minLength: 4)
        }
    }

    // MARK: - Step 1: Required Permissions & Offline Model

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("授予必备权限")
                    .font(.system(size: 22, weight: .bold))
                Text("允许麦克风、系统音频录制与离线语言包后，微信/线上通话也能双轨录清对方。")
                    .font(AearFont.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 4)

            // Microphone card
            permissionRow(
                symbol: "mic.fill",
                title: "麦克风权限",
                subtitle: micStatus == .authorized
                    ? "已授权，A-ear 可以安全收音（不影响蓝牙外放）"
                    : "用于录制你的声音与离线转写",
                isDone: micStatus == .authorized
            ) {
                if micStatus == .denied || micStatus == .restricted {
                    Button("打开系统设置") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button("授权麦克风") {
                        AVCaptureDevice.requestAccess(for: .audio) { _ in
                            DispatchQueue.main.async { refreshMicStatus() }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AearTheme.cerulean)
                }
            }

            // System audio capture permission card (for remote caller voice in calls)
            permissionRow(
                symbol: "headphones",
                title: "仅系统音频录制（录清通话对方声音）",
                subtitle: recorder.systemAudioTestMessage ?? "点右侧「授权 / 测试」放行后，微信/腾讯/飞书通话自动录下对方声音",
                isDone: false
            ) {
                HStack(spacing: 6) {
                    Button {
                        recorder.testAndAuthorizeSystemAudio()
                    } label: {
                        HStack(spacing: 4) {
                            if recorder.isTestingSystemAudio {
                                ProgressView().controlSize(.mini)
                            }
                            Text(recorder.isTestingSystemAudio ? "检测中…" : "授权 / 测试")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AearTheme.cerulean)
                    .disabled(recorder.isTestingSystemAudio)

                    Button("隐私设置") {
                        recorder.openSystemAudioPrivacySettings()
                    }
                    .buttonStyle(.bordered)
                }
            }

            // Offline speech model card
            permissionRow(
                symbol: "cpu",
                title: "本机离线中文语音模型",
                subtitle: speechModelSubtitle,
                isDone: transcript.readiness == .ready
            ) {
                switch transcript.readiness {
                case .ready:
                    EmptyView()
                case .installing(let progress):
                    HStack(spacing: 8) {
                        ProgressView(value: progress)
                            .frame(width: 72)
                        Text("\(Int(progress * 100))%")
                            .font(AearFont.meta)
                            .monospacedDigit()
                    }
                case .checking:
                    ProgressView().controlSize(.small)
                case .notAllowed:
                    Button("打开系统设置") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.bordered)
                default:
                    Button("下载离线模型") {
                        transcript.installModel()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AearTheme.cerulean)
                }
            }

            // Self voiceprint enrollment card (recommended, optional)
            permissionRow(
                symbol: "waveform.badge.mic",
                title: "录入我的声音（推荐 · 8 秒）",
                subtitle: transcript.hasSelfVoiceprint
                    ? "已创建本机声纹，之后自动标出所有「我」说的话"
                    : "念一段简短示例句，让 A-ear 自动分清哪句话是你说的（纯本机，不上云）",
                isDone: transcript.hasSelfVoiceprint
            ) {
                Button(transcript.hasSelfVoiceprint ? "重新录制" : "念一段话") {
                    if micStatus == .notDetermined {
                        AVCaptureDevice.requestAccess(for: .audio) { granted in
                            DispatchQueue.main.async {
                                refreshMicStatus()
                                if granted {
                                    enrollingSpeaker = transcript.ensureSelfSpeaker()
                                }
                            }
                        }
                    } else if micStatus == .authorized {
                        enrollingSpeaker = transcript.ensureSelfSpeaker()
                    } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(AearTheme.cerulean)
            }

            Spacer()
        }
    }

    // MARK: - Step 2: Meeting & Calendar Enhancements

    private var meetingEnhancementsStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("开会与日常增强（可选）")
                    .font(.system(size: 22, weight: .bold))
                Text("按需开启，之后随时可以在「存储与设置」中修改。")
                    .font(AearFont.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 8)

            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("默认录音模式")
                            .font(AearFont.bodyMedium)
                        Text(recorder.settings.recordingMode.subtitle)
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("", selection: Binding(
                        get: { recorder.settings.recordingMode },
                        set: { recorder.setRecordingMode($0) }
                    )) {
                        ForEach(RecordingMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 175)
                }

                Divider().opacity(0.4)

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("同时录制电脑系统声音（双轨分声道）")
                            .font(AearFont.bodyMedium)
                        Text("推荐「通话/开会时自动开启」：自动监测微信语音、FaceTime、腾讯/飞书会议等任意双向通话，戴耳机也能双轨录清。")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("", selection: Binding(
                        get: { recorder.settings.systemAudioMode },
                        set: { recorder.setSystemAudioMode($0) }
                    )) {
                        ForEach(SystemAudioMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                }

                Divider().opacity(0.4)

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("本地日历会议自动关联")
                            .font(AearFont.bodyMedium)
                        Text("自动给时间轴对话冠上日历会议标题，并将参会人置顶为说话人快捷选项。")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if transcript.calendarAuthorized {
                        doneBadge
                    } else {
                        Button("授权读取日历") {
                            transcript.requestCalendarAccess()
                        }
                        .buttonStyle(.bordered)
                    }
                }

                Divider().opacity(0.4)

                Toggle(isOn: Binding(
                    get: { recorder.settings.startAtLogin },
                    set: { val in recorder.updateSettings { $0.startAtLogin = val } }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("登录 Mac 时自动启动 A-ear")
                            .font(AearFont.bodyMedium)
                        Text("开机即在菜单栏安静守护，无需每天手动打开。")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)
            }
            .padding(18)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            Spacer()
        }
    }

    // MARK: - Step 3: Optional Built-in AI Model (BYOK / Local Ollama)

    private var aiModelStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("接入 AI 大模型（可选）")
                    .font(.system(size: 22, weight: .bold))
                Text("不填也能 100% 本机离线录音转写；填入自己的 API Key（或连本机 Ollama）后，自动融合纠错 Mac + Watch 重叠内容，并在 App 内一键生成纪要与待办。")
                    .font(AearFont.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 6)

            VStack(alignment: .leading, spacing: 12) {
                Toggle(isOn: Binding(
                    get: { recorder.settings.llm.enabled },
                    set: { val in recorder.updateSettings { $0.llm.enabled = val } }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("启用 App 内置 AI 大模型")
                            .font(AearFont.bodyMedium)
                        Text("API Key 仅保存在本机钥匙串，不经过 A-ear 任何中间服务器。")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)

                if recorder.settings.llm.enabled {
                    Divider().opacity(0.4)

                    HStack(spacing: 10) {
                        Text("服务预设")
                            .font(AearFont.callout)
                            .frame(width: 68, alignment: .leading)
                        Picker("", selection: Binding(
                            get: { recorder.settings.llm.preset },
                            set: { preset in recorder.updateSettings { $0.llm.applyPreset(preset) } }
                        )) {
                            ForEach(LLMPreset.allCases, id: \.self) { preset in
                                Text(preset.label).tag(preset)
                            }
                        }
                        .labelsHidden()
                    }

                    HStack(spacing: 10) {
                        Text("模型名称")
                            .font(AearFont.callout)
                            .frame(width: 68, alignment: .leading)
                        TextField(recorder.settings.llm.preset.defaultModel, text: Binding(
                            get: { recorder.settings.llm.model },
                            set: { val in recorder.updateSettings { $0.llm.model = val } }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .font(AearFont.mono)
                    }

                    HStack(spacing: 10) {
                        Text("接口地址")
                            .font(AearFont.callout)
                            .frame(width: 68, alignment: .leading)
                        TextField(recorder.settings.llm.preset.defaultBaseURL, text: Binding(
                            get: { recorder.settings.llm.baseURL },
                            set: { val in recorder.updateSettings { $0.llm.baseURL = val } }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .font(AearFont.mono)
                    }

                    if recorder.settings.llm.requiresAPIKey {
                        HStack(spacing: 10) {
                            Text("API Key")
                                .font(AearFont.callout)
                                .frame(width: 68, alignment: .leading)
                            SecureField("sk-...", text: $llmAPIKey)
                                .textFieldStyle(.roundedBorder)
                                .font(AearFont.mono)
                        }
                    } else {
                        Text("本机 Ollama 模式无需填写 API Key，100% 不出本机（请确认 Ollama 服务已运行）。")
                            .font(AearFont.meta)
                            .foregroundStyle(AearTheme.cerulean)
                    }

                    HStack(spacing: 10) {
                        Button("保存并测试连接") {
                            let trimmed = llmAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmed.isEmpty {
                                KeychainSecret.delete(account: LLMClient.keychainAccount)
                            } else {
                                KeychainSecret.save(trimmed, account: LLMClient.keychainAccount)
                            }
                            transcript.testLLMConnection(settings: recorder.settings.llm, apiKey: trimmed)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AearTheme.cerulean)
                        .controlSize(.small)
                        .disabled(transcript.isTestingLLM)

                        if transcript.isTestingLLM {
                            ProgressView().controlSize(.small)
                            Text("正在连接…").font(AearFont.meta).foregroundStyle(.secondary)
                        } else if let result = transcript.llmTestResult {
                            Label(result.message, systemImage: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .font(AearFont.meta)
                                .foregroundStyle(result.ok ? Color(red: 0.16, green: 0.68, blue: 0.56) : .orange)
                                .lineLimit(2)
                        }
                        Spacer()
                    }
                } else {
                    Text("暂时不需要也可以直接点「下一步」跳过，以后随时能在「存储与设置」中开启。")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(16)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            Spacer()
        }
    }

    // MARK: - Step 4: Ready & Optional Mobile Pairing

    private var readyStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("一切准备就绪")
                    .font(.system(size: 22, weight: .bold))
                Text("A-ear 常驻在屏幕右上角菜单栏，随时可以查看状态或暂停录音。")
                    .font(AearFont.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 8)

            VStack(alignment: .leading, spacing: 12) {
                featureRow(
                    symbol: "menubar.arrow.up.rectangle",
                    color: AearTheme.cerulean,
                    title: "菜单栏常驻图标",
                    detail: "点击右上角菜单栏的「耳朵」图标可快速暂停/继续、查看实时字幕或打开主窗口。"
                )
                featureRow(
                    symbol: "keyboard",
                    color: Color(red: 0.97, green: 0.45, blue: 0.26),
                    title: "全局快捷键：\(recorder.settings.hotkey?.label ?? HotkeyBinding.toggleRecording.label)",
                    detail: "任意界面下按快捷键即可一键暂停或继续录音。"
                )
            }
            .padding(16)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            // Optional iPhone/Watch QR pairing
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("连接 iPhone / Apple Watch（可选）", systemImage: "qrcode")
                        .font(AearFont.bodyMedium)
                    Spacer()
                    Button(showQR ? "收起二维码" : "显示配对二维码") {
                        withAnimation(.easeInOut(duration: 0.16)) { showQR.toggle() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if showQR, let qr = Self.makeQRCode(LanSecurity.pairingURI(for: recorder.lanPairingCode)) {
                    HStack(spacing: 14) {
                        Image(nsImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 96, height: 96)
                            .padding(6)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        Text("打开 iPhone 端 A-ear「设备与同步 → 扫码配对 Mac」，即可通过 TLS-PSK 双向加密局域网直连（指纹 \(recorder.lanFingerprint)）。")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("出门时用 Apple Watch 省电续录，同 Wi-Fi 下自动加密直传 Mac，外出自动走 iCloud 临时邮局接力。")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(16)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            Spacer()
        }
    }

    // MARK: - Helpers

    private var speechModelSubtitle: String {
        switch transcript.readiness {
        case .ready: return "已安装就绪，转写 100% 在本机完成"
        case .missingModel: return "首次使用需下载 Apple 本机中文语言包"
        case .installing: return "正在后台下载离线语音模型…"
        case .notAllowed: return "请在系统设置中允许 A-ear 使用语音识别"
        case .checking: return "正在检查本机语音模型状态…"
        case .unavailable(let reason): return reason
        }
    }

    private var doneBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13))
            Text("已就绪")
                .font(AearFont.metaMedium)
        }
        .foregroundStyle(Color(red: 0.16, green: 0.68, blue: 0.56))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color(red: 0.16, green: 0.68, blue: 0.56).opacity(0.14), in: Capsule())
    }

    private func featureRow(symbol: String, color: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 28, height: 28)
                .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(AearFont.bodyMedium)
                Text(detail)
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func permissionRow<Action: View>(
        symbol: String,
        title: String,
        subtitle: String,
        isDone: Bool,
        @ViewBuilder action: () -> Action
    ) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(isDone ? Color(red: 0.16, green: 0.68, blue: 0.56) : AearTheme.cerulean)
                .frame(width: 38, height: 38)
                .background(
                    (isDone ? Color(red: 0.16, green: 0.68, blue: 0.56) : AearTheme.cerulean).opacity(0.14),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )

            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(AearFont.bodyMedium)
                Text(subtitle)
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if isDone {
                doneBadge
            } else {
                action()
            }
        }
        .padding(13)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func refreshMicStatus() {
        micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    }

    private static func makeQRCode(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}
