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

    @MainActor func testClearHeartbeatStopsEvenWithRepeatAndInvalidatesHomeFill() async throws {
        try await withPlayer { player, songs, _ in
            player.load(queue: Array(songs.prefix(5)), startingAt: 1, source: .heartbeatMode)
            player.setHeartbeatMode(true)
            player.setRepeatMode(.all)
            let homeFillIntent = player.playbackIntentRevision
            player.clearUpcomingQueue()
            XCTAssertNotEqual(homeFillIntent, player.playbackIntentRevision)
            XCTAssertNil(player.nextSong, "Do not preload or crossfade to the first track")
            player.setRepeatMode(.one)
            player.advanceDemoPlayback(by: player.duration + 1)
            XCTAssertFalse(player.isPlaying)
            XCTAssertEqual(player.currentSong?.id, songs[1].id)
        }
    }

    @MainActor func testRefreshKeepsManualEntriesAndDoesNotSendUnplayedContext() async throws {
        try await withPlayer { player, songs, batch in
            var recentIDs: [String] = []
            player.onHeartbeatReplenishNeeded = { _, recent, _ in
                recentIDs = recent.map(\.id)
                return await batch.fetch()
            }
            player.load(queue: Array(songs.prefix(4)), startingAt: 0, source: .heartbeatMode)
            player.setHeartbeatMode(true)
            player.enqueue([songs[1]], afterCurrent: true)
            player.enqueue([songs[4]], afterCurrent: false)
            let before = player.queue
            player.refreshHeartbeatUpcoming()
            let task = try XCTUnwrap(player.heartbeatReplenishTask)
            await batch.waitForStart()
            XCTAssertEqual(player.queue, before)
            XCTAssertTrue(recentIDs.isEmpty)
            batch.deliver([songs[5]])
            await task.value
            XCTAssertEqual(player.queue.map(\.id), [0, 1, 4, 5].map { songs[$0].id })
        }
    }

    @MainActor func testFailedRefreshRetainsExistingQueue() async throws {
        try await withPlayer { player, songs, batch in
            player.load(queue: Array(songs.prefix(4)), startingAt: 0, source: .heartbeatMode)
            player.setHeartbeatMode(true)
            let before = player.queue
            player.refreshHeartbeatUpcoming()
            let task = try XCTUnwrap(player.heartbeatReplenishTask)
            await batch.waitForStart()
            batch.deliver([])
            await task.value
            XCTAssertEqual(player.queue.map(\.id), before.map(\.id))
        }
    }

    @MainActor func testReplenishmentContextExcludesUpcomingAndUnheardEntries() async throws {
        try await withPlayer { player, songs, _ in
            var recentIDs: [String] = []
            player.onHeartbeatReplenishNeeded = { _, recent, _ in
                recentIDs = recent.map(\.id)
                return []
            }
            player.load(queue: Array(songs.prefix(4)), startingAt: 0, source: .playlist)
            for _ in 0..<31 { player.advanceDemoPlayback(by: 1) }
            player.playNext()
            player.setHeartbeatMode(true)
            let task = try XCTUnwrap(player.heartbeatReplenishTask)
            await task.value
            XCTAssertEqual(recentIDs, [songs[0].id])
        }
    }

    @MainActor func testRestoreRetainsSourceAndSeparatesManualCopies() async throws {
        let name = "HeartbeatRestore.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let client = SubsonicClient.demo()
        let songs = client.demoPreviewSongs().map { client.makeNowPlayingSong(from: $0) }
        let ids = [UUID(), UUID(), UUID()]
        let store = PlaybackPersistenceStore(defaults: defaults)
        store.saveSnapshot(account: name, queue: [songs[0], songs[1], songs[1]], queueEntryIDs: ids,
                           queueIndex: 0, resolvedDuration: 180, progress: 1, queueRevision: "abc",
                           source: .heartbeatMode, recommendedEntryIDs: [ids[0], ids[2]])
        let snapshot = try XCTUnwrap(store.loadRestoredState(for: name, using: client))
        XCTAssertEqual(snapshot.source, .heartbeatMode)
        XCTAssertEqual(snapshot.recommendedEntryIDs, [ids[0], ids[2]])
        let oldKey = try XCTUnwrap(defaults.dictionaryRepresentation().keys.first { $0.hasSuffix(name) })
        let data = try XCTUnwrap(defaults.data(forKey: oldKey))
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["recommendedEntryIDs", "source", "heartbeatPausedAfterClear"] { legacy.removeValue(forKey: key) }
        defaults.set(try JSONSerialization.data(withJSONObject: legacy), forKey: oldKey)
        let restored = try XCTUnwrap(store.loadRestoredState(for: name, using: client))
        XCTAssertEqual(restored.source, .restore)
        XCTAssertTrue(restored.recommendedEntryIDs.isEmpty)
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

    @MainActor func testEnablingHeartbeatReplacesPassiveAllSongsTailAndSeedsFromCurrentTrack() async throws {
        try await withPlayer { player, songs, _ in
            guard songs.count >= 6 else { return }
            var capturedSeedID: String?
            var capturedExcluded: Set<String> = []
            player.onHeartbeatReplenishNeeded = { seed, _, excluded in
                capturedSeedID = seed.id
                capturedExcluded = excluded
                // Intentionally return tracks that were sitting inside the passive A-Z tail.
                return [songs[4], songs[2]]
            }

            player.load(queue: Array(songs.prefix(6)), startingAt: 0, autoplay: false, source: .allSongs)
            player.setHeartbeatMode(true)
            let task = try XCTUnwrap(player.heartbeatReplenishTask)
            await task.value

            XCTAssertEqual(capturedSeedID, songs[0].id, "Should seed from currently playing track, not end of passive A-Z tail")
            XCTAssertTrue(capturedExcluded.contains(songs[0].id))
            XCTAssertFalse(capturedExcluded.contains(songs[4].id), "Passive tail being replaced must not exclude fresh Heartbeat picks")
            XCTAssertEqual(player.queue.map(\.id), [songs[0].id, songs[4].id, songs[2].id])
        }
    }

    @MainActor func testRefreshHeartbeatFromAllSongsPreservesExplicitManualNextAndReplacesPassiveTail() async throws {
        try await withPlayer { player, songs, _ in
            guard songs.count >= 6 else { return }
            var capturedSeedID: String?
            player.onHeartbeatReplenishNeeded = { seed, _, _ in
                capturedSeedID = seed.id
                return [songs[5], songs[1]]
            }

            player.load(queue: Array(songs.prefix(6)), startingAt: 0, autoplay: false, source: .allSongs)
            player.enqueue([songs[3]], afterCurrent: true)
            player.setHeartbeatMode(true)
            let task = try XCTUnwrap(player.heartbeatReplenishTask)
            await task.value

            XCTAssertEqual(capturedSeedID, songs[3].id, "Should continue from the last explicit manual insert")
            XCTAssertEqual(player.queue.map(\.id), [songs[0].id, songs[3].id, songs[5].id, songs[1].id])
        }
    }

    @MainActor func testLoadingAllSongsWhileHeartbeatAlreadyOnReplacesAlphabeticalTailImmediately() async throws {
        try await withPlayer { player, songs, _ in
            guard songs.count >= 6 else { return }
            var capturedSeedID: String?
            player.onHeartbeatReplenishNeeded = { seed, _, _ in
                capturedSeedID = seed.id
                return [songs[5], songs[3]]
            }

            player.setHeartbeatMode(true)
            player.load(queue: Array(songs.prefix(6)), startingAt: 1, autoplay: false, source: .allSongs)
            let task = try XCTUnwrap(player.heartbeatReplenishTask)
            await task.value

            XCTAssertEqual(capturedSeedID, songs[1].id)
            XCTAssertEqual(player.currentSong?.id, songs[1].id)
            XCTAssertEqual(
                Array(player.queue.dropFirst(1)).map(\.id),
                [songs[1].id, songs[5].id, songs[3].id]
            )
        }
    }
}
