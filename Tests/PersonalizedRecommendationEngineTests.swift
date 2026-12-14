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
    func testForYouLateNightCircadianCoherencePrefersCalmOverHighEnergy() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let lateNight = calendar.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 23, minute: 30))!

        let anchor = makeSong(id: "anchor", title: "夜晚锚点", artist: "锚点歌手", album: "锚点专辑")
        let calm = makeSong(id: "calm", title: "深夜微风", artist: "舒缓歌手", album: "舒缓专辑")
        let loud = makeSong(id: "loud", title: "燃爆电音", artist: "炸裂歌手", album: "炸裂专辑")

        let vec = unitVector(d0: 1, d1: 0, d2: 0)
        let snapshot = makeMuseSnapshot(entries: [
            (anchor, 115, 0.55, vec),
            (calm, 86, 0.25, vec),
            (loud, 155, 0.95, vec),
        ])

        let recs = PersonalizedRecommendationEngine.recommend(
            songs: [loud, calm],
            behavior: [],
            favorites: [anchor],
            timeOfDayProfile: TimeOfDayAffinityProfile(slot: .lateNight, artistAffinities: [:], songAffinities: [:]),
            museSnapshot: snapshot,
            now: lateNight,
            limit: 2
        )
        XCTAssertEqual(recs.first?.song.id, "calm")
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
