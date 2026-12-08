import AearCore
import SwiftUI
import UIKit

/// Visual tokens matching Mac A-ear (Cerulean interaction + Coral-Amber recording + pastel speaker pills).
private enum IOSTheme {
    static let cerulean = Color(red: 0.19, green: 0.51, blue: 0.96)
    static let ceruleanSoft = Color(red: 0.22, green: 0.56, blue: 0.98).opacity(0.14)
    static let coral = Color(red: 0.97, green: 0.45, blue: 0.26)
    static let coralSoft = Color(red: 0.97, green: 0.45, blue: 0.26).opacity(0.15)
    static let mint = Color(red: 0.16, green: 0.68, blue: 0.56)

    static func speakerColors(id: String?, label: String, scheme: ColorScheme) -> (bg: Color, fg: Color) {
        let dark = scheme == .dark
        if id == "spk_self" || label == "我" {
            return dark
                ? (Color(red: 0.22, green: 0.56, blue: 0.98).opacity(0.28), Color(red: 0.62, green: 0.84, blue: 1.0))
                : (Color(red: 0.22, green: 0.56, blue: 0.98).opacity(0.16), Color(red: 0.10, green: 0.36, blue: 0.72))
        }
        let light: [(Color, Color)] = [
            (Color(red: 0.97, green: 0.54, blue: 0.24).opacity(0.18), Color(red: 0.68, green: 0.31, blue: 0.06)),
            (Color(red: 0.16, green: 0.68, blue: 0.56).opacity(0.17), Color(red: 0.08, green: 0.44, blue: 0.36)),
            (Color(red: 0.55, green: 0.38, blue: 0.92).opacity(0.16), Color(red: 0.36, green: 0.21, blue: 0.68)),
            (Color(red: 0.88, green: 0.36, blue: 0.56).opacity(0.16), Color(red: 0.60, green: 0.18, blue: 0.36)),
        ]
        let darkPal: [(Color, Color)] = [
            (Color(red: 0.97, green: 0.54, blue: 0.24).opacity(0.26), Color(red: 1.0, green: 0.78, blue: 0.56)),
            (Color(red: 0.16, green: 0.72, blue: 0.60).opacity(0.26), Color(red: 0.56, green: 0.94, blue: 0.84)),
            (Color(red: 0.62, green: 0.46, blue: 0.96).opacity(0.28), Color(red: 0.82, green: 0.74, blue: 1.0)),
            (Color(red: 0.92, green: 0.42, blue: 0.62).opacity(0.26), Color(red: 1.0, green: 0.72, blue: 0.84)),
        ]
        let palette = dark ? darkPal : light
        let key = id ?? label
        let hash = key.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return palette[abs(hash) % palette.count]
    }
}

private struct IOSBackdrop: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground)
            LinearGradient(
                colors: [
                    IOSTheme.cerulean.opacity(scheme == .dark ? 0.14 : 0.07),
                    IOSTheme.coral.opacity(scheme == .dark ? 0.06 : 0.03),
                    Color.clear,
                ],
                startPoint: .topLeading,
                endPoint: .center
            )
        }
        .ignoresSafeArea()
    }
}

private struct IOSCard<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    var padding: CGFloat = 16
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .background(
                Color(uiColor: scheme == .dark ? .secondarySystemGroupedBackground : .systemBackground),
                in: RoundedRectangle(cornerRadius: 20, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.primary.opacity(scheme == .dark ? 0.08 : 0.05), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(scheme == .dark ? 0.18 : 0.04), radius: 12, x: 0, y: 4)
    }
}

private struct IOSSpeakerPill: View {
    @Environment(\.colorScheme) private var scheme
    let id: String?
    let label: String

    var body: some View {
        let style = IOSTheme.speakerColors(id: id, label: label, scheme: scheme)
        Text(label)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(style.fg)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(style.bg, in: Capsule())
    }
}

struct IOSRootView: View {
    enum IOSTab: Hashable {
        case record
        case timeline
        case search
        case devices
    }

    @ObservedObject var controller: IOSController
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab: IOSTab = .record

