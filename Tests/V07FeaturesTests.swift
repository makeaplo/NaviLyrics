import Foundation
import XCTest
@testable import NaviLyrics

final class V07FeaturesTests: XCTestCase {
    // MARK: 1. Telemetry & Audio Feature Encoding / Backward Compatibility

    func testListeningSessionRecordCapturesAudioAndPlaybackRateTelemetry() throws {
        let now = Date(timeIntervalSince1970: 1_797_050_000)
        let record = ListeningSessionRecord(
            startedAt: now,
            endedAt: now.addingTimeInterval(95),
            songID: "song-bpm-1",
            title: "Blinding Lights",
            artist: "The Weeknd",
            album: "After Hours",
            durationSeconds: 200,
            playedSeconds: 95,
            sourceContext: .heartbeatMode,
            wasSkipped: true,
            wasCompleted: false,
            networkType: "wifi",
            crossfadeUsed: true,
            bpm: 171,
            bitRate: 1024,
            samplingRate: 44_100,
            bitDepth: 16,
            suffix: "flac",
            genre: "Synthpop",
            year: 2020,
            playbackRate: 1.0,
            seekCount: 2,
            pauseCount: 1,
            skipPositionSeconds: 95.4,
            isHeartbeatMode: true
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(record)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ListeningSessionRecord.self, from: data)

        XCTAssertEqual(decoded.sourceContext, "heartbeat_mode")
        XCTAssertEqual(decoded.bpm, 171)
        XCTAssertEqual(decoded.bitRate, 1024)
        XCTAssertEqual(decoded.samplingRate, 44_100)
        XCTAssertEqual(decoded.bitDepth, 16)
        XCTAssertEqual(decoded.suffix, "flac")
        XCTAssertEqual(decoded.genre, "Synthpop")
        XCTAssertEqual(decoded.year, 2020)
        XCTAssertEqual(decoded.playbackRate, 1.0, accuracy: 0.001)
        XCTAssertEqual(decoded.seekCount, 2)
        XCTAssertEqual(decoded.pauseCount, 1)
        XCTAssertEqual(decoded.skipPositionSeconds ?? -1, 95.4, accuracy: 0.01)
        XCTAssertTrue(decoded.isHeartbeatMode)
    }

