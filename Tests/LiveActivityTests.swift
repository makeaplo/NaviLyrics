import XCTest
@testable import NaviLyrics

final class LiveActivityTests: XCTestCase {
    @MainActor
    func testPlayingStateIncludesSmoothTimerIntervalAndCompactPayload() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let song = NowPlayingSong(
            id: "song-42",
            title: String(repeating: "Long Title ", count: 20),
            artist: String(repeating: "Long Artist ", count: 20),
            album: "Midnight Signals",
            duration: 240,
            streamURL: URL(string: "navi-demo://song/42")!,
            artworkURL: nil
        )
        let line = LyricLine(
            time: 30,
            duration: 5,
            text: String(repeating: "这是一句非常非常长的实时歌词内容 ", count: 15),
            translation: String(repeating: "Very long translated lyric line ", count: 10)
        )

        let state = LiveActivityManager.makeContentState(
            song: song,
            isPlaying: true,
            progress: 45,
            duration: 240,
            activeLine: line,
            showsTranslation: true,
            artworkFileName: "cover-song42.jpg",
            now: now
        )

        XCTAssertTrue(state.isPlaying)
        XCTAssertEqual(state.playbackStartDate, now.addingTimeInterval(-45))
        XCTAssertEqual(state.playbackEndDate, now.addingTimeInterval(195))
        XCTAssertLessThanOrEqual(state.title.count, 80)
        XCTAssertLessThanOrEqual(state.artist.count, 80)
        XCTAssertLessThanOrEqual(state.currentLyric?.count ?? 0, 120)
        XCTAssertLessThanOrEqual(state.secondaryLyric?.count ?? 0, 100)

        // ActivityKit imposes a strict 4 KB payload ceiling; stay well under 2 KB.
        let encoded = try JSONEncoder().encode(state)
        XCTAssertLessThan(encoded.count, 2_048)
    }

    @MainActor
    func testPausedStateOmitsTimerIntervalAndRespectsTranslationToggle() {
        let song = NowPlayingSong(
            id: "song-1",
            title: "First Light",
            artist: "NaviLyrics Studio",
            album: "Midnight Signals",
            duration: 180,
            streamURL: URL(string: "navi-demo://song/1")!,
            artworkURL: nil
        )
        let line = LyricLine(
            time: 10,
            duration: 4,
            text: "City lights are waking slowly",
            translation: "城市灯火慢慢醒来"
        )

        let state = LiveActivityManager.makeContentState(
            song: song,
            isPlaying: false,
            progress: 12.5,
            duration: 180,
            activeLine: line,
            showsTranslation: false,
            artworkFileName: nil
        )

        XCTAssertFalse(state.isPlaying)
        XCTAssertNil(state.playbackStartDate)
        XCTAssertNil(state.playbackEndDate)
        XCTAssertEqual(state.progress, 12.5)
        XCTAssertEqual(state.currentLyric, "City lights are waking slowly")
        XCTAssertNil(state.secondaryLyric)
    }

    @MainActor
    func testActionBridgeDispatchesAllPlaybackCommands() {
        let bridge = LiveActivityActionBridge.shared
        let previousHandler = bridge.handler
        defer { bridge.handler = previousHandler }

        var received: [LiveActivityPlaybackCommand] = []
        bridge.handler = { received.append($0) }

        bridge.perform(.previousTrack)
        bridge.perform(.togglePlayPause)
        bridge.perform(.nextTrack)

        XCTAssertEqual(received, [.previousTrack, .togglePlayPause, .nextTrack])
    }

    @MainActor
    func testLiveActivityPreferenceDefaultsToEnabledAndPersists() throws {
        let suite = "LiveActivityPreference.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = AppSettings(defaults: defaults)
        XCTAssertTrue(first.liveActivityEnabled)
        first.liveActivityEnabled = false

        let restored = AppSettings(defaults: defaults)
        XCTAssertFalse(restored.liveActivityEnabled)
    }
}