    var body: some View {
        TabView(selection: $selectedTab) {
            IOSRecordTab(controller: controller, onOpenTimelineTab: { selectedTab = .timeline })
                .tag(IOSTab.record)
                .tabItem { Label("录音", systemImage: "mic.circle.fill") }

            IOSTimelineTab(controller: controller, onOpenRecordTab: { selectedTab = .record })
                .tag(IOSTab.timeline)
                .tabItem { Label("时间轴", systemImage: "waveform.and.magnifyingglass") }

            IOSSearchTab(controller: controller)
                .tag(IOSTab.search)
                .tabItem { Label("搜索", systemImage: "magnifyingglass") }

            IOSDeviceTab(controller: controller)
                .tag(IOSTab.devices)
                .tabItem { Label("设备与同步", systemImage: "applewatch") }
        }
        .tint(IOSTheme.cerulean)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                controller.handleAppDidBecomeActive()
            }
        }
    }
}

// MARK: - Single-Page Record Tab

private struct IOSRecordTab: View {
    @ObservedObject var controller: IOSController
    var onOpenTimelineTab: () -> Void
    @State private var copiedSession = false
    @State private var pulse = false

    private var recorder: PhoneRecorder { controller.phoneRecorder }

    var body: some View {
        NavigationStack {
            ZStack {
                IOSBackdrop()

                VStack(spacing: 12) {
                    statusHeaderRow
                    heroRecordCard
                    liveTranscriptCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 14)
            }
            .navigationTitle("录音")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
        }
    }

