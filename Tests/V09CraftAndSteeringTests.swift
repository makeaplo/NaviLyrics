import Foundation
import XCTest
@testable import NaviLyrics

final class V09CraftAndSteeringTests: XCTestCase {
    // MARK: 1. M2 Artist Portrait URL Filtering & Subsonic getArtistInfo2

    @MainActor
    func testArtistInfoFiltersLastFMPlaceholderAndCleansBiography() async throws {
        let placeholder = URL(string: "https://lastfm.freetls.fastly.net/i/u/300x300/2a96cbd8b46e442fc41c2b86b821562f.png")!
        let realPortrait = URL(string: "https://images.example.com/artists/jay-chou-large.jpg")!

        let infoWithOnlyPlaceholder = SubsonicArtistInfo(
            biography: "周杰伦简介 <a href=\"https://www.last.fm/music/Jay\">Read more on Last.fm</a>",
            smallImageURL: placeholder,
            mediumImageURL: placeholder,
            largeImageURL: placeholder
        )
        XCTAssertNil(infoWithOnlyPlaceholder.preferredPortraitURL)
        XCTAssertEqual(
            SubsonicArtistInfo.cleanedBiography(infoWithOnlyPlaceholder.biography),
            "周杰伦简介"
        )

        let infoWithPortrait = SubsonicArtistInfo(
            biography: nil,
            smallImageURL: placeholder,
            mediumImageURL: realPortrait,
            largeImageURL: placeholder
        )
        XCTAssertEqual(infoWithPortrait.preferredPortraitURL, realPortrait)

        let transport = MockArtistInfoTransport()
        let client = SubsonicClient(
            baseURL: URL(string: "http://192.168.1.10:4533")!,
            username: "demo",
            password: "pw",
            transport: transport
        )
        let fetched = try await client.artistInfo(id: "ar-1")
        XCTAssertEqual(fetched.preferredPortraitURL?.absoluteString, "https://cdn.example.com/ar-1-large.jpg")
        XCTAssertEqual(fetched.biography, "华语流行唱作人。")
    }

    // MARK: 2. M2 Artist Top 5 Songs Ranking

    func testArtistTopSongsRanksByPlaysCompletionsAndFavorites() {
        let songs = [
            makeSong(id: "s1", title: "冷门曲", artist: "周杰伦", bpm: 95),
            makeSong(id: "s2", title: "最后的战役", artist: "周杰伦", bpm: 88),
            makeSong(id: "s3", title: "半岛铁盒", artist: "周杰伦", bpm: 86, isStarred: true),
            makeSong(id: "s4", title: "晴天", artist: "周杰伦", bpm: 136),
            makeSong(id: "s5", title: "暗号", artist: "周杰伦", bpm: 89),
            makeSong(id: "s6", title: "安静", artist: "周杰伦", bpm: 82),
        ]
        let now = Date()
        let behaviorByID: [String: PlaybackBehaviorSummary] = [
            "s2": makeBehavior(for: songs[1], plays: 10, completions: 9, lastPlayedAt: now),
            "s4": makeBehavior(for: songs[3], plays: 5, completions: 4, lastPlayedAt: now),
            "s5": makeBehavior(for: songs[4], plays: 2, completions: 1, lastPlayedAt: now),
        ]
        let ranked = ArtistView.rankTopSongs(
            songs: songs + [songs[1]], // duplicate should be deduplicated
            behaviorByID: behaviorByID,
            historyByID: [:],
            favoriteIDs: ["s3"],
            limit: 5
        )
        XCTAssertEqual(ranked.count, 5)
        XCTAssertEqual(ranked[0].song.id, "s2")
        XCTAssertEqual(ranked[0].playCount, 10)
        XCTAssertEqual(ranked[1].song.id, "s4")
        XCTAssertEqual(ranked[2].song.id, "s5")
        XCTAssertEqual(ranked[3].song.id, "s3")
        XCTAssertTrue(ranked[3].isFavorite)
    }

    // MARK: 3. M4 Spotify-Style Local AudioMuse Acoustic Steering

