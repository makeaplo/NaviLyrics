import Foundation
import XCTest
@testable import NaviLyrics

final class PlaybackIntentTests: XCTestCase {
    // Deliberately return even after cancellation, just like a non-cooperative provider.
    @MainActor private final class PendingBatch {
        private let (started, signal) = AsyncStream<Void>.makeStream()
        private let (stream, continuation) = AsyncStream<[NowPlayingSong]>.makeStream()
        func fetch() async -> [NowPlayingSong] {
            signal.yield(())
            signal.finish()
            let reader = Task { @MainActor in
                for await songs in stream { return songs }
                return []
            }
            return await reader.value
        }

        func waitForStart() async {
            for await _ in started { return }
        }

        func deliver(_ songs: [NowPlayingSong]) {
            continuation.yield(songs)
            continuation.finish()
        }
    }

    @MainActor private func withPlayer(
        _ body: (PlayerStore, [NowPlayingSong], PendingBatch) async throws -> Void
    ) async throws {
        let name = "PlaybackIntent.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let player = PlayerStore(defaults: defaults)
        let client = SubsonicClient.demo()
        let songs = client.demoPreviewSongs().map { client.makeNowPlayingSong(from: $0) }
        let batch = PendingBatch()
        defer {
            batch.deliver([])
            player.reset()
            defaults.removePersistentDomain(forName: name)
        }
        player.onHeartbeatReplenishNeeded = { _, _, _ in await batch.fetch() }
        try await body(player, songs, batch)
    }

    @MainActor func testPauseWinsOverPendingNext() async throws {
        try await withPlayer { player, songs, batch in
            player.load(song: songs[0])
            player.setHeartbeatMode(true)
            let request = try XCTUnwrap(player.heartbeatReplenishTask)
            await batch.waitForStart()
            player.playNext()
            player.pause()
            batch.deliver([songs[1]])
            await request.value
            XCTAssertFalse(player.isPlaying)
            XCTAssertEqual(player.currentSong?.id, songs[0].id)
            XCTAssertEqual(player.nextSong?.id, songs[1].id)
        }
    }

    @MainActor func testDelayedBatchCannotAppendToNewPlaylist() async throws {
        try await withPlayer { player, songs, batch in
            player.load(song: songs[0])
            player.setHeartbeatMode(true)
            let request = try XCTUnwrap(player.heartbeatReplenishTask)
            await batch.waitForStart()
            let replacement = Array(songs.suffix(4))
            player.load(queue: replacement, startingAt: 0, source: .playlist)
            batch.deliver([songs[1]])
            await request.value
            XCTAssertEqual(player.queue.map(\.id), replacement.map(\.id))
            XCTAssertFalse(player.isHeartbeatReplenishing)
        }
    }

    @MainActor func testCancelledRequestDoesNotConsumeNewRequestAfterReenable() async throws {
        try await withPlayer { player, songs, old in
            player.load(song: songs[0])
            player.setHeartbeatMode(true)
            let first = try XCTUnwrap(player.heartbeatReplenishTask)
            await old.waitForStart()
            player.setHeartbeatMode(false)
            let fresh = PendingBatch()
            defer { fresh.deliver([]) }
            player.onHeartbeatReplenishNeeded = { _, _, _ in await fresh.fetch() }
            player.setHeartbeatMode(true)
            let second = try XCTUnwrap(player.heartbeatReplenishTask)
            player.playNext()
            old.deliver([songs[1]])
            await first.value
            XCTAssertTrue(player.isHeartbeatReplenishing)
            XCTAssertEqual(player.queue.count, 1)
            fresh.deliver([songs[2]])
            await second.value
            XCTAssertEqual(player.currentSong?.id, songs[2].id)
            XCTAssertTrue(player.isPlaying)
        }
    }

    @MainActor func testPrefetchCanAdvanceAfterReachingLastTrackInSameQueue() async throws {
        try await withPlayer { player, songs, batch in
            player.load(queue: Array(songs.prefix(2)), startingAt: 0)
            player.setHeartbeatMode(true)
            let request = try XCTUnwrap(player.heartbeatReplenishTask)
            await batch.waitForStart()
            player.playNext()
            player.advanceDemoPlayback(by: songs[1].duration)
            batch.deliver([songs[2]])
            await request.value
            XCTAssertEqual(player.currentSong?.id, songs[2].id)
            XCTAssertTrue(player.isPlaying)
        }
    }

    @MainActor func testSelectingCurrentQueueEntryKeepsPositionAndPause() async throws {
        try await withPlayer { player, songs, _ in
            player.load(queue: [songs[0], songs[1], songs[0]], startingAt: 0)
            player.advanceDemoPlayback(by: 65)
            player.pause()
            player.playQueueItem(at: 0)
            XCTAssertEqual(player.progress, 65, accuracy: 0.5)
            XCTAssertFalse(player.isPlaying)
            player.playQueueItem(at: 2)
            XCTAssertEqual(player.queueIndex, 2)
            XCTAssertTrue(player.isPlaying)
        }
    }

    @MainActor func testHistoryPreservesFLACFormatAcrossSparseUpdatesAndRestart() throws {
        let suite = "PlaybackMetadata.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = ListeningHistoryStore(defaults: defaults)
        let client = SubsonicClient.demo()
        let original = try XCTUnwrap(client.demoPreviewSongs().first { $0.suffix == "flac" })
        let track = client.makeNowPlayingSong(from: original)
        let past = Date().addingTimeInterval(-10 * 86_400)
        history.record(.init(song: track, playedAt: past), for: client.accountIdentity)
        let sparse = NowPlayingSong(id: track.id, title: track.title, artist: track.artist, album: track.album,
                                    duration: track.duration, streamURL: track.streamURL, artworkURL: nil)
        history.record(.init(song: sparse, playedAt: past), for: client.accountIdentity)
        let restored = ListeningHistoryStore(defaults: defaults)
        restored.activate(serverURL: client.accountIdentity)
        XCTAssertEqual(restored.items.first?.suffix, "flac")
        XCTAssertEqual(restored.items.first?.bitRate, original.bitRate)
        XCTAssertEqual(restored.items.first?.artworkIdentifier, original.coverArt)
        let rediscovered = HomeDiscoveryEngine.rediscoverTracks(history: restored.items, favorites: [])
        XCTAssertEqual(rediscovered.items.first?.suffix, "flac")
        let favorite = HomeDiscoveryEngine.rediscoverTracks(history: [], favorites: [original])
        XCTAssertEqual(favorite.items.first?.bitRate, original.bitRate)
        let legacy = Data(#"{"id":"1","title":"T","artist":"A","album":"B","duration":12,"lastPlayedAt":0,"playCount":2}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(ListeningHistoryItem.self, from: legacy).suffix)
    }
}