    private var statusHeaderRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 7, height: 7)
                    .opacity(recorder.isRecording && pulse ? 0.35 : 1.0)
                Text(backgroundStatusText)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(statusTextColor)
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(statusBgColor, in: Capsule())

            Spacer()

            if controller.watchSync.watchRecording {
                HStack(spacing: 4) {
                    Image(systemName: "applewatch")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Watch 也在录")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(IOSTheme.coral)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(IOSTheme.coralSoft, in: Capsule())
            } else if controller.lanClient.isMacOnline {
                HStack(spacing: 4) {
                    Circle()
                        .fill(IOSTheme.mint)
                        .frame(width: 6, height: 6)
                    Text("Mac 在线")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(IOSTheme.mint)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(IOSTheme.mint.opacity(0.14), in: Capsule())
            }
        }
    }

    private var statusDotColor: Color {
        switch recorder.state {
        case .recording: return IOSTheme.coral
        case .interrupted: return .orange
        case .idle, .error: return IOSTheme.cerulean
        }
    }

    private var statusTextColor: Color {
        switch recorder.state {
        case .recording: return IOSTheme.coral
        case .interrupted: return .orange
        case .idle, .error: return .secondary
        }
    }

    private var statusBgColor: Color {
        switch recorder.state {
        case .recording: return IOSTheme.coralSoft
        case .interrupted: return Color.orange.opacity(0.14)
        case .idle, .error: return Color.primary.opacity(0.06)
        }
    }

    private var backgroundStatusText: String {
        switch recorder.state {
        case .recording:
            return "后台录音中 · 锁屏/切 App 不中断"
        case .interrupted:
            return "通话或系统打断 · 结束后自动续录"
        case .idle, .error:
            return "支持锁屏与切后台持续录音"
        }
    }

    private var heroRecordCard: some View {
        IOSCard(padding: 18) {
            VStack(spacing: 14) {
                Text(formatElapsed(recorder.elapsedSeconds))
                    .font(.system(size: 36, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(recorder.isActive ? .primary : .secondary)

                HStack(alignment: .center, spacing: 3) {
                    ForEach(Array(recorder.levelHistory.enumerated()), id: \.offset) { _, lvl in
                        Capsule()
                            .fill(recorder.isRecording ? IOSTheme.coral : IOSTheme.cerulean.opacity(0.32))
                            .frame(width: 4, height: max(5, CGFloat(lvl) * 28))
                    }
                }
                .frame(height: 30)
                .animation(.linear(duration: 0.08), value: recorder.levelHistory)

                Button {
                    let generator = UIImpactFeedbackGenerator(style: .medium)
                    generator.impactOccurred()
                    recorder.toggle()
                } label: {
                    ZStack {
                        Circle()
                            .strokeBorder(
                                (recorder.isActive ? IOSTheme.coral : IOSTheme.cerulean).opacity(recorder.isRecording && pulse ? 0.25 : 0.45),
                                lineWidth: 3
                            )
                            .frame(width: 86, height: 86)
                            .scaleEffect(recorder.isRecording && pulse ? 1.07 : 1.0)

                        Circle()
                            .fill(recorder.isActive ? IOSTheme.coral : IOSTheme.cerulean)
                            .frame(width: 72, height: 72)
                            .shadow(
                                color: (recorder.isActive ? IOSTheme.coral : IOSTheme.cerulean).opacity(0.32),
                                radius: 10,
                                y: 4
                            )

                        if recorder.isActive {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.white)
                                .frame(width: 24, height: 24)
                        } else {
                            Image(systemName: "mic.fill")
                                .font(.system(size: 28, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(recorder.isActive ? "停止录音" : "开始录音")

                Text(recorder.isActive ? "点击停止并保存" : "点击开始录音")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(recorder.isActive ? IOSTheme.coral : .secondary)

                if let err = recorder.errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                        Text(err)
                            .font(.system(size: 12))
                            .multilineTextAlignment(.leading)
                        Spacer()
                        if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                            Button("打开设置") {
                                UIApplication.shared.open(settingsURL)
                            }
                            .font(.system(size: 12, weight: .semibold))
                        }
                    }
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var liveTranscriptCard: some View {
        IOSCard(padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    if recorder.isRecording {
                        Circle()
                            .fill(IOSTheme.coral)
                            .frame(width: 7, height: 7)
                            .opacity(pulse ? 0.35 : 1.0)
                    } else {
                        Image(systemName: "text.bubble")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(IOSTheme.cerulean)
                    }

                    Text(transcriptHeaderTitle)
                        .font(.system(size: 15, weight: .semibold))

                    Spacer()

                    if !controller.liveUtterances.isEmpty {
                        Button {
                            let text = controller.liveUtterances.map {
                                "[\(DayTime.clockString(forMS: $0.startMS))] \($0.text)"
                            }.joined(separator: "\n")
                            UIPasteboard.general.string = text
                            copiedSession = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                copiedSession = false
                            }
                        } label: {
                            Label(copiedSession ? "已复制" : "复制", systemImage: copiedSession ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(IOSTheme.cerulean)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(IOSTheme.ceruleanSoft, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        if !recorder.isActive {
                            Button("清空") {
                                controller.clearSessionTranscript()
                            }
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                            .buttonStyle(.plain)
                        }
                    }
                }

                if let syncNote = controller.lastSyncNote, !recorder.isActive {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11))
                        Text(syncNote)
                            .font(.system(size: 12))
                        Spacer()
                        Button("去时间轴查看 ›") {
                            onOpenTimelineTab()
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(IOSTheme.cerulean)
                        .buttonStyle(.plain)
                    }
                    .foregroundStyle(IOSTheme.mint)
                }

                modelStatusPrompt

                Divider().opacity(0.4)

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if !controller.liveUtterances.isEmpty {
                                ForEach(controller.liveUtterances) { item in
                                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                                        Text(DayTime.clockString(forMS: item.startMS))
                                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                            .foregroundStyle(item.isFinal ? Color.secondary : IOSTheme.cerulean)
                                            .frame(width: 60, alignment: .leading)

                                        Text(item.isFinal ? item.text : "\(item.text)…")
                                            .font(.system(size: 16))
                                            .foregroundStyle(item.isFinal ? Color.primary : IOSTheme.cerulean)
                                            .lineSpacing(4)
                                            .multilineTextAlignment(.leading)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                                Color.clear
                                    .frame(height: 1)
                                    .id("live-bottom")
                            } else if recorder.isActive {
                                VStack(spacing: 8) {
                                    Text("正在聆听，请开始说话…")
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(.primary)
                                    Text("切到其他 App 或锁屏也会在后台持续录音，并自动分段保存。")
                                        .font(.system(size: 13))
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 28)
                            } else if !controller.recentSegmentsPreview.isEmpty {
                                ForEach(controller.recentSegmentsPreview) { seg in
                                    Button {
                                        controller.play(seg)
                                    } label: {
                                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                                            Text(DayTime.clockString(forMS: seg.startMS))
                                                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                                .foregroundStyle(controller.playingSegmentID == seg.id ? IOSTheme.cerulean : .secondary)
                                                .frame(width: 60, alignment: .leading)

                                            Text(seg.displayText)
                                                .font(.system(size: 14.5))
                                                .foregroundStyle(.primary)
                                                .lineSpacing(3)
                                                .multilineTextAlignment(.leading)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                        .padding(.vertical, 3)
                                    }
                                    .buttonStyle(.plain)
                                }
                            } else {
                                VStack(spacing: 8) {
                                    Text("点击上方按钮开始录音，说出的话会实时显示在这里。")
                                        .font(.system(size: 14))
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 32)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .onChange(of: controller.liveUtterances.count) { _, _ in
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo("live-bottom", anchor: .bottom)
                        }
                    }
                    .onChange(of: controller.liveVolatile?.text) { _, _ in
                        proxy.scrollTo("live-bottom", anchor: .bottom)
                    }
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var transcriptHeaderTitle: String {
        if recorder.isActive { return "正在说的话" }
        if !controller.liveUtterances.isEmpty { return "本次录音内容" }
        if !controller.recentSegmentsPreview.isEmpty { return "最近记录" }
        return "实时语音转写"
    }

    @ViewBuilder
    private var modelStatusPrompt: some View {
        switch controller.modelState {
        case .missing:
            HStack(spacing: 8) {
                Text("下载本机中文语音模型后可边录边出字")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("立即下载") {
                    controller.downloadModel()
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(IOSTheme.cerulean, in: Capsule())
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(IOSTheme.ceruleanSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        case .downloading(let progress):
            VStack(alignment: .leading, spacing: 4) {
                Text("正在下载中文离线模型（\(Int(progress * 100))%）…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                ProgressView(value: progress)
                    .tint(IOSTheme.cerulean)
            }
        default:
            EmptyView()
        }
    }

    private func formatElapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }
}

// MARK: - Timeline Tab

private struct IOSTimelineTab: View {
    @ObservedObject var controller: IOSController
    var onOpenRecordTab: () -> Void
    @State private var copiedConvMS: Int64?

    private var totalSentences: Int {
        controller.conversations.reduce(0) { $0 + $1.segments.count }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                IOSBackdrop()

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        dayRibbon
                        statusBanner

                        if controller.failedChunks > 0 {
                            HStack(spacing: 10) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("有 \(controller.failedChunks) 段录音转写失败")
                                        .font(.system(size: 13, weight: .semibold))
                                    if let reason = controller.lastTranscriptionError, !reason.isEmpty {
                                        Text(reason)
                                            .font(.system(size: 12))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer()
                                Button("重试") {
                                    controller.retryFailedTranscriptions()
                                }
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(IOSTheme.cerulean, in: Capsule())
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        if let err = controller.playbackError {
                            HStack(spacing: 8) {
                                Image(systemName: "speaker.slash.fill")
                                Text(err).font(.footnote)
                                Spacer()
                            }
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        if controller.conversations.isEmpty {
                            emptyCard
                        } else {
                            LazyVStack(spacing: 14) {
                                ForEach(controller.conversations, id: \.startMS) { conv in
                                    conversationCard(conv)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 28)
                }
            }
            .navigationTitle(dayTitle(controller.selectedDay))
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                if controller.phoneRecorder.isActive {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            onOpenRecordTab()
                        } label: {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(IOSTheme.coral)
                                    .frame(width: 7, height: 7)
                                Text("录音中 · 返回")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            .foregroundStyle(IOSTheme.coral)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(IOSTheme.coralSoft, in: Capsule())
                        }
                    }
                }
            }
        }
    }

    private var dayRibbon: some View {
        let today = DayTime.dayKey(for: Date())
        let days: [DaySummary] = controller.daySummaries.contains(where: { $0.day == today })
            ? controller.daySummaries
            : [DaySummary(day: today, recordedMS: 0, chunkCount: 0, sentenceCount: 0)] + controller.daySummaries

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(days.prefix(14)) { summary in
                    let selected = controller.selectedDay == summary.day
                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            controller.selectedDay = summary.day
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(shortDayLabel(summary.day))
                                .font(.system(size: 13, weight: selected ? .semibold : .medium))
                            if summary.sentenceCount > 0 {
                                Circle()
                                    .fill(selected ? Color.white.opacity(0.9) : IOSTheme.cerulean.opacity(0.7))
                                    .frame(width: 5, height: 5)
                            }
                        }
                        .foregroundStyle(selected ? .white : .primary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 7)
                        .background(
                            selected
                                ? AnyShapeStyle(IOSTheme.cerulean)
                                : AnyShapeStyle(Color(uiColor: .secondarySystemGroupedBackground)),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var statusBanner: some View {
        IOSCard(padding: 13) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(isAnyRecording ? IOSTheme.coralSoft : IOSTheme.ceruleanSoft)
                        .frame(width: 34, height: 34)
                    Image(systemName: controller.watchSync.watchRecording ? "applewatch.radiowaves.left.and.right" : (controller.phoneRecorder.isRecording ? "mic.fill" : "ear.badge.waveform"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(isAnyRecording ? IOSTheme.coral : IOSTheme.cerulean)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(isAnyRecording
                         ? (controller.watchSync.watchRecording ? "Apple Watch 正在省电录音" : "iPhone 正在后台录音")
                         : "\(controller.conversations.count) 场对话 · \(totalSentences) 句")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)

                    Text(statusSubtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if controller.watchSync.watchBattery >= 0 {
                    HStack(spacing: 3) {
                        Image(systemName: "applewatch")
                            .font(.system(size: 11))
                        Text("\(Int((controller.watchSync.watchBattery * 100).rounded()))%")
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.05), in: Capsule())
                }
            }
        }
    }

    private var isAnyRecording: Bool {
        controller.watchSync.watchRecording || controller.phoneRecorder.isRecording
    }

    private var statusSubtitle: String {
        if controller.isCatchingUpToMac {
            return "正在向 Mac 自动补传离线录音（余 \(controller.unsyncedLocalCount) 块）"
        }
        if controller.lanClient.isMacOnline {
            if controller.lanClient.isMacRecording {
                return "Mac 正在录音 · 重叠时段按时间戳自动整合"
            }
            return "已加密连上 Mac · 新录音自动交由 Mac 处理"
        }
        if !controller.lanClient.isPaired {
            return "未配对 Mac · 仅由 iPhone 本机离线处理"
        }
        if controller.pendingChunks > 0 {
            return "Mac 离线 · iPhone 本机转写中（余 \(controller.pendingChunks) 块）"
        }
        if controller.unsyncedLocalCount > 0 {
            return "Mac 离线 · 本机已处理，回家自动补传 \(controller.unsyncedLocalCount) 块"
        }
        return "Mac 离线 · 由 iPhone 本机离线处理"
    }

    private func conversationCard(_ conv: Conversation) -> some View {
        IOSCard(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text("\(shortClock(conv.startMS)) – \(shortClock(conv.endMS))")
                        .font(.system(size: 15, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.primary)

                    Text(DayTime.durationString(ms: conv.durationMS))
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.05), in: Capsule())

                    Spacer()

                    Button {
                        let text = conv.segments.map { seg in
                            let t = DayTime.clockString(forMS: seg.startMS)
                            if let spk = seg.displaySpeaker { return "[\(t)] \(spk)：\(seg.displayText)" }
                            return "[\(t)] \(seg.displayText)"
                        }.joined(separator: "\n")
                        UIPasteboard.general.string = text
                        copiedConvMS = conv.startMS
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            if copiedConvMS == conv.startMS { copiedConvMS = nil }
                        }
                    } label: {
                        Image(systemName: copiedConvMS == conv.startMS ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(copiedConvMS == conv.startMS ? IOSTheme.cerulean : .secondary)
                            .frame(width: 28, height: 28)
                            .background(Color.primary.opacity(0.05), in: Circle())
                    }
                    .buttonStyle(.plain)
                }

                Divider().opacity(0.45)

                VStack(alignment: .leading, spacing: 10) {
                    ForEach(conv.segments) { seg in
                        sentenceRow(seg)
                    }
                }
            }
        }
    }

    private func sentenceRow(_ seg: SegmentRecord) -> some View {
        let playing = controller.playingSegmentID == seg.id
        return Button {
            controller.play(seg)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Text(DayTime.clockString(forMS: seg.startMS))
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(playing ? IOSTheme.cerulean : .secondary)

                    if let speaker = seg.displaySpeaker {
                        IOSSpeakerPill(id: seg.speakerID, label: speaker)
                    }

                    Spacer()

                    if playing {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(IOSTheme.cerulean)
                    }
                }

                Text(seg.displayText)
                    .font(.system(size: 15.5))
                    .foregroundStyle(.primary)
                    .lineSpacing(3.5)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                playing ? IOSTheme.ceruleanSoft : Color.clear,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("标记为「我」") {
                controller.assignSpeaker(controller.ensureSelfSpeaker(), to: seg)
            }
            Button("复制这句话") {
                UIPasteboard.general.string = seg.displayText
            }
            Button("清除说话人") {
                controller.assignSpeaker(nil, to: seg)
            }
        }
    }

    private var emptyCard: some View {
        IOSCard(padding: 28) {
            VStack(spacing: 10) {
                Image(systemName: "waveform")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(IOSTheme.cerulean.opacity(0.75))
                Text("这一天还没有转写记录")
                    .font(.system(size: 16, weight: .semibold))
                Text("前往底部「录音」页用手机直接录，或在 Apple Watch 上抬腕开录。")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func shortClock(_ ms: Int64) -> String {
        String(DayTime.clockString(forMS: ms).prefix(5))
    }

    private func shortDayLabel(_ day: String) -> String {
        let today = DayTime.dayKey(for: Date())
        if day == today { return "今天" }
        if let ord = DayTime.dayOrdinal(day), DayTime.day(fromOrdinal: ord + 1) == today { return "昨天" }
        let parts = day.split(separator: "-")
        if parts.count == 3, let m = Int(parts[1]), let d = Int(parts[2]) { return "\(m)/\(d)" }
        return day
    }

    private func dayTitle(_ day: String) -> String {
        let today = DayTime.dayKey(for: Date())
        let parts = day.split(separator: "-")
        let md = (parts.count == 3 && Int(parts[1]) != nil && Int(parts[2]) != nil)
            ? "\(Int(parts[1])!)月\(Int(parts[2])!)日"
            : day
        if day == today { return "今天 · \(md)" }
        if let ord = DayTime.dayOrdinal(day), DayTime.day(fromOrdinal: ord + 1) == today { return "昨天 · \(md)" }
        return md
    }
}

// MARK: - Search Tab

private struct IOSSearchTab: View {
    @ObservedObject var controller: IOSController
    @State private var pairingInput = ""
    @State private var pairingError: String?
    @State private var showQRScanner = false

    var body: some View {
        NavigationStack {
            ZStack {
                IOSBackdrop()

                ScrollView {
                    LazyVStack(spacing: 12) {
                        if controller.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            IOSCard(padding: 26) {
                                VStack(spacing: 8) {
                                    Image(systemName: "magnifyingglass")
                                        .font(.system(size: 28, weight: .light))
                                        .foregroundStyle(IOSTheme.cerulean.opacity(0.75))
                                    Text("搜索全部历史原话")
                                        .font(.system(size: 15, weight: .semibold))
                                    Text("支持按关键词跨天检索，点击结果即可回听原音。")
                                        .font(.system(size: 13))
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity)
                            }
                        } else if controller.searchResults.isEmpty {
                            IOSCard(padding: 24) {
                                Text("没有找到包含「\(controller.searchQuery)」的内容")
                                    .font(.system(size: 14))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity)
                            }
                        } else {
                            ForEach(controller.searchResults) { seg in
                                Button {
                                    controller.selectedDay = seg.day
                                    controller.play(seg)
                                } label: {
                                    IOSCard(padding: 14) {
                                        VStack(alignment: .leading, spacing: 6) {
                                            HStack(spacing: 8) {
                                                Text("\(seg.day)  \(DayTime.clockString(forMS: seg.startMS))")
                                                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                                                    .foregroundStyle(.secondary)
                                                if let spk = seg.displaySpeaker {
                                                    IOSSpeakerPill(id: seg.speakerID, label: spk)
                                                }
                                                Spacer()
                                            }
                                            Text(seg.displayText)
                                                .font(.system(size: 15))
                                                .foregroundStyle(.primary)
                                                .multilineTextAlignment(.leading)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
            }
            .searchable(text: $controller.searchQuery, prompt: "搜索说过的话…")
            .onChange(of: controller.searchQuery) { _, _ in controller.runSearch() }
            .navigationTitle("搜索")
        }
    }
}

// MARK: - Device & Sync Tab

private struct IOSDeviceTab: View {
    @ObservedObject var controller: IOSController
    @State private var pairingInput = ""
    @State private var pairingError: String?
    @State private var showQRScanner = false

    var body: some View {
        NavigationStack {
            ZStack {
                IOSBackdrop()

                ScrollView {
                    VStack(spacing: 14) {
                        macRoutingCard
                        watchHeroCard
                        speechModelCard
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
            }
            .navigationTitle("设备与同步")
            .sheet(isPresented: $showQRScanner) {
                QRScannerView { scanned in
                    if controller.lanClient.savePairingCode(scanned) {
                        pairingInput = ""
                        pairingError = nil
                    } else {
                        pairingError = "二维码不是有效的 A-ear 配对码。"
                    }
                }
            }
        }
    }

    private var macRoutingCard: some View {
        let paired = controller.lanClient.isPaired
        let online = controller.lanClient.isMacOnline
        return IOSCard(padding: 18) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(online ? IOSTheme.mint.opacity(0.16) : Color.primary.opacity(0.06))
                            .frame(width: 48, height: 48)
                        Image(systemName: paired ? "lock.desktopcomputer" : "desktopcomputer")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(online ? IOSTheme.mint : .secondary)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(paired ? (online ? "Mac 已加密连接" : "Mac 离线") : "未配对 Mac")
                                .font(.system(size: 16, weight: .semibold))
                            Text(online ? "TLS-PSK 直连" : (paired ? "本机兜底" : "仅本机"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(online ? IOSTheme.mint : .secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(
                                    online ? IOSTheme.mint.opacity(0.14) : Color.primary.opacity(0.06),
                                    in: Capsule()
                                )
                        }
                        if paired {
                            Text(online
                                 ? (controller.lanClient.isMacRecording
                                    ? "指纹 \(controller.lanClient.fingerprint ?? "----") · Mac 正在录音（重叠时段按时间戳智能合并去重，已交由 Mac \(controller.lanClient.offloadedCount) 块）"
                                    : "指纹 \(controller.lanClient.fingerprint ?? "----") · 手表/手机录音经 TLS-PSK 双向加密发往 Mac（已交由 Mac \(controller.lanClient.offloadedCount) 块）")
                                 : (controller.unsyncedLocalCount > 0
                                    ? "已配对指纹 \(controller.lanClient.fingerprint ?? "----") · 有 \(controller.unsyncedLocalCount) 块离线录音待回家自动补传给 Mac"
                                    : "已配对指纹 \(controller.lanClient.fingerprint ?? "----") · 未在同一局域网发现该 Mac，自动由 iPhone 本机离线转写"))
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        } else {
                            Text("粘贴 Mac「设置 → 局域网安全配对」中的配对码后，同 Wi-Fi 下才启用加密直连。")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }

                if paired {
                    HStack {
                        specPill("TLS-PSK 256-bit", icon: "lock.shield.fill")
                        specPill("防伪造/防重放", icon: "checkmark.seal.fill")
                        Spacer()
                        Button("解除配对", role: .destructive) {
                            controller.lanClient.unpair()
                        }
                        .font(.system(size: 13, weight: .medium))
                    }
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        Button {
                            showQRScanner = true
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "qrcode.viewfinder")
                                    .font(.system(size: 16, weight: .semibold))
                                Text("扫码配对 Mac")
                                    .font(.system(size: 14, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(IOSTheme.cerulean, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        HStack(spacing: 8) {
                            TextField("或粘贴 AEAR-XXXX-...", text: $pairingInput)
                                .font(.system(size: 13, design: .monospaced))
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                                .padding(.horizontal, 10)
                                .padding(.vertical, 9)
                                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                            Button("粘贴") {
                                if let pasted = UIPasteboard.general.string {
                                    pairingInput = pasted
                                }
                            }
                            .font(.system(size: 13, weight: .medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 9)
                            .background(IOSTheme.ceruleanSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(IOSTheme.cerulean)
                            .buttonStyle(.plain)
                        }

                        if let pairingError {
                            Text(pairingError)
                                .font(.system(size: 12))
                                .foregroundStyle(.orange)
                        }

                        if !pairingInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button {
                                if controller.lanClient.savePairingCode(pairingInput) {
                                    pairingInput = ""
                                    pairingError = nil
                                } else {
                                    pairingError = "配对码格式不正确，请从 Mac 设置页完整复制。"
                                }
                            } label: {
                                Text("保存配对码并启用加密直连")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(IOSTheme.cerulean)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .background(IOSTheme.ceruleanSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Divider().opacity(0.45)

                VStack(alignment: .leading, spacing: 5) {
                    Toggle("外出用 iCloud 临时邮局接力", isOn: $controller.iCloudInboxEnabled)
                        .font(.system(size: 14, weight: .medium))
                        .tint(IOSTheme.cerulean)
                    Text(controller.iCloudAvailable
                         ? "不在同 Wi-Fi 时自动投递到你个人 iCloud 临时收件箱，家里 Mac 拉取转写后立刻清空云端（已接力 \(controller.iCloudDroppedCount) 块）。"
                         : "当前未登录 iCloud 或未开启 iCloud Drive，外出录音将在回家连上同 Wi-Fi 后由局域网自动补传。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var watchHeroCard: some View {
        IOSCard(padding: 18) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(controller.watchSync.watchRecording ? IOSTheme.coralSoft : IOSTheme.ceruleanSoft)
                            .frame(width: 48, height: 48)
                        Image(systemName: "applewatch")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(controller.watchSync.watchRecording ? IOSTheme.coral : IOSTheme.cerulean)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Apple Watch")
                            .font(.system(size: 17, weight: .semibold))
                        Text(controller.watchSync.watchRecording
                             ? "正在省电后台录音"
                             : (controller.watchSync.isWatchPaired ? "已配对 · 随时抬腕开录" : "等待与 Apple Watch 配对"))
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                HStack(spacing: 8) {
                    specPill("16 kHz AAC", icon: "bolt.fill")
                    specPill("5 分钟分块", icon: "clock")
                    specPill("待传 \(controller.watchSync.watchPendingFiles) 块", icon: "arrow.up.circle")
                }

                Divider().opacity(0.45)

                VStack(alignment: .leading, spacing: 4) {
                    Toggle("手表录音隐私模式", isOn: $controller.watchDiscreetMode)
                        .font(.system(size: 14, weight: .medium))
                        .tint(IOSTheme.cerulean)
                    Text(controller.watchDiscreetMode
                         ? "开启后录音时手表切为纯黑极简时钟（长按 0.8 秒停止，双击打标记），也可在手表底部直接切换。"
                         : "通用模式：录音时显示计时器、停止按钮与打标记按钮。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var speechModelCard: some View {
        IOSCard(padding: 18) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("本机离线中文识别", systemImage: "cpu")
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    if controller.modelState == .ready {
                        Text("已就绪")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(IOSTheme.mint)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3)
                            .background(IOSTheme.mint.opacity(0.14), in: Capsule())
                    }
                }

                switch controller.modelState {
                case .checking:
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在检查本机语音模型…").font(.footnote).foregroundStyle(.secondary)
                    }
                case .ready:
                    Text("所有手表和手机录音都在本机离线转写，不上传云端。当前待转写 \(controller.pendingChunks) 块。")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                case .missing:
                    Text("首次使用需下载 Apple 本机中文语言包，下载后完全离线运行。")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    Button {
                        controller.downloadModel()
                    } label: {
                        Text("下载中文离线模型")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(IOSTheme.cerulean, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                case .downloading(let p):
                    VStack(alignment: .leading, spacing: 6) {
                        Text("正在下载中文离线模型（\(Int(p * 100))%）")
                            .font(.footnote)
                        ProgressView(value: p)
                            .tint(IOSTheme.cerulean)
                    }
                case .error(let msg):
                    Text(msg).font(.footnote).foregroundStyle(.orange)
                }
            }
        }
    }

    private func specPill(_ text: String, icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundStyle(IOSTheme.cerulean)
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.05), in: Capsule())
    }
}