    func testAudioMuseSteeringPresetsDistinctlyRerankChillEnergyAndFresh() {
        let now = Date(timeIntervalSince1970: 1_797_100_000)
        let seedSong = NowPlayingSong(
            id: "seed",
            title: "Seed Track",
            artist: "Seed Artist",
            album: "Seed Album",
            duration: 210,
            streamURL: URL(string: "navi-demo://seed")!,
            artworkURL: nil,
            bpm: 100
        )

        let calmA = makeSong(id: "calm-a", title: "Midnight Rain", artist: "Calm Artist A", bpm: 74)
        let calmB = makeSong(id: "calm-b", title: "Soft Tide", artist: "Calm Artist B", bpm: 78)
        let hypeA = makeSong(id: "hype-a", title: "Neon Rush", artist: "Hype Artist A", bpm: 138)
        let hypeB = makeSong(id: "hype-b", title: "Pulse Drive", artist: "Hype Artist B", bpm: 156)
        let freshGem = makeSong(id: "fresh-1", title: "Hidden Gem", artist: "New Artist", bpm: 98)
        let catalog = [calmA, calmB, hypeA, hypeB, freshGem]

        // Build identical 200-dim unit vectors so acoustic steering differences are isolated cleanly
        let dim = MuseFeatureSnapshot.expectedDimensions
        let unitVec = [Float](repeating: Float(1.0 / sqrt(Double(dim))), count: dim)
        let allEntries: [(id: String, title: String, artist: String, bpm: Double, energy: Double, mood: [String])] = [
            ("seed", "Seed Track", "Seed Artist", 100, 0.50, ["pop"]),
            ("calm-a", "Midnight Rain", "Calm Artist A", 74, 0.18, ["calm", "ambient"]),
            ("calm-b", "Soft Tide", "Calm Artist B", 78, 0.24, ["acoustic", "chill"]),
            ("hype-a", "Neon Rush", "Hype Artist A", 138, 0.88, ["energetic", "dance"]),
            ("hype-b", "Pulse Drive", "Hype Artist B", 156, 0.92, ["party", "electronic"]),
            ("fresh-1", "Hidden Gem", "New Artist", 98, 0.48, ["indie"]),
        ]
        var tracksByID: [String: MuseTrackFeature] = [:]
        var vectors: [Float] = []
        for (row, e) in allEntries.enumerated() {
            tracksByID[e.id] = MuseTrackFeature(
                id: e.id,
                row: row,
                title: e.title,
                author: e.artist,
                album: "Album",
                bpm: e.bpm,
                energy: e.energy,
                energyPct: e.energy,
                mood: e.mood
            )
            vectors.append(contentsOf: unitVec)
        }
        let snapshot = MuseFeatureSnapshot(
            snapshotID: "test-steer",
            generatedAt: "2026-12-19T00:00:00Z",
            dimensions: dim,
            tracksByID: tracksByID,
            vectors: vectors
        )

        // Heavy play history on calm & hype, zero plays on fresh-1
        let behavior: [PlaybackBehaviorSummary] = [
            makeBehavior(for: calmA, plays: 8, completions: 7, lastPlayedAt: now.addingTimeInterval(-86_400 * 10)),
            makeBehavior(for: calmB, plays: 8, completions: 7, lastPlayedAt: now.addingTimeInterval(-86_400 * 10)),
            makeBehavior(for: hypeA, plays: 8, completions: 7, lastPlayedAt: now.addingTimeInterval(-86_400 * 10)),
            makeBehavior(for: hypeB, plays: 8, completions: 7, lastPlayedAt: now.addingTimeInterval(-86_400 * 10)),
        ]

        // 1. Chill mode must lead with calm low-BPM / low-energy tracks
        let chillCtx = RadioContext(seed: seedSong, recent: [], avoidIDs: [], museSnapshot: snapshot, steerMode: .chill, salt: 42)
        let chillRecs = PersonalizedRecommendationEngine.recommend(
            songs: catalog, behavior: behavior, favorites: [], radio: chillCtx, now: now, limit: 2
        )
        XCTAssertEqual(Set(chillRecs.map(\.song.id)), Set(["calm-a", "calm-b"]))

        // 2. Energy mode must lead with high-BPM / high-energy tracks
        let energyCtx = RadioContext(seed: seedSong, recent: [], avoidIDs: [], museSnapshot: snapshot, steerMode: .energy, salt: 42)
        let energyRecs = PersonalizedRecommendationEngine.recommend(
            songs: catalog, behavior: behavior, favorites: [], radio: energyCtx, now: now, limit: 2
        )
        XCTAssertEqual(Set(energyRecs.map(\.song.id)), Set(["hype-a", "hype-b"]))

        // 3. Fresh mode must elevate unplayed fresh-1 to #1 ahead of heavily played tracks
        let freshCtx = RadioContext(seed: seedSong, recent: [], avoidIDs: [], museSnapshot: snapshot, steerMode: .fresh, salt: 42)
        let freshRecs = PersonalizedRecommendationEngine.recommend(
            songs: catalog, behavior: behavior, favorites: [], radio: freshCtx, now: now, limit: 3
        )
        XCTAssertEqual(freshRecs.first?.song.id, "fresh-1")

        // Reason badges remain natural, listener-friendly, and free of technical jargon
        let chillReason = RadioContext.acousticReasonBadge(
            for: calmA,
            feature: tracksByID["calm-a"],
            similarity: 0.91,
            steerMode: .chill,
            summary: nil,
            isFavorite: false,
            fallbackReason: .discover,
            now: now
        )
        XCTAssertEqual(chillReason, "轻柔舒缓")
        XCTAssertFalse(chillReason.contains("BPM"))

        let freshReason = RadioContext.acousticReasonBadge(
            for: freshGem,
            feature: tracksByID["fresh-1"],
            similarity: 0.86,
            steerMode: .fresh,
            summary: nil,
            isFavorite: false,
            fallbackReason: .discover,
            now: now
        )
        XCTAssertEqual(freshReason, "还没听过")
    }

