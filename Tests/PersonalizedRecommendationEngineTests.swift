import XCTest
@testable import NaviLyrics

final class PersonalizedRecommendationEngineTests: XCTestCase {
    @MainActor
    func testPrefersUnplayedSongFromFavoriteArtist() throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let favorite = makeSong(
            id: "favorite",
            title: "已收藏",
            artist: "喜欢的艺术家",
            album: "旧专辑"
        )
        let sameArtist = makeSong(
            id: "same-artist",
            title: "还没听过",
            artist: "喜欢的艺术家",
            album: "新专辑"
        )
        let unrelated = makeSong(
            id: "unrelated",
            title: "另一首歌",
            artist: "另一个艺术家",
            album: "另一张专辑"
        )

        var behavior = PlaybackBehaviorSummary(
            song: makeNowPlayingSong(from: favorite)
        )
        behavior.playCount = 3
        behavior.lastPlayedAt = now.addingTimeInterval(-30 * 86_400)

        let recommendations = PersonalizedRecommendationEngine.recommend(
            songs: [favorite, sameArtist, unrelated],
            behavior: [behavior],
            favorites: [favorite],
            now: now,
            limit: 2
        )

        XCTAssertEqual(recommendations.first?.song.id, "same-artist")
        XCTAssertEqual(
            recommendations.first?.reason,
            .favoriteArtist("喜欢的艺术家")
        )
    }

    @MainActor
    func testSkipsRecentlyPlayedSongsAndLimitsArtistRepetition() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let recent = makeSong(
            id: "recent",
            title: "刚刚听过",
            artist: "常听艺术家",
            album: "专辑"
        )
        let first = makeSong(
            id: "first",
            title: "推荐一",
            artist: "常听艺术家",
            album: "专辑"
        )
        let second = makeSong(
            id: "second",
            title: "推荐二",
            artist: "常听艺术家",
            album: "专辑"
        )
        let third = makeSong(
            id: "third",
            title: "推荐三",
            artist: "常听艺术家",
            album: "专辑"
        )
        let other = makeSong(
            id: "other",
            title: "换个口味",
            artist: "另一个艺术家",
            album: "另一张专辑"
        )

        var recentBehavior = PlaybackBehaviorSummary(
            song: makeNowPlayingSong(from: recent)
        )
        recentBehavior.playCount = 2
        recentBehavior.lastPlayedAt = now.addingTimeInterval(-86_400)
        var artistBehavior = PlaybackBehaviorSummary(
            song: makeNowPlayingSong(from: first)
        )
        artistBehavior.playCount = 4
        artistBehavior.lastPlayedAt = now.addingTimeInterval(-20 * 86_400)

        let recommendations = PersonalizedRecommendationEngine.recommend(
            songs: [recent, first, second, third, other],
            behavior: [recentBehavior, artistBehavior],
            favorites: [],
            now: now,
            limit: 3
        )

        XCTAssertFalse(recommendations.contains { $0.song.id == "recent" })
        XCTAssertTrue(recommendations.contains { $0.song.id == "other" })
        XCTAssertLessThanOrEqual(
            recommendations.filter { $0.song.artist == "常听艺术家" }.count,
            2
        )
    }

    @MainActor
    func testRecommendationCachePersistsByServerAndSignatures() throws {
        let suiteName = "NaviLyricsCoreTests.recommendations.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let serverURL = "https://music.example:4533/"
        let song = makeSong(
            id: "cached",
            title: "缓存推荐",
            artist: "喜欢的艺术家",
            album: "专辑"
        )
        let recommendation = PersonalizedRecommendation(
            song: song,
            reason: .favoriteArtist("喜欢的艺术家"),
            score: 42
        )

        let cache = PersonalizedRecommendationCache(defaults: defaults)
        cache.activate(serverURL: serverURL)
        cache.save(
            [recommendation],
            librarySignature: "library-v1",
            signalSignature: "signals-v1"
        )

        let restored = PersonalizedRecommendationCache(defaults: defaults)
        restored.activate(serverURL: serverURL)

        XCTAssertEqual(
            restored.cachedRecommendations(
                librarySignature: "library-v1",
                signalSignature: "signals-v1"
            ),
            [recommendation]
        )
        XCTAssertNil(
            restored.cachedRecommendations(
                librarySignature: "library-v1",
                signalSignature: "signals-v2"
            )
        )
    }

    @MainActor
    func testArtistLimitIsNotBypassedToFillRecommendationSlots() {
        let songs = (0..<10).map {
            makeSong(id: "\($0)", title: "Song", artist: "Same Artist", album: "Album")
        }
        let results = PersonalizedRecommendationEngine.recommend(songs: songs, behavior: [], favorites: [songs[0]], limit: 8)
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(Set(results.map(\.id)).count, 2)
    }

    @MainActor
    func testRecommendationCacheExpiresAndRejectsClockRollback() throws {
        let suite = "Recommendations.expiry.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let cache = PersonalizedRecommendationCache(defaults: defaults)
        cache.activate(serverURL: "https://music.example")
        let now = Date(timeIntervalSince1970: 1_000_000)
        cache.save([], librarySignature: "lib", signalSignature: "signals", now: now)
        XCTAssertTrue(cache.hasCachedRecommendations)
        XCTAssertNotNil(cache.cachedRecommendations(librarySignature: "lib", signalSignature: "signals",
                                                    now: now.addingTimeInterval(60)))
        XCTAssertNil(cache.cachedRecommendations(librarySignature: "lib", signalSignature: "signals",
                                                now: now.addingTimeInterval(PersonalizedRecommendationCache.maximumAge)))
        XCTAssertNil(cache.cachedRecommendations(librarySignature: "lib", signalSignature: "signals",
                                                now: now.addingTimeInterval(-1)))
        cache.clearCurrentAccount()
        XCTAssertFalse(cache.hasCachedRecommendations)
        XCTAssertNil(cache.cachedRecommendations(librarySignature: "lib", signalSignature: "signals", now: now))
    }

    @MainActor
    func testForYouWithMuseSurfacesCrossArtistAcousticDiscoveriesAndRoundTripsCache() throws {
        let now = Date(timeIntervalSince1970: 1_797_150_000)

        let anchor1 = makeSong(id: "anchor1", title: "爱在西元前", artist: "周杰伦", album: "范特西")
        let anchor2 = makeSong(id: "anchor2", title: "cardigan", artist: "Taylor Swift", album: "folklore")

        // 4 unheard cross-artist acoustic twins (very close to anchor1 or anchor2)
        let twin1 = makeSong(id: "twin1", title: "青花瓷风", artist: "新歌手A", album: "专辑A")
        let twin2 = makeSong(id: "twin2", title: "星晴氛围", artist: "新歌手B", album: "专辑B")
        let twin3 = makeSong(id: "twin3", title: "民谣诗意", artist: "新歌手C", album: "专辑C")
        let twin4 = makeSong(id: "twin4", title: "木吉他夜", artist: "新歌手D", album: "专辑D")

        // 4 orthogonal unrelated tracks
        let far1 = makeSong(id: "far1", title: "硬核重金属1", artist: "无关歌手1", album: "金属1")
        let far2 = makeSong(id: "far2", title: "硬核重金属2", artist: "无关歌手2", album: "金属2")
        let far3 = makeSong(id: "far3", title: "硬核重金属3", artist: "无关歌手3", album: "金属3")
        let far4 = makeSong(id: "far4", title: "硬核重金属4", artist: "无关歌手4", album: "金属4")

        // 2 high-completion revisit gems played 25 days ago + 2 familiar artist songs
        let revisit1 = makeSong(id: "rev1", title: "江南", artist: "林俊杰", album: "第二天堂")
        let revisit2 = makeSong(id: "rev2", title: "普通朋友", artist: "陶喆", album: "I'm OK")
        let fam1 = makeSong(id: "fam1", title: "安静", artist: "周杰伦", album: "范特西")
        let fam2 = makeSong(id: "fam2", title: "august", artist: "Taylor Swift", album: "folklore")

        let catalog = [anchor1, anchor2, twin1, twin2, twin3, twin4, far1, far2, far3, far4, revisit1, revisit2, fam1, fam2]

        var bRev1 = PlaybackBehaviorSummary(song: makeNowPlayingSong(from: revisit1))
        bRev1.playCount = 5
        bRev1.completionCount = 5
        bRev1.lastPlayedAt = now.addingTimeInterval(-25 * 86_400)
        bRev1.lastCompletedAt = now.addingTimeInterval(-25 * 86_400)

        var bRev2 = PlaybackBehaviorSummary(song: makeNowPlayingSong(from: revisit2))
        bRev2.playCount = 4
        bRev2.completionCount = 4
        bRev2.lastPlayedAt = now.addingTimeInterval(-30 * 86_400)
        bRev2.lastCompletedAt = now.addingTimeInterval(-30 * 86_400)

        let snapshot = makeMuseSnapshot(entries: [
            (anchor1, 96, 0.45, unitVector(d0: 1, d1: 0, d2: 0)),
            (anchor2, 92, 0.35, unitVector(d0: 0, d1: 1, d2: 0)),
            (twin1, 98, 0.46, unitVector(d0: 0.99, d1: 0.14, d2: 0)),
            (twin2, 94, 0.44, unitVector(d0: 0.98, d1: 0.20, d2: 0)),
            (twin3, 90, 0.36, unitVector(d0: 0.12, d1: 0.99, d2: 0)),
            (twin4, 88, 0.34, unitVector(d0: 0.18, d1: 0.98, d2: 0)),
            (far1, 165, 0.95, unitVector(d0: 0, d1: 0, d2: 1)),
            (far2, 168, 0.96, unitVector(d0: 0, d1: 0, d2: 1)),
            (far3, 170, 0.94, unitVector(d0: 0, d1: 0, d2: 1)),
            (far4, 172, 0.97, unitVector(d0: 0, d1: 0, d2: 1)),
            (revisit1, 95, 0.42, unitVector(d0: 0.85, d1: 0.52, d2: 0)),
            (revisit2, 90, 0.40, unitVector(d0: 0.80, d1: 0.60, d2: 0)),
            (fam1, 86, 0.38, unitVector(d0: 0.92, d1: 0.39, d2: 0)),
            (fam2, 94, 0.48, unitVector(d0: 0.30, d1: 0.95, d2: 0)),
        ])

        let recs = PersonalizedRecommendationEngine.recommend(
            songs: catalog,
            behavior: [bRev1, bRev2],
            favorites: [anchor1, anchor2],
            museSnapshot: snapshot,
            now: now,
            limit: 8
        )

        XCTAssertEqual(recs.count, 8)
        let primaryArtists = recs.map { RadioContext.primaryArtistKey($0.song.artist) }
        XCTAssertEqual(Set(primaryArtists).count, 8, "8-card shelf should keep 1 track per primary artist when library is diverse")

        let twinIDs = Set(["twin1", "twin2", "twin3", "twin4"])
        let surfacedTwins = recs.filter { twinIDs.contains($0.song.id) }
        XCTAssertGreaterThanOrEqual(surfacedTwins.count, 3, "Should reserve ~3 slots for cross-artist acoustic discoveries")
        XCTAssertTrue(recs.contains {
            if case .acousticDiscovery = $0.reason { return true }
            return false
        })

        // Verify new RecommendationReason cases round-trip cleanly through cache persistence.
        let suite = "ForYouV2Cache.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let cache = PersonalizedRecommendationCache(defaults: defaults)
        cache.activate(serverURL: "https://music.example")
        let allNewReasons: [PersonalizedRecommendation] = [
            .init(song: twin1, reason: .acousticMatch("爱在西元前"), score: 80),
            .init(song: twin2, reason: .acousticDiscovery("爱在西元前"), score: 78),
            .init(song: revisit1, reason: .highCompletion, score: 75),
            .init(song: twin3, reason: .timeOfDayMood(.lateNight), score: 70),
        ]
        cache.save(allNewReasons, librarySignature: "lib", signalSignature: "sig", now: now)
        let restored = PersonalizedRecommendationCache(defaults: defaults)
        restored.activate(serverURL: "https://music.example")
        XCTAssertEqual(
            restored.cachedRecommendations(librarySignature: "lib", signalSignature: "sig", now: now),
            allNewReasons
        )
    }

    @MainActor
    func testForYouCompletionRatioPrefersHighCompletionOverAbandonedTrack() {
        let now = Date(timeIntervalSince1970: 1_797_150_000)
        let high = makeSong(id: "high", title: "整首听完", artist: "歌手A", album: "专辑A")
        let abandoned = makeSong(id: "abandoned", title: "经常切掉", artist: "歌手B", album: "专辑B")

        var bHigh = PlaybackBehaviorSummary(song: makeNowPlayingSong(from: high))
        bHigh.playCount = 5
        bHigh.completionCount = 5
        bHigh.lastPlayedAt = now.addingTimeInterval(-25 * 86_400)
        bHigh.lastCompletedAt = now.addingTimeInterval(-25 * 86_400)

        var bLow = PlaybackBehaviorSummary(song: makeNowPlayingSong(from: abandoned))
        bLow.playCount = 5
        bLow.completionCount = 0
        bLow.lastPlayedAt = now.addingTimeInterval(-25 * 86_400)

        let recs = PersonalizedRecommendationEngine.recommend(
            songs: [abandoned, high],
            behavior: [bHigh, bLow],
            favorites: [],
            now: now,
            limit: 2
        )
        XCTAssertEqual(recs.first?.song.id, "high")
    }

    @MainActor
    func testForYouSlotAcousticProfileLearnsFromUserHistoryInsteadOfHardcodedLateNightStereotype() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let lateNight = calendar.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 1, minute: 30))!

        // User's real late-night habits are energetic ~114 BPM / 0.68 energy tracks (NOT 88 BPM / 0.28 sleep ballads).
        let history1 = makeSong(id: "hist1", title: "Blinding Lights", artist: "The Weeknd", album: "After Hours")
        let history2 = makeSong(id: "hist2", title: "找自己", artist: "陶喆", album: "I'm OK")
        let anchor = makeSong(id: "anchor", title: "夜晚锚点", artist: "锚点歌手", album: "锚点专辑")
        let matchingNight = makeSong(id: "match-night", title: "深夜律动", artist: "律动歌手", album: "专辑A")
        let slowBallad = makeSong(id: "slow-ballad", title: "超慢催眠", artist: "慢歌歌手", album: "专辑B")

        let vec = unitVector(d0: 1, d1: 0, d2: 0)
        let snapshot = makeMuseSnapshot(entries: [
            (history1, 116, 0.70, vec),
            (history2, 112, 0.66, vec),
            (anchor, 100, 0.45, vec),
            (matchingNight, 115, 0.68, vec),
            (slowBallad, 84, 0.22, vec),
        ])

        var b1 = PlaybackBehaviorSummary(song: makeNowPlayingSong(from: history1))
        b1.playCount = 6
        b1.completionCount = 6
        b1.lastPlayedAt = lateNight.addingTimeInterval(-3 * 86_400)
        b1.lastCompletedAt = lateNight.addingTimeInterval(-3 * 86_400)

        var b2 = PlaybackBehaviorSummary(song: makeNowPlayingSong(from: history2))
        b2.playCount = 5
        b2.completionCount = 5
        b2.lastPlayedAt = lateNight.addingTimeInterval(-4 * 86_400)
        b2.lastCompletedAt = lateNight.addingTimeInterval(-4 * 86_400)

        let recs = PersonalizedRecommendationEngine.recommend(
            songs: [slowBallad, matchingNight, history1, history2],
            behavior: [b1, b2],
            favorites: [anchor],
            timeOfDayProfile: TimeOfDayAffinityProfile(
                slot: .lateNight,
                artistAffinities: [:],
                songAffinities: ["hist1": 1.0, "hist2": 0.9]
            ),
            museSnapshot: snapshot,
            now: lateNight,
            calendar: calendar,
            limit: 2
        )
        XCTAssertEqual(recs.first?.song.id, "match-night", "Learned late-night profile must reflect real history rather than hardcoded calm stereotypes")
    }

    @MainActor
    func testForYouLateNightWithoutSlotHistoryDoesNotForceCalmStereotype() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let lateNight = calendar.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 1, minute: 30))!

        // Anchor is energetic (~120 BPM / 0.72); with NO late-night history, candidate matching the anchor must win over slow calm track.
        let anchor = makeSong(id: "anchor", title: "夜晚锚点", artist: "锚点歌手", album: "锚点专辑")
        let matchAnchor = makeSong(id: "match-anchor", title: "节奏呼应", artist: "节奏歌手", album: "专辑A")
        let calm = makeSong(id: "calm", title: "深夜微风", artist: "舒缓歌手", album: "专辑B")

        let vec = unitVector(d0: 1, d1: 0, d2: 0)
        let snapshot = makeMuseSnapshot(entries: [
            (anchor, 120, 0.72, vec),
            (matchAnchor, 118, 0.70, vec),
            (calm, 84, 0.24, vec),
        ])

        let recs = PersonalizedRecommendationEngine.recommend(
            songs: [calm, matchAnchor],
            behavior: [],
            favorites: [anchor],
            timeOfDayProfile: TimeOfDayAffinityProfile(slot: .lateNight, artistAffinities: [:], songAffinities: [:]),
            museSnapshot: snapshot,
            now: lateNight,
            calendar: calendar,
            limit: 2
        )
        XCTAssertEqual(recs.first?.song.id, "match-anchor")
    }

    @MainActor
    func testHeartbeatFlowPreservesLanguageCohesionSoftly() {
        let now = Date(timeIntervalSince1970: 1_797_150_000)

        // Verify language family classification across CJK / EN / bilingual edge cases.
        XCTAssertEqual(RadioContext.languageFamily(title: "普通朋友", artist: "陶喆"), .chinese)
        XCTAssertEqual(RadioContext.languageFamily(title: "Mojito", artist: "周杰伦"), .chinese)
        XCTAssertEqual(RadioContext.languageFamily(title: "愛にできることはまだあるかい", artist: "RADWIMPS"), .japanese)
        XCTAssertEqual(RadioContext.languageFamily(title: "밤편지", artist: "IU"), .korean)
        XCTAssertEqual(RadioContext.languageFamily(title: "Blinding Lights", artist: "The Weeknd"), .latin)
        XCTAssertEqual(RadioContext.languageFamily(title: "1989", artist: "2020"), .unknown)

        let seed = makeSong(id: "seed", title: "普通朋友", artist: "陶喆", album: "I'm OK")
        let zh1 = makeSong(id: "zh1", title: "红豆", artist: "王菲", album: "唱游")
        let zh2 = makeSong(id: "zh2", title: "我怀念的", artist: "孙燕姿", album: "逆光")
        let en1 = makeSong(id: "en1", title: "Save Your Tears", artist: "The Weeknd", album: "After Hours")
        let en2 = makeSong(id: "en2", title: "cardigan", artist: "Taylor Swift", album: "folklore")

        let vec = unitVector(d0: 1, d1: 0, d2: 0)
        let snapshot = makeMuseSnapshot(entries: [
            (seed, 96, 0.48, vec),
            (zh1, 94, 0.46, vec),
            (zh2, 98, 0.50, vec),
            (en1, 96, 0.48, vec),
            (en2, 95, 0.47, vec),
        ])

        let ctx = RadioContext(
            seed: makeNowPlayingSong(from: seed),
            recent: [],
            avoidIDs: [],
            museSnapshot: snapshot,
            steerMode: .flow,
            salt: 7
        )
        let recs = PersonalizedRecommendationEngine.recommend(
            songs: [seed, en1, en2, zh1, zh2],
            behavior: [],
            favorites: [],
            radio: ctx,
            now: now,
            limit: 4
        )
        XCTAssertEqual(Set(recs.prefix(2).map(\.song.id)), Set(["zh1", "zh2"]), "Equal-similarity flow should preserve Chinese continuity first")

        // Verify it is a soft bonus, not a hard block: an acoustically much closer English favorite can still lead.
        let farZh = makeSong(id: "far-zh", title: "金属摇滚", artist: "摇滚乐队", album: "噪声")
        let closeEn = makeSong(id: "close-en", title: "Die For You", artist: "The Weeknd", album: "Starboy")
        let softSnap = makeMuseSnapshot(entries: [
            (seed, 96, 0.48, unitVector(d0: 1, d1: 0, d2: 0)),
            (closeEn, 98, 0.50, unitVector(d0: 0.99, d1: 0.10, d2: 0)),
            (farZh, 175, 0.95, unitVector(d0: 0, d1: 0, d2: 1)),
        ])
        let softCtx = RadioContext(
            seed: makeNowPlayingSong(from: seed),
            recent: [],
            avoidIDs: [],
            museSnapshot: softSnap,
            steerMode: .flow,
            salt: 7
        )
        let softRecs = PersonalizedRecommendationEngine.recommend(
            songs: [seed, farZh, closeEn],
            behavior: [],
            favorites: [closeEn],
            radio: softCtx,
            now: now,
            limit: 2
        )
        XCTAssertEqual(softRecs.first?.song.id, "close-en", "Strong cross-language acoustic match & favorite must still break through softly")
    }

    @MainActor
    func testOldOneAndDoneTrackDoesNotBeatFreshDiscoveryOrProvenClassic() {
        let now = Date(timeIntervalSince1970: 1_797_150_000)

        let proven = makeSong(id: "proven", title: "流沙", artist: "陶喆", album: "David Tao")
        let fresh = makeSong(id: "fresh", title: "新歌发现", artist: "新歌手", album: "新专辑")
        let oneShot = makeSong(id: "oneshot", title: "当年只听一次", artist: "过客歌手A", album: "旧专辑A")
        let abandoned = makeSong(id: "abandoned", title: "当年没听完", artist: "过客歌手B", album: "旧专辑B")

        var bProven = PlaybackBehaviorSummary(song: makeNowPlayingSong(from: proven))
        bProven.playCount = 5
        bProven.completionCount = 5
        bProven.lastPlayedAt = now.addingTimeInterval(-180 * 86_400)
        bProven.lastCompletedAt = now.addingTimeInterval(-180 * 86_400)

        var bOneShot = PlaybackBehaviorSummary(song: makeNowPlayingSong(from: oneShot))
        bOneShot.playCount = 1
        bOneShot.completionCount = 1
        bOneShot.lastPlayedAt = now.addingTimeInterval(-180 * 86_400)
        bOneShot.lastCompletedAt = now.addingTimeInterval(-180 * 86_400)

        var bAbandoned = PlaybackBehaviorSummary(song: makeNowPlayingSong(from: abandoned))
        bAbandoned.playCount = 1
        bAbandoned.completionCount = 0
        bAbandoned.lastPlayedAt = now.addingTimeInterval(-180 * 86_400)

        XCTAssertTrue(PersonalizedRecommendationEngine.isProvenRevisitClassic(bProven, isFavorite: false))
        XCTAssertTrue(PersonalizedRecommendationEngine.isProvenRevisitClassic(bOneShot, isFavorite: true))
        XCTAssertFalse(PersonalizedRecommendationEngine.isProvenRevisitClassic(bOneShot, isFavorite: false))
        XCTAssertFalse(PersonalizedRecommendationEngine.isProvenRevisitClassic(bAbandoned, isFavorite: false))

        let recs = PersonalizedRecommendationEngine.recommend(
            songs: [abandoned, oneShot, fresh, proven],
            behavior: [bProven, bOneShot, bAbandoned],
            favorites: [],
            now: now,
            limit: 4
        )
        let ids = recs.map(\.song.id)
        let provenIdx = ids.firstIndex(of: "proven") ?? 99
        let freshIdx = ids.firstIndex(of: "fresh") ?? 99
        let oneShotIdx = ids.firstIndex(of: "oneshot") ?? 99
        let abandonedIdx = ids.firstIndex(of: "abandoned") ?? 99

        XCTAssertLessThan(provenIdx, oneShotIdx, "Proven revisit classic must outrank 1-and-done old track")
        XCTAssertLessThan(freshIdx, oneShotIdx, "Fresh unheard discovery must outrank 1-and-done old track")
        XCTAssertLessThan(oneShotIdx, abandonedIdx, "Abandoned old track should rank last")
    }

    @MainActor
    func testHeartbeatSoftBPMCurvePrefersAcousticTwinOverTightBPMMatch() {
        let now = Date(timeIntervalSince1970: 1_797_150_000)

        // Seed at 90 BPM: `acousticTwin` is 118 BPM (+28 BPM, user's real completed mean jump) with much closer
        // AudioMuse vector + same energy, whereas `tightBPM` is 92 BPM (+2 BPM) but acoustically farther.
        let seed = makeSong(id: "seed", title: "晴天", artist: "周杰伦", album: "叶惠美")
        let acousticTwin = makeSong(id: "twin-28bpm", title: "黑色柳丁", artist: "陶喆", album: "黑色柳丁")
        let tightBPM = makeSong(id: "tight-2bpm", title: "同速但不同调", artist: "路人歌手", album: "专辑X")
        let fillerFar = makeSong(id: "filler", title: "最远对照", artist: "对照歌手", album: "专辑Y")

        let snapshot = makeMuseSnapshot(entries: [
            (seed, 90, 0.52, unitVector(d0: 1.0, d1: 0.0, d2: 0.0)),
            (acousticTwin, 118, 0.52, unitVector(d0: 0.96, d1: 0.28, d2: 0.0)),
            (tightBPM, 92, 0.52, unitVector(d0: 0.45, d1: 0.89, d2: 0.0)),
            (fillerFar, 165, 0.90, unitVector(d0: 0.0, d1: 0.0, d2: 1.0)),
        ])

        let ctx = RadioContext(
            seed: makeNowPlayingSong(from: seed),
            recent: [],
            avoidIDs: [],
            museSnapshot: snapshot,
            steerMode: .flow,
            salt: 7
        )
        let recs = PersonalizedRecommendationEngine.recommend(
            songs: [seed, tightBPM, acousticTwin, fillerFar],
            behavior: [],
            favorites: [],
            radio: ctx,
            now: now,
            limit: 3
        )
        XCTAssertEqual(recs.first?.song.id, "twin-28bpm", "A natural +28 BPM acoustic twin must not lose to an inferior track merely matching ±12 BPM")
    }

    @MainActor
    func testForYouRefreshSaltRotatesSelectionAcrossRefreshes() {
        let now = Date(timeIntervalSince1970: 1_797_150_000)
        let anchors = (0..<6).map { i in
            makeSong(id: "anc\(i)", title: "锚点\(i)", artist: "主歌手\(i)", album: "专辑\(i)")
        }
        let candidates = (0..<18).map { i in
            makeSong(id: "cand\(i)", title: "候选\(i)", artist: "候选歌手\(i)", album: "候选专辑\(i)")
        }
        let allSongs = anchors + candidates
        let entries: [(SubsonicSong, Double?, Double?, [Float])] = allSongs.enumerated().map { idx, song in
            let angle = Float(idx % 6) * 0.25
            return (song, 96.0 + Double(idx % 10), 0.45, unitVector(d0: cos(angle), d1: sin(angle), d2: 0.1))
        }
        let snapshot = makeMuseSnapshot(entries: entries)

        let first = PersonalizedRecommendationEngine.recommend(
            songs: allSongs,
            behavior: [],
            favorites: anchors,
            museSnapshot: snapshot,
            refreshSalt: 0,
            now: now,
            limit: 8
        ).map(\.id)
        let refreshed = PersonalizedRecommendationEngine.recommend(
            songs: allSongs,
            behavior: [],
            favorites: anchors,
            museSnapshot: snapshot,
            refreshSalt: 1,
            now: now,
            limit: 8
        ).map(\.id)

        XCTAssertEqual(first.count, 8)
        XCTAssertEqual(refreshed.count, 8)
        XCTAssertNotEqual(first, refreshed, "Tapping refresh should rotate the 8-card shelf")
    }

    private func unitVector(d0: Float, d1: Float, d2: Float) -> [Float] {
        var v = [Float](repeating: 0, count: 200)
        v[0] = d0
        v[1] = d1
        v[2] = d2
        let norm = sqrt(d0 * d0 + d1 * d1 + d2 * d2)
        if norm > 0 {
            v[0] /= norm
            v[1] /= norm
            v[2] /= norm
        }
        return v
    }

    private func makeMuseSnapshot(
        entries: [(song: SubsonicSong, bpm: Double?, energyPct: Double?, vec: [Float])]
    ) -> MuseFeatureSnapshot {
        var tracksByID: [String: MuseTrackFeature] = [:]
        var vectors: [Float] = []
        vectors.reserveCapacity(entries.count * 200)
        for (row, entry) in entries.enumerated() {
            tracksByID[entry.song.id] = MuseTrackFeature(
                id: entry.song.id,
                row: row,
                title: entry.song.title,
                author: entry.song.artist,
                album: entry.song.album,
                bpm: entry.bpm,
                energy: entry.energyPct,
                energyPct: entry.energyPct,
                mood: nil
            )
            vectors.append(contentsOf: entry.vec)
        }
        return MuseFeatureSnapshot(
            snapshotID: "test-snap",
            generatedAt: "2026-12-14T00:00:00Z",
            dimensions: 200,
            tracksByID: tracksByID,
            vectors: vectors
        )
    }

    @MainActor
    private func makeSong(
        id: String,
        title: String,
        artist: String,
        album: String
    ) -> SubsonicSong {
        SubsonicSong(
            id: id,
            title: title,
            artist: artist,
            album: album,
            duration: 180,
            suffix: "flac",
            bitRate: 960,
            coverArt: "cover-\(id)",
            isStarred: false
        )
    }

    @MainActor
    private func makeNowPlayingSong(
        from song: SubsonicSong
    ) -> NowPlayingSong {
        NowPlayingSong(
            id: song.id,
            title: song.title,
            artist: song.artist,
            album: song.album,
            duration: song.duration,
            streamURL: URL(fileURLWithPath: "/test/stream/\(song.id)"),
            artworkURL: nil,
            artworkIdentifier: song.coverArt
        )
    }
}
