import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

struct NaviLyricsLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NaviLyricsLiveActivityAttributes.self) { context in
            LockScreenLiveActivityView(state: context.state)
                .activityBackgroundTint(Color.black.opacity(0.84))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(NaviLyricsLiveActivityFormatting.deepLinkURL)
        } dynamicIsland: { context in
            let state = context.state
            let accent = NaviLyricsLiveActivityFormatting.accentColor(hue: state.accentHue)

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    LiveActivityArtworkTile(
                        fileName: state.artworkFileName,
                        hue: state.accentHue,
                        size: 46,
                        cornerRadius: 10
                    )
                    .padding(.leading, 2)
                }

                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(state.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(state.artist.isEmpty ? state.album : state.artist)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.7))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 4) {
                        Image(systemName: state.isPlaying ? "waveform" : "pause.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(accent)
                        LiveActivityElapsedTimeLabel(state: state)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.68))
                    }
                    .padding(.trailing, 2)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 8) {
                        LiveActivityLyricBlock(state: state, alignment: .center)
                        LiveActivityProgressBar(state: state, accent: accent)
                        LiveActivityControlsRow(
                            isPlaying: state.isPlaying,
                            compact: false
                        )
                    }
                    .padding(.top, 4)
                }
            } compactLeading: {
                LiveActivityArtworkTile(
                    fileName: state.artworkFileName,
                    hue: state.accentHue,
                    size: 22,
                    cornerRadius: 6
                )
            } compactTrailing: {
                Image(systemName: state.isPlaying ? "waveform" : "pause.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(accent)
                    .padding(.trailing, 2)
            } minimal: {
                Image(systemName: state.isPlaying ? "waveform" : "music.note")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(accent)
            }
            .widgetURL(NaviLyricsLiveActivityFormatting.deepLinkURL)
            .keylineTint(accent)
        }
    }
}

// MARK: - 锁屏实时活动横幅

private struct LockScreenLiveActivityView: View {
    let state: NaviLyricsLiveActivityAttributes.ContentState

    private var accent: Color {
        NaviLyricsLiveActivityFormatting.accentColor(hue: state.accentHue)
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                LiveActivityArtworkTile(
                    fileName: state.artworkFileName,
                    hue: state.accentHue,
                    size: 46,
                    cornerRadius: 10
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(state.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                LiveActivityControlsRow(
                    isPlaying: state.isPlaying,
                    compact: true
                )
            }

            if state.currentLyric != nil {
                LiveActivityLyricBlock(state: state, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(accent.opacity(0.16))
                    )
            }

            VStack(spacing: 4) {
                LiveActivityProgressBar(state: state, accent: accent)
                HStack {
                    LiveActivityElapsedTimeLabel(state: state)
                    Spacer()
                    Text(
                        state.duration > 0
                            ? NaviLyricsLiveActivityFormatting.timeString(state.duration)
                            : "--:--"
                    )
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white.opacity(0.6))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background {
            LinearGradient(
                colors: [
                    accent.opacity(0.24),
                    Color.black.opacity(0.92),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    private var subtitle: String {
        [state.artist, state.album]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}

// MARK: - 共享子视图

private struct LiveActivityArtworkTile: View {
    let fileName: String?
    let hue: Double
    let size: CGFloat
    let cornerRadius: CGFloat

    var body: some View {
        Group {
            if let uiImage = NaviLyricsLiveActivityArtworkStore.loadThumbnail(
                fileName: fileName
            ) {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
            } else {
                LinearGradient(
                    colors: [
                        Color(hue: hue, saturation: 0.72, brightness: 0.82),
                        Color(hue: (hue + 0.08).truncatingRemainder(dividingBy: 1), saturation: 0.64, brightness: 0.42),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .overlay {
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.44, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(.white.opacity(0.16), lineWidth: 0.5)
        }
    }
}

private struct LiveActivityLyricBlock: View {
    let state: NaviLyricsLiveActivityAttributes.ContentState
    let alignment: HorizontalAlignment

    var body: some View {
        VStack(alignment: alignment, spacing: 2) {
            if let lyric = state.currentLyric, !lyric.isEmpty {
                Text(lyric)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(alignment == .center ? .center : .leading)
                if let secondary = state.secondaryLyric, !secondary.isEmpty {
                    Text(secondary)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                        .multilineTextAlignment(alignment == .center ? .center : .leading)
                }
            } else {
                Text(state.isPlaying ? "正在播放" : "已暂停")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            }
        }
    }
}

private struct LiveActivityProgressBar: View {
    let state: NaviLyricsLiveActivityAttributes.ContentState
    let accent: Color

    var body: some View {
        Group {
            if state.isPlaying,
               let start = state.playbackStartDate,
               let end = state.playbackEndDate,
               end > start {
                ProgressView(
                    timerInterval: start...end,
                    countsDown: false
                ) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
                .progressViewStyle(.linear)
            } else {
                ProgressView(
                    value: min(max(state.progress, 0), max(state.duration, 1)),
                    total: max(state.duration, 1)
                )
                .progressViewStyle(.linear)
            }
        }
        .tint(accent)
        .frame(height: 4)
    }
}

private struct LiveActivityElapsedTimeLabel: View {
    let state: NaviLyricsLiveActivityAttributes.ContentState

    var body: some View {
        if state.isPlaying,
           let start = state.playbackStartDate,
           let end = state.playbackEndDate,
           end > start {
            Text(timerInterval: start...end, countsDown: false)
                .multilineTextAlignment(.trailing)
        } else {
            Text(NaviLyricsLiveActivityFormatting.timeString(state.progress))
        }
    }
}

private struct LiveActivityControlsRow: View {
    let isPlaying: Bool
    let compact: Bool

    var body: some View {
        HStack(spacing: compact ? 8 : 26) {
            Button(intent: PreviousTrackLiveActivityIntent()) {
                Image(systemName: "backward.fill")
                    .font(.system(size: compact ? 13 : 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: compact ? 28 : 34, height: compact ? 28 : 34)
            }
            .buttonStyle(.plain)

            Button(intent: TogglePlaybackLiveActivityIntent()) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: compact ? 15 : 18, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: compact ? 32 : 38, height: compact ? 32 : 38)
                    .background(Circle().fill(.white))
            }
            .buttonStyle(.plain)

            Button(intent: NextTrackLiveActivityIntent()) {
                Image(systemName: "forward.fill")
                    .font(.system(size: compact ? 13 : 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: compact ? 28 : 34, height: compact ? 28 : 34)
            }
            .buttonStyle(.plain)
        }
    }
}