    func testListeningSessionRecordDecodesLegacyPayloadWithoutV07Fields() throws {
        let legacyJSON = """
        {
          "id": "legacy-1",
          "startedAt": "2026-12-11T19:32:00Z",
          "endedAt": "2026-12-11T19:35:20Z",
          "songID": "s-old",
          "title": "needy",
          "artist": "Ariana Grande",
          "album": "thank u, next",
          "durationSeconds": 171,
          "playedSeconds": 171,
          "completionRatio": 1.0,
          "hourOfDay": 3,
          "dayOfWeek": 6,
          "isWeekend": false,
          "sourceContext": "album",
          "wasSkipped": false,
          "wasCompleted": true,
          "networkType": "wifi",
          "crossfadeUsed": false
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ListeningSessionRecord.self, from: Data(legacyJSON.utf8))

        XCTAssertEqual(decoded.id, "legacy-1")
        XCTAssertNil(decoded.bpm)
        XCTAssertNil(decoded.bitRate)
        XCTAssertNil(decoded.samplingRate)
        XCTAssertNil(decoded.bitDepth)
        XCTAssertNil(decoded.suffix)
        XCTAssertNil(decoded.genre)
        XCTAssertNil(decoded.year)
        XCTAssertEqual(decoded.playbackRate, 1.0, accuracy: 0.001)
        XCTAssertEqual(decoded.seekCount, 0)
        XCTAssertEqual(decoded.pauseCount, 0)
        XCTAssertNil(decoded.skipPositionSeconds)
        XCTAssertFalse(decoded.isHeartbeatMode)
    }

    func testSongEntryDecodesOpenSubsonicBPMAndAudioMetadata() throws {
        let json = """
        {
          "id": "track-42",
          "title": "Midnight City",
          "artist": "M83",
          "album": "Hurry Up, We're Dreaming",
          "duration": 243,
          "suffix": "flac",
          "bitRate": 980,
          "coverArt": "al-42",
          "bpm": 105,
          "genre": "Electronic",
          "year": 2011,
          "samplingRate": 48000,
          "bitDepth": 24,
          "channelCount": 2
        }
        """
        let entry = try JSONDecoder().decode(SongEntry.self, from: Data(json.utf8))
        XCTAssertEqual(entry.bpm, 105)
        XCTAssertEqual(entry.genre, "Electronic")
        XCTAssertEqual(entry.year, 2011)
        XCTAssertEqual(entry.samplingRate, 48_000)
        XCTAssertEqual(entry.bitDepth, 24)
        XCTAssertEqual(entry.channelCount, 2)
    }

    // MARK: 2. Heartbeat Mode Fallback Selector

    func testHeartbeatFallbackSelectorRespectsExclusionsAndRelaxesOnTinyLibrary() {
        let seed = NowPlayingSong(
            id: "s1",
            title: "Out of Time",
            artist: "The Weeknd",
            album: "Dawn FM",
            duration: 214,
            streamURL: URL(string: "navi-demo://s1")!,
            artworkURL: nil,
            bpm: 93,
            genre: "R&B"
        )
        let catalog = [
            SubsonicSong(id: "s1", title: "Out of Time", artist: "The Weeknd", album: "Dawn FM", duration: 214, suffix: "flac", bitRate: 900, coverArt: nil, isStarred: false, bpm: 93, genre: "R&B"),
            SubsonicSong(id: "s2", title: "Less Than Zero", artist: "The Weeknd", album: "Dawn FM", duration: 211, suffix: "flac", bitRate: 900, coverArt: nil, isStarred: true, bpm: 98, genre: "R&B"),
            SubsonicSong(id: "s3", title: "Die For You", artist: "The Weeknd", album: "Starboy", duration: 260, suffix: "flac", bitRate: 900, coverArt: nil, isStarred: false, bpm: 95, genre: "R&B"),
            SubsonicSong(id: "s4", title: "Cruel Summer", artist: "Taylor Swift", album: "Lover", duration: 178, suffix: "flac", bitRate: 900, coverArt: nil, isStarred: true, bpm: 170, genre: "Pop"),
            SubsonicSong(id: "s5", title: "恋人", artist: "李荣浩", album: "黑马", duration: 245, suffix: "flac", bitRate: 850, coverArt: nil, isStarred: false, bpm: 88, genre: "R&B"),
        ]

        // Normal exclusion: excludes s1 & s4
        let normal = HeartbeatFallbackSelector.selectNextSongs(
            seedSong: seed,
            recentSongs: [seed],
            excludingIDs: ["s1", "s4"],
            catalog: catalog,
            favoriteIDs: ["s2"],
            count: 3
        )
        XCTAssertEqual(normal.count, 3)
        XCTAssertFalse(normal.contains { $0.id == "s1" || $0.id == "s4" })

        // When everything is excluded (tiny catalog), it relaxes exclusions rather than stopping dead
        let relaxed = HeartbeatFallbackSelector.selectNextSongs(
            seedSong: seed,
            recentSongs: [seed],
            excludingIDs: Set(catalog.map(\.id)),
            catalog: catalog,
            favoriteIDs: [],
            count: 2
        )
        XCTAssertEqual(relaxed.count, 2)
        XCTAssertFalse(relaxed.contains { $0.id == "s1" })
    }

    // MARK: 3. PlayerStore Continuous Heartbeat Mode

    @MainActor
    func testPlayerStoreHeartbeatModeAutoReplenishesAndAdvancesAtQueueEnd() async {
        let suiteName = "V07HeartbeatTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PlayerStore(defaults: defaults)
        var replenishCalls = 0
        let song1 = NowPlayingSong(
            id: "hb-1",
            title: "First",
            artist: "Artist A",
            album: "Album A",
            duration: 180,
            streamURL: URL(string: "navi-demo://hb-1")!,
            artworkURL: nil
        )
        let song2 = NowPlayingSong(
            id: "hb-2",
            title: "Second",
            artist: "Artist B",
            album: "Album B",
            duration: 190,
            streamURL: URL(string: "navi-demo://hb-2")!,
            artworkURL: nil
        )
        let song3 = NowPlayingSong(
            id: "hb-3",
            title: "Third",
            artist: "Artist C",
            album: "Album C",
            duration: 200,
            streamURL: URL(string: "navi-demo://hb-3")!,
            artworkURL: nil
        )

        store.onHeartbeatReplenishNeeded = { seed, _, excluded in
            replenishCalls += 1
            if seed.id == "hb-1" && !excluded.contains("hb-2") {
                return [song2]
            }
            return [song3]
        }

        // Load a single-song queue, then enable Heartbeat Mode -> should auto-replenish immediately
        store.load(queue: [song1], startingAt: 0, autoplay: false, source: .heartbeatMode)
        store.setHeartbeatMode(true)
        XCTAssertTrue(store.isHeartbeatModeEnabled)
        XCTAssertTrue(store.canPlayNext)

        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(replenishCalls, 1)
        XCTAssertEqual(store.queue.map(\.id), ["hb-1", "hb-2"])

        // Clear upcoming -> Heartbeat remembers hb-2 was already suggested and fetches fresh hb-3
        store.clearUpcomingQueue()
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(replenishCalls, 2)
        XCTAssertEqual(store.queue.map(\.id), ["hb-1", "hb-3"])

        // Turning off Heartbeat Mode persists the flag
        store.setHeartbeatMode(false)
        XCTAssertFalse(store.isHeartbeatModeEnabled)
        XCTAssertFalse(PlaybackPersistenceStore(defaults: defaults).loadHeartbeatModeEnabled())
    }

    // MARK: 4. Dual-Server Favorites Identity Regression

    @MainActor
    func testFavoritesStoreRefreshAndToggleWorkWithDualServerLANMirrorClient() async {
        let primaryURL = URL(string: "http://100.124.22.25:4533")!
        let lanURL = URL(string: "http://192.168.31.125:4533")!
        let primaryAccount = LibraryIdentity.account(
            serverURL: primaryURL.absoluteString,
            username: "makeapp"
        )

        let transport = StubSubsonicTransport { request in
            if request.url!.path.contains("getStarred2") {
                return [
                    "status": "ok",
                    "starred2": [
                        "song": [
                            ["id": "fav-1", "title": "Blinding Lights", "artist": "The Weeknd"]
                        ]
                    ],
                ]
            }
            return ["status": "ok"]
        }

        let lanClient = SubsonicClient(
            baseURL: lanURL,
            username: "makeapp",
            password: "secret",
            canonicalServerURL: primaryURL,
            transport: transport
        )
        let otherAccountClient = SubsonicClient(
            baseURL: lanURL,
            username: "other_user",
            password: "secret",
            canonicalServerURL: primaryURL,
            transport: transport
        )

        let favorites = FavoritesStore()
        favorites.activate(serverURL: primaryAccount)

        await favorites.refresh(using: lanClient)
        XCTAssertTrue(favorites.hasLoaded)
        XCTAssertEqual(favorites.songs.map(\.id), ["fav-1"])
        XCTAssertTrue(favorites.isFavorite(songID: "fav-1"))

        let newSong = SubsonicSong(
            id: "fav-2",
            title: "Out of Time",
            artist: "The Weeknd",
            album: "Dawn FM",
            duration: 214,
            suffix: "flac",
            bitRate: 900,
            coverArt: nil,
            isStarred: false
        )
        let toggleResult = await favorites.toggle(song: newSong, using: lanClient)
        XCTAssertEqual(toggleResult, true)
        XCTAssertTrue(favorites.isFavorite(songID: "fav-2"))

        // Different account client must still be rejected cleanly.
        let rejected = await favorites.toggle(song: newSong, using: otherAccountClient)
        XCTAssertNil(rejected)
    }
}
