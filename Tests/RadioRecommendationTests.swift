import Foundation
import XCTest
@testable import NaviLyrics

@MainActor
final class RadioRecommendationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_797_050_000)
    private func song(_ id: String, _ artist: String = "", title: String? = nil,
                      genre: String? = nil, bpm: Int? = nil) -> SubsonicSong {
        SubsonicSong(id: id, title: title ?? id, artist: artist.isEmpty ? id : artist,
                     album: "Compilation", duration: 200, suffix: "flac", bitRate: 1000,
                     coverArt: nil, isStarred: false, bpm: bpm, genre: genre, year: 2020,
                     samplingRate: 44100, bitDepth: 16, channelCount: 2)
    }

    private func play(_ song: SubsonicSong) -> NowPlayingSong {
        SubsonicClient.demo().makeNowPlayingSong(from: song)
    }

    private func radio(_ songs: [SubsonicSong], seed: SubsonicSong? = nil,
                       favorites: [SubsonicSong] = [], history: [PlaybackBehaviorSummary] = [],
                       avoid: Set<String> = [], muted: Set<String> = [], tags: [String: RadioTag] = [:]) -> [String] {
        let context = RadioContext(seed: seed.map(play), recent: [], avoidIDs: avoid, tags: tags, salt: 7)
        return PersonalizedRecommendationEngine.recommend(
            songs: songs, behavior: history, favorites: favorites, excludedSongIDs: muted,
            radio: context, now: now, limit: 10
        ).map(\.id)
    }

    func testDiscoveryAndArtistSpacingSurviveFavoriteWeight() {
        let favorites = (0..<5).map { song("fav\($0)", "Same") }
        let catalog = favorites + [song("new"), song("other"), song("more")]
        let ids = radio(catalog, favorites: favorites)
        XCTAssertTrue(ids.first?.hasPrefix("fav") == true)
        XCTAssertFalse(ids[2].hasPrefix("fav"))
        XCTAssertLessThanOrEqual(ids.prefix(5).filter { $0.hasPrefix("fav") }.count, 2)
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    func testTransitionsUseTempoAndGenreWhenAvailableAndCacheWhenMissing() {
        let seed = song("seed", genre: "folk", bpm: 88)
        let close = song("close", genre: "Folk", bpm: 95)
        let far = song("far", genre: "rock", bpm: 175)
        XCTAssertEqual(radio([seed, far, close], seed: seed), ["close", "far"])
        let tag = RadioTag(mood: "calm", energy: "low")
        let pair = [song("A"), song("B")]
        XCTAssertEqual(radio(pair, seed: seed, tags: ["seed": tag, "A": tag]).first, "A")
        XCTAssertEqual(radio(pair, seed: seed, tags: ["seed": tag, "B": tag]).first, "B")
    }

    func testSmallLibraryRelaxesHistoryButNeverSnoozeSeedOrMultipleVersions() {
        let seed = song("first", "Artist", title: "My Song")
        let live = song("second", "Artist", title: "My Song (Live)")
        let catalog = [seed, live, song("a"), song("a"), song("block")]
        XCTAssertEqual(radio(catalog, seed: seed, avoid: ["a"], muted: ["block"]), ["a"])
        XCTAssertTrue(radio(catalog, seed: seed, muted: ["a", "block"]).isEmpty)
    }

    func testRecentRepeatedSkipCoolsDownAndLaterCompletionRecovers() {
        let favorite = song("fav")
        var item = PlaybackBehaviorSummary(song: play(favorite))
        item.lastSkippedAt = now.addingTimeInterval(-3600)
        item.skipCount = 2
        item.earlySkips = [now.addingTimeInterval(-7200), now.addingTimeInterval(-3600)]
        let catalog = [favorite, song("alternative")]
        XCTAssertEqual(radio(catalog, favorites: [favorite], history: [item]), ["alternative"])
        item.lastCompletedAt = now.addingTimeInterval(-900)
        item.completionCount = 1
        XCTAssertEqual(radio(catalog, favorites: [favorite], history: [item]).first, "fav")
    }

    func testLateSkipCannotBecomeAnEarlyDislikeAndPassivePlaysCarryLessWeight() throws {
        let suite = "Radio.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PlaybackBehaviorStore(defaults: defaults)
        let track = play(song("s"))
        func emit(_ kind: PlaybackEventKind, _ seconds: Double, _ delta: Double, automatic: Bool = true) {
            let event = PlaybackHistoryEvent(song: track, playedAt: now.addingTimeInterval(delta), kind: kind,
                                             listenedSeconds: seconds, isAutomaticRecommendation: automatic)
            store.record(event, for: "https://test.example")
        }
        emit(.qualified, 30, -900)
        emit(.skipped, 156, -700)
        emit(.skipped, 193, -500)
        XCTAssertEqual(store.items.first?.skipCount, 2)
        XCTAssertEqual(store.items.first?.playWeight, 0.4)
        XCTAssertFalse(try XCTUnwrap(store.items.first).isCoolingDown(at: now))
        emit(.skipped, 5, -240)
        emit(.skipped, 10, -60)
        XCTAssertTrue(try XCTUnwrap(store.items.first).isCoolingDown(at: now))
        emit(.completed, 200, 0, automatic: false)
        XCTAssertFalse(try XCTUnwrap(store.items.first).isCoolingDown(at: now))
        XCTAssertEqual(store.items.first?.completionWeight, 1)
    }

    func testHasDifferentArtistsAcrossContinuationsAndNoRepeatOverEighty() {
        let catalog = (0..<120).map { song("track\($0)", "artist\($0 % 20)") }
        let lookup = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0) })
        var previous: SubsonicSong?
        var ids = [String]()
        for _ in 0..<9 {
            let picks = radio(catalog, seed: previous, avoid: Set(ids.suffix(80)))
            XCTAssertEqual(picks.count, 10)
            XCTAssertTrue(Set(ids.suffix(80)).isDisjoint(with: picks))
            for id in picks {
                XCTAssertNotEqual(previous?.artist, lookup[id]?.artist)
                previous = lookup[id]
                ids.append(id)
            }
        }
        XCTAssertEqual(Set(ids).count, 90)
    }

    func testTagFailureDoesNotBlockLocalChoiceAndCannotExceedQuota() async throws {
        let suite = "Radio.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = AIConfiguration(baseURL: "https://mock.invalid", model: "test", apiKey: "stub")
        let store = RadioTagStore(defaults: defaults)
        store.activate(account: "library", configuration: config)
        let service = DeepSeekCreativeService { _ in throw URLError(.notConnectedToInternet) }
        let tracks = [song("a"), song("b")]
        store.schedule(songs: tracks, configuration: config, service: service, now: now) { true }
        let result = radio(tracks, tags: store.tags())
        await store.task?.value
        XCTAssertEqual(result.count, 2)
        XCTAssertTrue(store.tags().isEmpty)
        store.schedule(songs: tracks, configuration: config, service: service, now: now.addingTimeInterval(30)) { true }
        XCTAssertNil(store.task)
    }

    func testSnoozeIsScopedReversibleAndExpires() throws {
        let suite = "Radio.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PlaybackBehaviorStore(defaults: defaults)
        store.activate(serverURL: "https://one.example")
        store.setSnoozed(true, songID: "a", now: now)
        store.activate(serverURL: "https://two.example")
        XCTAssertTrue(store.mutedIDs(at: now).isEmpty)
        let again = PlaybackBehaviorStore(defaults: defaults)
        again.activate(serverURL: "https://one.example")
        XCTAssertEqual(again.mutedIDs(at: now), ["a"])
        XCTAssertTrue(again.mutedIDs(at: now.addingTimeInterval(30 * 86400)).isEmpty)
        again.setSnoozed(false, songID: "a", now: now)
        XCTAssertTrue(again.mutedIDs(at: now).isEmpty)
    }

    func testFeedbackPreservesManuallyQueuedCopy() throws {
        let suite = "Radio.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let player = PlayerStore(defaults: defaults)
        defer { player.reset() }
        let songs = SubsonicClient.demo().demoPreviewSongs().map(play)
        player.load(queue: Array(songs.prefix(3)), startingAt: 0, autoplay: false, source: .heartbeatMode)
        player.enqueue([songs[2]], afterCurrent: true)
        player.removeAutomaticUpcoming(songID: songs[2].id)
        XCTAssertEqual(player.queue.map(\.id), [songs[0].id, songs[2].id, songs[1].id])
        XCTAssertEqual(player.currentSong?.id, songs[0].id)
    }

    func testFullSongMetadataSurvivesShelfCache() throws {
        let suite = "Radio.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PersonalizedRecommendationCache(defaults: defaults)
        store.activate(serverURL: "https://one.example")
        let expected = song("full", genre: "folk", bpm: 93)
        store.save([.init(song: expected, reason: .discover, score: 3)], librarySignature: "a", signalSignature: "b")
        XCTAssertEqual(store.cachedRecommendations(librarySignature: "a", signalSignature: "b")?.first?.song, expected)
    }

    func testTaggingOnlySendsMinimalMetadataAndCachesValidatedResponses() async throws {
        let suite = "Radio.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RadioTagStore(defaults: defaults)
        let config = AIConfiguration(baseURL: "https://mock.invalid", model: "test", apiKey: "mock-secret")
        store.activate(account: "account-private", configuration: config)
        let service = DeepSeekCreativeService { request in
            XCTAssertFalse(request.allowsCellularAccess)
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            for value in ["private-id", "account-private", "mock-secret", "Compilation"] {
                XCTAssertFalse(body.contains(value))
            }
            let answer = #"{"items":[{"index":0,"mood":"calm","energy":"low"},{"index":1,"mood":"bad","energy":"high"},{"index":999,"mood":"bright","energy":"high"}]}"#
            let response = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content":answer]]]])
            return (response, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let sample = song("private-id", "Test", title: "Demo")
        store.schedule(songs: [sample], configuration: config, service: service, now: now) { false }
        XCTAssertNil(store.task)
        store.schedule(songs: [sample, song("second")], configuration: config, service: service, now: now) { true }
        await store.task?.value
        XCTAssertEqual(store.tags(), ["private-id": RadioTag(mood: "calm", energy: "low")])
        store.activate(account: "other", configuration: config)
        XCTAssertTrue(store.tags().isEmpty)
        store.activate(account: "account-private", configuration: config)
        XCTAssertEqual(store.tags().count, 1)
        store.schedule(songs: [sample], configuration: config, service: service, now: now.addingTimeInterval(1200)) { true }
        XCTAssertNil(store.task)
        store.schedule(songs: [song("3")], configuration: config, service: service, now: now.addingTimeInterval(1200)) { true }
        await store.task?.value
        store.schedule(songs: [song("4")], configuration: config, service: service, now: now.addingTimeInterval(2400)) { true }
        XCTAssertNil(store.task)
    }
}
