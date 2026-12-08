import AearCore
import SwiftUI

/// Floating Liquid Glass playback capsule at the bottom of the timeline.
struct PlaybackCapsule: View {
    @ObservedObject var player: ChunkPlayer
    @State private var isDragging = false
    @State private var dragFraction: Double = 0

    var body: some View {
        if player.segment != nil {
            HStack(spacing: 12) {
                Button { player.skip(seconds: -10) } label: {
                    Text("-10s")
                        .font(AearFont.metaMedium)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .buttonStyle(.plain)
                .help("后退 10 秒")

                Button { player.togglePause() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.space, modifiers: [])
                .help(player.isPlaying ? "暂停" : "继续")

                Button { player.skip(seconds: 10) } label: {
                    Text("+10s")
                        .font(AearFont.metaMedium)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .buttonStyle(.plain)
                .help("前进 10 秒")

                Slider(
                    value: Binding(
                        get: { isDragging ? dragFraction : player.progress },
                        set: { value in
                            dragFraction = value
                            player.seek(toFraction: value)
                        }
                    ),
                    in: 0...1,
                    onEditingChanged: { editing in
                        isDragging = editing
                        if !editing {
                            player.seek(toFraction: dragFraction)
                        }
                    }
                )
                .tint(AearTheme.cerulean)
                .frame(minWidth: 140, maxWidth: 220)

                Button { player.cycleRate() } label: {
                    Text(player.rateLabel)
                        .font(AearFont.metaMedium)
                        .monospacedDigit()
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(AearTheme.ceruleanSoft, in: Capsule())
                        .foregroundStyle(AearTheme.cerulean)
                }
                .buttonStyle(.plain)
                .help("切换播放倍速")

                Text(DayTime.clockString(forMS: player.heardMS))
                    .font(AearFont.mono)
                    .foregroundStyle(.secondary)

                Button { player.stop() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("关闭播放器")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(AearTheme.glassBorder, lineWidth: 1))
            .shadow(color: Color.black.opacity(0.12), radius: 16, x: 0, y: 6)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