    // MARK: 4. M4 PlayerStore Steer Switching & 1-Tap Queue Snooze

    @MainActor
    func testPlayerStoreSteerSwitchRefreshesUpcomingAndOneTapSnoozeRemovesAndMutes() async {
        let suiteName = "V09SteerStore.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PlayerStore(defaults: defaults)
        let behavior = PlaybackBehaviorStore(defaults: defaults)
        behavior.activate(serverURL: "http://192.168.1.10:4533|demo")

        let current = makeNowPlaying(id: "cur")
        let manual = makeNowPlaying(id: "manual-1")
        let autoA = makeNowPlaying(id: "auto-a")
        let autoChill = makeNowPlaying(id: "auto-chill")

        var observedModes: [HeartbeatSteerMode] = []
        store.onHeartbeatReplenishNeeded = { [weak store] _, _, _ in
            let mode = store?.heartbeatSteerMode ?? .flow
            observedModes.append(mode)
            return mode == .chill ? [autoChill] : [autoA]
        }

        store.load(queue: [current], startingAt: 0, autoplay: false, source: .heartbeatMode)
        store.enqueue([manual], afterCurrent: true, recommended: false)
        store.setHeartbeatMode(true)
        try? await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(store.queue.map(\.id), ["cur", "manual-1", "auto-a"])

        // Switching to .chill immediately replaces auto-a while strictly keeping manual-1
        store.setHeartbeatSteerMode(.chill)
        try? await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(store.heartbeatSteerMode, .chill)
        XCTAssertEqual(observedModes, [.flow, .chill])
        XCTAssertEqual(store.queue.map(\.id), ["cur", "manual-1", "auto-chill"])

        // 1-tap snooze on auto-chill removes it from queue and snoozes it in PlaybackBehaviorStore
        let snoozed = store.snoozeAndRemoveQueueItem(at: 2, behavior: behavior)
        XCTAssertEqual(snoozed?.id, "auto-chill")
        XCTAssertTrue(behavior.mutedIDs().contains("auto-chill"))
        XCTAssertFalse(store.queue.contains { $0.id == "auto-chill" })
        store.reset()
    }

    // MARK: Helpers

    private func makeBehavior(
        for song: SubsonicSong,
        plays: Int,
        completions: Int,
        lastPlayedAt: Date
    ) -> PlaybackBehaviorSummary {
        let nowPlaying = NowPlayingSong(
            id: song.id,
            title: song.title,
            artist: song.artist,
            album: song.album,
            duration: song.duration,
            streamURL: URL(string: "navi-demo://\(song.id)")!,
            artworkURL: nil
        )
        var summary = PlaybackBehaviorSummary(song: nowPlaying)
        summary.playCount = plays
        summary.completionCount = completions
        summary.lastPlayedAt = lastPlayedAt
        summary.lastCompletedAt = lastPlayedAt
        return summary
    }

    private func makeSong(
        id: String,
        title: String,
        artist: String,
        bpm: Int? = nil,
        isStarred: Bool = false
    ) -> SubsonicSong {
        SubsonicSong(
            id: id,
            title: title,
            artist: artist,
            album: "Album",
            duration: 210,
            suffix: "flac",
            bitRate: 900,
            coverArt: nil,
            isStarred: isStarred,
            bpm: bpm
        )
    }

    private func makeNowPlaying(id: String) -> NowPlayingSong {
        NowPlayingSong(
            id: id,
            title: "Track \(id)",
            artist: "Artist",
            album: "Album",
            duration: 200,
            streamURL: URL(string: "navi-demo://\(id)")!,
            artworkURL: nil
        )
    }
}

private final class MockArtistInfoTransport: SubsonicTransport, @unchecked Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let json = """
        {
          "subsonic-response": {
            "status": "ok",
            "version": "1.16.1",
            "artistInfo2": {
              "biography": "华语流行唱作人。<a href=\\"https://last.fm\\">Read more on Last.fm</a>",
              "largeImageUrl": "https://cdn.example.com/ar-1-large.jpg",
              "mediumImageUrl": "https://cdn.example.com/ar-1-med.jpg"
            }
          }
        }
        """
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        )!
        return (Data(json.utf8), response)
    }
}
