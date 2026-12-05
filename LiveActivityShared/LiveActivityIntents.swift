import AppIntents
import Foundation

nonisolated enum LiveActivityPlaybackCommand: String, Sendable {
    case togglePlayPause
    case previousTrack
    case nextTrack
}

/// In-process command receiver wired by NaviLyricsApp when the app starts.
/// Because the intents below conform to `LiveActivityIntent` and `AudioPlaybackIntent`,
/// iOS executes `perform()` inside the running app process without bringing the UI to foreground.
@MainActor
final class LiveActivityActionBridge {
    static let shared = LiveActivityActionBridge()

    var handler: (@MainActor (LiveActivityPlaybackCommand) -> Void)?

    func perform(_ command: LiveActivityPlaybackCommand) {
        handler?(command)
    }
}

struct TogglePlaybackLiveActivityIntent: LiveActivityIntent, AudioPlaybackIntent {
    nonisolated static let title: LocalizedStringResource = "播放或暂停"
    nonisolated static let description = IntentDescription("切换 NaviLyrics 当前歌曲的播放或暂停状态")
    nonisolated static let openAppWhenRun = false

    nonisolated init() {}

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            LiveActivityActionBridge.shared.perform(.togglePlayPause)
        }
        return .result()
    }
}

struct PreviousTrackLiveActivityIntent: LiveActivityIntent, AudioPlaybackIntent {
    nonisolated static let title: LocalizedStringResource = "上一首"
    nonisolated static let description = IntentDescription("切换到 NaviLyrics 播放队列中的上一首歌曲")
    nonisolated static let openAppWhenRun = false

    nonisolated init() {}

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            LiveActivityActionBridge.shared.perform(.previousTrack)
        }
        return .result()
    }
}

struct NextTrackLiveActivityIntent: LiveActivityIntent, AudioPlaybackIntent {
    nonisolated static let title: LocalizedStringResource = "下一首"
    nonisolated static let description = IntentDescription("切换到 NaviLyrics 播放队列中的下一首歌曲")
    nonisolated static let openAppWhenRun = false

    nonisolated init() {}

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            LiveActivityActionBridge.shared.perform(.nextTrack)
        }
        return .result()
    }
}
