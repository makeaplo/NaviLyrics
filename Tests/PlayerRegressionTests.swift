import AVFoundation
import MediaPlayer
import XCTest
@testable import NaviLyrics

final class PlayerRegressionTests: XCTestCase {
    @MainActor
    func testUnknownDurationRetainsRestoredPositionAndStaysPaused() throws {
        let suite = "PlayerRestore.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = LibraryIdentity.account(serverURL: "https://music.example", username: "alice")
        defaults.set(try JSONSerialization.data(withJSONObject: [
            "serverURL": account,
            "queue": [["id": "a", "title": "A", "artist": "Artist", "album": "Album", "duration": 0]],
            "queueIndex": 0, "progress": 12
        ]), forKey: "lastPlaybackState.v3." + account)
        let player = PlayerStore(defaults: defaults)
        defer { player.reset() }
        XCTAssertTrue(player.restoreLastPlayback(for: account, using: .demo()))
        XCTAssertEqual(player.progress, 12)
        XCTAssertEqual(player.estimatedProgress(), 12)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.isRestoringPlayback)
        XCTAssertTrue(player.canTogglePlayback)
    }

    @MainActor
    func testSectionTailMoveStaysInPreviousAndUpcomingSections() {
        let player = PlayerStore()
        defer { player.reset() }
        player.load(queue: ["a", "b", "c", "d", "e"].map { song($0) }, startingAt: 2, autoplay: false)
        player.moveQueueItems(in: [0, 1], from: IndexSet(integer: 0), to: 2)
        XCTAssertEqual(player.queue.map(\.id), ["b", "a", "c", "d", "e"])
        XCTAssertEqual(player.queueIndex, 2)
        player.moveQueueItems(in: [3, 4], from: IndexSet(integer: 0), to: 2)
        XCTAssertEqual(player.queue.map(\.id), ["b", "a", "c", "e", "d"])
        XCTAssertEqual(player.currentSong?.id, "c")
        XCTAssertEqual(player.queueIndex, 2)
    }

    @MainActor
    func testQueueMoveRefreshesLockScreenCommands() {
        let player = PlayerStore()
        defer { player.reset() }
        player.load(queue: ["a", "b", "c"].map { song($0) }, startingAt: 1, autoplay: false)
        player.moveQueueItem(from: IndexSet(integer: 0), to: 3)
        XCTAssertEqual(player.queueIndex, 0)
        XCTAssertEqual(MPRemoteCommandCenter.shared().previousTrackCommand.isEnabled, player.canPlayPrevious)
        XCTAssertFalse(player.canPlayPrevious)
        XCTAssertEqual(MPRemoteCommandCenter.shared().nextTrackCommand.isEnabled, player.canPlayNext)
    }

    @MainActor
    func testDemoDeliversQualifiedAndCompletedEventsBeforeNextSongWithoutSkipping() {
        let player = PlayerStore()
        defer { player.reset() }
        var events: [PlaybackHistoryEvent] = []
        player.onPlaybackEvent = { events.append($0) }
        player.load(queue: [song("a", duration: 4), song("b")], startingAt: 0)
        for _ in 0..<4 { player.advanceDemoPlayback(by: 1) }
        XCTAssertEqual(events.map(\.kind), [.qualified, .completed])
        XCTAssertEqual(events.map { $0.song.id }, ["a", "a"])
        XCTAssertEqual(player.currentSong?.id, "b")
        XCTAssertTrue(player.isPlaying)
        // Both events arrive synchronously, without a SwiftUI rendering cycle.
    }

    @MainActor
    func testPauseAndSeekDoNotInventListeningTimeOrCompletion() {
        let player = PlayerStore()
        defer { player.reset() }
        var events: [PlaybackHistoryEvent] = []
        player.onPlaybackEvent = { events.append($0) }
        player.load(song: song("a", duration: 120))
        for _ in 0..<5 { player.advanceDemoPlayback(by: 1) }
        player.pause()
        for _ in 0..<60 { player.advanceDemoPlayback(by: 1) }
        XCTAssertEqual(player.progress, 5)
        player.seek(to: 119)
        player.play()
        player.advanceDemoPlayback(by: 1)
        XCTAssertTrue(events.isEmpty)
        XCTAssertFalse(player.isPlaying)
    }

    @MainActor
    func testReplayQualifiesAgainAndRetryDoesNotDuplicateQualifiedEvent() {
        let player = PlayerStore()
        defer { player.reset() }
        var events: [PlaybackHistoryEvent] = []
        player.onPlaybackEvent = { events.append($0) }
        player.load(song: song("a", duration: 8))
        for _ in 0..<4 { player.advanceDemoPlayback(by: 1) }
        player.retryPlayback()
        for _ in 0..<4 { player.advanceDemoPlayback(by: 1) }
        XCTAssertEqual(events.map(\.kind), [.qualified, .completed])
        player.play()
        for _ in 0..<8 { player.advanceDemoPlayback(by: 1) }
        XCTAssertEqual(events.map(\.kind), [.qualified, .completed, .qualified, .completed])
    }

    @MainActor
    func testAllExplicitSongChangesRecordSkipAfterActualListening() {
        let player = PlayerStore()
        defer { player.reset() }
        var events: [PlaybackHistoryEvent] = []
        player.onPlaybackEvent = { events.append($0) }
        player.load(queue: [song("a"), song("b"), song("c")], startingAt: 0)
        for _ in 0..<3 { player.advanceDemoPlayback(by: 1) }
        player.playNext()
        for _ in 0..<3 { player.advanceDemoPlayback(by: 1) }
        player.seek(to: 0) // Previous can now change the song rather than rewinding it.
        player.playPrevious()
        for _ in 0..<3 { player.advanceDemoPlayback(by: 1) }
        player.playQueueItem(at: 2)
        for _ in 0..<3 { player.advanceDemoPlayback(by: 1) }
        player.load(song: song("d"))
        for _ in 0..<3 { player.advanceDemoPlayback(by: 1) }
        player.load(queue: [song("e"), song("f")], startingAt: 0)
        XCTAssertEqual(events.map(\.kind), Array(repeating: .skipped, count: 5))
        XCTAssertEqual(events.map { $0.song.id }, ["a", "b", "a", "c", "d"])
    }

    @MainActor
    func testResolvedMediaDurationUpdatesQueueAndPersistedSnapshot() async throws {
        let suite = "PlayerDuration.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("duration-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSilentAudio(to: url)
        let account = LibraryIdentity.account(serverURL: "https://music.example", username: "alice")
        let player = PlayerStore(defaults: defaults)
        defer { player.reset() }
        _ = player.restoreLastPlayback(for: account, using: .demo())
        player.load(song: NowPlayingSong(id: "a", title: "A", artist: "Artist", album: "Album", duration: 0,
                                        streamURL: url, artworkURL: nil), autoplay: false)
        for _ in 0..<500 where player.duration <= 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.duration, 2, accuracy: 0.01)
        XCTAssertEqual(player.currentSong?.duration ?? 0, 2, accuracy: 0.01)
        player.persistPlaybackState(force: true)
        let data = try XCTUnwrap(defaults.data(forKey: "lastPlaybackState.v3." + account))
        let snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let queue = try XCTUnwrap(snapshot["queue"] as? [[String: Any]])
        XCTAssertEqual(queue.first?["duration"] as? Double, 2)
        player.enqueue([song("b")], afterCurrent: false)
        player.playQueueItem(at: 1)
        XCTAssertEqual(player.queue.first?.duration, 2)
    }

    @MainActor
    func testFailedMediaPreparationDoesNotOverwriteRestoredPosition() async throws {
        let suite = "PlayerFailedRestore.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = LibraryIdentity.account(serverURL: "https://music.example", username: "alice")
        let key = "lastPlaybackState.v3." + account
        let seed = try JSONSerialization.data(withJSONObject: [
            "serverURL": account,
            "queue": [["id": "a", "title": "A", "artist": "Artist", "album": "Album", "duration": 0]],
            "queueIndex": 0, "progress": 12
        ])
        defaults.set(seed, forKey: key)
        let player = PlayerStore(defaults: defaults)
        defer { player.reset() }
        let client = SubsonicClient(baseURL: URL(fileURLWithPath: "/nonexistent-restore-server"),
                                   username: "alice", password: "test")
        XCTAssertTrue(player.restoreLastPlayback(for: account, using: client))
        for _ in 0..<500 where player.playbackErrorMessage == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(player.playbackErrorMessage)
        XCTAssertEqual(player.estimatedProgress(), 12)
        XCTAssertFalse(player.isPlaying)
        player.persistPlaybackState(force: true)
        XCTAssertEqual(defaults.data(forKey: key), seed)
    }

    @MainActor
    func testPauseDuringRetryDoesNotResumeWhenSeekCompletes() async throws {
        let suite = "PlayerRetry.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSilentAudio(to: url)
        let player = PlayerStore(defaults: defaults)
        defer { player.reset() }
        let track = NowPlayingSong(id: "retry", title: "Retry", artist: "", album: "",
                                   duration: 2, streamURL: url, artworkURL: nil)
        player.load(song: track, autoplay: false)
        player.retryPlayback()
        player.pause()
        for _ in 0..<500 where player.isRestoringPlayback {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(player.isRestoringPlayback)
        XCTAssertNil(player.playbackErrorMessage)
        XCTAssertFalse(player.isPlaying)
    }

    @MainActor
    func testSingleSongQueueFinishesWithoutStuckBufferingAndReplaysCleanlyFromZero() async throws {
        let suite = "PlayerSingleSongFinish.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("navilyrics-short-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: audioURL) }
        try writeShortSilentAudio(to: audioURL, frameCount: 3_200) // ~0.4s at 8kHz

        let player = PlayerStore(defaults: defaults)
        defer { player.reset() }
        player.setRepeatMode(.off)

        let track = NowPlayingSong(
            id: "single-track",
            title: "Short Track",
            artist: "Artist",
            album: "Album",
            duration: 0.4,
            streamURL: audioURL,
            artworkURL: nil
        )
        player.load(queue: [track], startingAt: 0, autoplay: true)

        // Wait until the single track plays to end and pauses cleanly.
        for _ in 0..<400 where player.isPlaying {
            try await Task.sleep(for: .milliseconds(15))
        }

        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.isBuffering)

        // Pressing play again must reload cleanly from 0:00 without getting stuck buffering.
        player.play()
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.progress, 0, accuracy: 0.2)
    }

    @MainActor private func writeShortSilentAudio(
        to url: URL,
        frameCount: AVAudioFrameCount
    ) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 8_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        buffer.floatChannelData?[0].initialize(repeating: 0, count: Int(frameCount))
        try file.write(from: buffer)
    }

    @MainActor private func writeSilentAudio(to url: URL) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 8_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000))
        buffer.frameLength = 16_000
        buffer.floatChannelData?[0].initialize(repeating: 0, count: 16_000)
        try file.write(from: buffer)
    }

    @MainActor
    func testRestoringRawHTTPFLACStartsCleanlyFromZeroWithoutColdSeekDesync() throws {
        let suite = "FLACRestore.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = LibraryIdentity.account(serverURL: "https://music.example", username: "alice")
        defaults.set(try JSONSerialization.data(withJSONObject: [
            "serverURL": account,
            "queue": [[
                "id": "flac-1",
                "title": "Lossless Track",
                "artist": "Artist",
                "album": "Album",
                "duration": 230,
                "suffix": "flac",
                "bitRate": 1788,
            ]],
            "queueIndex": 0,
            "progress": 95,
        ]), forKey: "lastPlaybackState.v3." + account)

        let client = SubsonicClient(
            baseURL: URL(string: "https://music.example")!,
            username: "alice",
            password: "secret"
        )
        let player = PlayerStore(defaults: defaults)
        defer { player.reset() }
        XCTAssertTrue(player.restoreLastPlayback(for: account, using: client))
        XCTAssertEqual(player.currentSong?.id, "flac-1")
        XCTAssertEqual(player.progress, 0)
        XCTAssertEqual(player.estimatedProgress(), 0)
        XCTAssertFalse(player.isRestoringPlayback)
        XCTAssertTrue(player.canTogglePlayback)
        XCTAssertFalse(player.isPlaying)
    }

    @MainActor
    func testShuffleTogglePreservesExactOccurrenceForDuplicateSongsAndSurvivesRestart() throws {
        let suite = "ShuffleDuplicate.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = LibraryIdentity.account(serverURL: "https://music.example", username: "alice")
        let client = SubsonicClient(
            baseURL: URL(string: "https://music.example")!,
            username: "alice",
            password: "secret"
        )

        func makeTrack(_ id: String) -> NowPlayingSong {
            NowPlayingSong(
                id: id,
                title: id,
                artist: "Artist",
                album: "Album",
                duration: 180,
                streamURL: URL(fileURLWithPath: "/nonexistent-\(id).m4a"),
                artworkURL: nil,
                suffix: "m4a"
            )
        }

        let firstPlayer = PlayerStore(defaults: defaults)
        defer { firstPlayer.reset() }
        _ = firstPlayer.restoreLastPlayback(for: account, using: client)
        firstPlayer.load(
            queue: [makeTrack("A"), makeTrack("B"), makeTrack("A"), makeTrack("C")],
            startingAt: 2, // Second "A", right before "C"
            autoplay: false
        )
        XCTAssertEqual(firstPlayer.queueIndex, 2)
        XCTAssertEqual(firstPlayer.nextSong?.id, "C")

        firstPlayer.setShuffleEnabled(true)
        XCTAssertEqual(firstPlayer.queueIndex, 0)
        XCTAssertEqual(firstPlayer.currentSong?.id, "A")
        firstPlayer.persistPlaybackState(force: true)

        // Simulate app restart and then turn off shuffle -> must restore exact order and index 2 (second A).
        let restoredPlayer = PlayerStore(defaults: defaults)
        defer { restoredPlayer.reset() }
        XCTAssertTrue(restoredPlayer.isShuffleEnabled)
        XCTAssertTrue(restoredPlayer.restoreLastPlayback(for: account, using: client))
        XCTAssertEqual(restoredPlayer.currentSong?.id, "A")

        restoredPlayer.setShuffleEnabled(false)
        XCTAssertEqual(restoredPlayer.queue.map(\.id), ["A", "B", "A", "C"])
        XCTAssertEqual(restoredPlayer.queueIndex, 2)
        XCTAssertEqual(restoredPlayer.nextSong?.id, "C")
    }

    @MainActor private func song(_ id: String, duration: TimeInterval = 180) -> NowPlayingSong {
        NowPlayingSong(id: id, title: id, artist: "Artist", album: "Album", duration: duration,
                       streamURL: URL(string: "navi-demo://song/\(id)")!, artworkURL: nil)
    }
}
