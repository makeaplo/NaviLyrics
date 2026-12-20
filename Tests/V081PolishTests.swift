import CoreGraphics
import Foundation
import XCTest
@testable import NaviLyrics

final class V081PolishTests: XCTestCase {

    // MARK: - 1. Timed Lyrics Core Text Wrapping

    @MainActor
    func testTimedLyricsWeatherSentenceAvoidsOrphanOnLineAcrossWidths() {
        let sentence = "And the weight from on your toes"
        let fontSize: CGFloat = 34 * 1.02

        // Standard iPhone widths (328...408 pt): must break cleanly into 2 lines, never orphan "on".
        for width: CGFloat in [328, 343, 358, 361, 370, 382, 398, 408] {
            let lines = TimedLyricTextBuilder.plannedLines(
                in: sentence,
                constrainedWidth: width,
                fontSize: fontSize,
                fontWeight: .heavy,
                usesTimedRunBoundaries: true
            ).map { $0.trimmingCharacters(in: .whitespaces) }

            XCTAssertEqual(
                lines.count,
                2,
                "Expected 2 lines at width \(width), got: \(lines)"
            )
            XCTAssertFalse(
                lines.contains("on"),
                "Short word 'on' should never be orphaned on its own line at width \(width): \(lines)"
            )
        }

        // Narrower width (288 pt): naturally wraps to 3 balanced lines without orphaning "on".
        let narrowLines = TimedLyricTextBuilder.plannedLines(
            in: sentence,
            constrainedWidth: 288,
            fontSize: fontSize,
            fontWeight: .heavy,
            usesTimedRunBoundaries: true
        ).map { $0.trimmingCharacters(in: .whitespaces) }

        XCTAssertEqual(narrowLines.count, 3, "Expected 3 lines at narrow width 288: \(narrowLines)")
        XCTAssertFalse(narrowLines.contains("on"), "Orphan 'on' at narrow width: \(narrowLines)")
    }

    @MainActor
    func testTimedLyricsHandlesAccentedLatinAndMixedCJKCleanly() {
        let accented = "Déjà vu on your mind tonight"
        let accentedLines = TimedLyricTextBuilder.plannedLines(
            in: accented,
            constrainedWidth: 350,
            fontSize: 34,
            fontWeight: .heavy,
            usesTimedRunBoundaries: true
        )
        XCTAssertFalse(accentedLines.isEmpty)
        XCTAssertEqual(
            accentedLines.joined(separator: "").replacingOccurrences(of: " ", with: ""),
            accented.replacingOccurrences(of: " ", with: "")
        )

        let cjk = "故事的小黄花从出生那年就飘着童年的荡秋千"
        let cjkLines = TimedLyricTextBuilder.plannedLines(
            in: cjk,
            constrainedWidth: 340,
            fontSize: 34,
            fontWeight: .heavy,
            usesTimedRunBoundaries: true
        )
        XCTAssertGreaterThanOrEqual(cjkLines.count, 2)
        XCTAssertEqual(cjkLines.joined(), cjk)
    }

    // MARK: - 2. Search Duplicate Song Version Grouper

    func testSearchVersionGrouperGroupsAllTooWellVersionsCleanly() {
        let songs = [
            makeSong(
                id: "atw-10",
                title: "All Too Well (10 Minute Version) (Taylor's Version) (From The Vault)",
                artist: "Taylor Swift",
                album: "Red (Taylor's Version)",
                duration: 613,
                year: 2021
            ),
            makeSong(
                id: "atw-tv",
                title: "All Too Well (Taylor's Version)",
                artist: "Taylor Swift",
                album: "Red (Taylor's Version)",
                duration: 329,
                year: 2021
            ),
            makeSong(
                id: "atw-2012",
                title: "All Too Well",
                artist: "Taylor Swift",
                album: "Red",
                duration: 329,
                year: 2012
            ),
        ]

        let items = SearchSongVersionGrouper.group(songs)
        XCTAssertEqual(items.count, 1)

        guard case let .group(_, baseTitle, artist, entries) = items[0] else {
            return XCTFail("Expected a grouped version item")
        }
        XCTAssertEqual(baseTitle, "All Too Well")
        XCTAssertEqual(artist, "Taylor Swift")
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries[0].versionLabel, "10 Minute Version")
        XCTAssertTrue(entries[0].detailSubtitle.contains("2021"))
        XCTAssertTrue(entries[0].detailSubtitle.contains("From The Vault"))
        XCTAssertEqual(entries[1].versionLabel, "Taylor's Version")
        XCTAssertEqual(entries[2].versionLabel, "2012 年版")
        XCTAssertEqual(entries[2].detailSubtitle, "2012 · Red")
    }

    func testSearchVersionGrouperGroupsJapaneseMovieEditAndPreservesSinglesAndDistinctArtists() {
        let songs = [
            makeSong(
                id: "fenlie",
                title: "分裂(离开)",
                artist: "周杰伦",
                album: "八度空间",
                duration: 255,
                year: 2002
            ),
            makeSong(
                id: "rad-full",
                title: "愛にできることはまだあるかい",
                artist: "RADWIMPS",
                album: "天気の子",
                duration: 414,
                year: nil
            ),
            makeSong(
                id: "rad-edit",
                title: "愛にできることはまだあるかい (Movie edit)",
                artist: "RADWIMPS",
                album: "天気の子",
                duration: 150,
                year: nil
            ),
            makeSong(
                id: "cover-artist",
                title: "愛にできることはまだあるかい",
                artist: "Another Artist",
                album: "Covers",
                duration: 400,
                year: 2020
            ),
        ]

        let items = SearchSongVersionGrouper.group(songs)
        XCTAssertEqual(items.count, 3)

        guard case let .single(firstSong, firstIndex) = items[0] else {
            return XCTFail("Single track with parentheses should stay ungrouped")
        }
        XCTAssertEqual(firstSong.title, "分裂(离开)")
        XCTAssertEqual(firstIndex, 0)

        guard case let .group(_, baseTitle, artist, entries) = items[1] else {
            return XCTFail("RADWIMPS versions should be grouped")
        }
        XCTAssertEqual(baseTitle, "愛にできることはまだあるかい")
        XCTAssertEqual(artist, "RADWIMPS")
        XCTAssertEqual(entries.map(\.versionLabel), ["原版", "Movie edit"])
        XCTAssertEqual(entries.map(\.originalIndex), [1, 2])

        guard case let .single(otherArtistSong, otherIndex) = items[2] else {
            return XCTFail("Different artist with same title should not merge")
        }
        XCTAssertEqual(otherArtistSong.artist, "Another Artist")
        XCTAssertEqual(otherIndex, 3)
    }

    // MARK: - 3. Listening Recap Duration & 24h Distribution Explanation

    func testListeningRecapExplainsDominantSlotAndStandoutDaytimePeaks() {
        var hourly = Array(repeating: 0, count: 24)
        // Late-night total = 44 (dominant slot), while 10:00 and 11:00 are standout single-hour peaks (15 & 16)
        hourly[0] = 8
        hourly[1] = 10
        hourly[2] = 12
        hourly[3] = 9
        hourly[4] = 5
        hourly[10] = 15
        hourly[11] = 16

        let report = ListeningRecapReport(
            period: .weekly,
            generatedAt: Date(),
            totalSessions: 75,
            totalPlayedSeconds: (11 * 60 + 42) * 60,
            uniqueSongCount: 40,
            uniqueArtistCount: 18,
            averageCompletionRatio: 0.84,
            dominantSlot: .lateNight,
            hourlyCounts: hourly,
            topSongs: [],
            topArtists: [],
            personalityTitle: "深夜沉浸派",
            personalitySubtitle: "测试",
            isBackfilledFromHistory: false
        )

        XCTAssertEqual(report.listeningHours, 11)
        XCTAssertEqual(report.listeningRemainingMinutes, 42)
        XCTAssertEqual(report.compactListeningTime, "11 小时 42 分")
        XCTAssertEqual(report.standoutNonDominantHours, [10, 11])
        XCTAssertTrue(report.hourlyDistributionSummary.contains("深夜时段"))
        XCTAssertTrue(report.hourlyDistributionSummary.contains("上午 10 点和 11 点"))
    }

    // MARK: - 4. Home Recommendations Short Tags & Time-of-Day Titles

    func testRecommendationReasonShortTagsAndTimeSlotTitles() {
        XCTAssertEqual(RecommendationReason.timeOfDayArtist(.lateNight, "The Weeknd").shortTag, "深夜常听")
        XCTAssertEqual(RecommendationReason.acousticMatch("Diamonds").shortTag, "相似推荐")
        XCTAssertEqual(RecommendationReason.acousticDiscovery("Diamonds").shortTag, "同频发现")
        XCTAssertEqual(ListeningTimeSlot.morning.homeRecommendationsTitle, "清晨想听")
        XCTAssertEqual(ListeningTimeSlot.lateNight.homeRecommendationsTitle, "今晚想听")
    }

    // MARK: - 5. Playback Queue Manual Insert Badge & Preserved Status

    @MainActor
    func testHeartbeatRefreshReportsPreservedManualInserts() async throws {
        let suite = "V081Queue.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let player = PlayerStore(defaults: defaults)
        defer { player.reset() }

        let songA = makeNowPlaying(id: "a", title: "Current")
        let songB = makeNowPlaying(id: "b", title: "Manual Next")
        let songC = makeNowPlaying(id: "c", title: "Passive Tail")
        let fresh1 = makeNowPlaying(id: "f1", title: "Fresh Pick 1")
        let fresh2 = makeNowPlaying(id: "f2", title: "Fresh Pick 2")

        player.onHeartbeatReplenishNeeded = { _, _, _ in [fresh1, fresh2] }
        player.load(queue: [songA, songC], startingAt: 0, autoplay: false, source: .allSongs)
        player.enqueue([songB], afterCurrent: true)

        XCTAssertTrue(player.isManuallyQueued(at: 1))
        XCTAssertFalse(player.isManuallyQueued(at: 2))

        player.setHeartbeatMode(true)
        // Wait for async heartbeat replenishment task to commit
        for _ in 0..<40 where player.isHeartbeatReplenishing {
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertEqual(player.queue.map(\.id), ["a", "b", "f1", "f2"])
        XCTAssertTrue(player.isManuallyQueued(at: 1))
        XCTAssertFalse(player.isManuallyQueued(at: 2))
        XCTAssertEqual(player.heartbeatStatusMessage, "已换 2 首新推荐，保留你插播的 1 首")
    }

    // MARK: - 6. Durable Storage Migration, Dual-Route Merge & Instant Recommendation Fallback

    func testPersistentStorageMigratesLegacyCachesDirectoryAndCatalogFiles() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("V081Storage-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let appSupportRoot = tempRoot.appendingPathComponent("AppSupport/NaviLyrics", isDirectory: true)
        let cachesRoot = tempRoot.appendingPathComponent("Caches/NaviLyrics", isDirectory: true)
        let legacyInsights = cachesRoot.appendingPathComponent("AIInsights/accountHash", isDirectory: true)
        try fm.createDirectory(at: legacyInsights, withIntermediateDirectories: true)

        let legacyItem = legacyInsights.appendingPathComponent("item.json")
        try Data("{\"ok\":true}".utf8).write(to: legacyItem)

        let migratedDir = PersistentStoragePaths.durableDirectory(
            subpath: "AIInsights",
            legacyCachesSubpath: "AIInsights",
            appSupportRoot: appSupportRoot,
            cachesRoot: cachesRoot
        )
        let migratedFile = migratedDir.appendingPathComponent("accountHash/item.json")
        XCTAssertTrue(fm.fileExists(atPath: migratedFile.path))
        XCTAssertFalse(fm.fileExists(atPath: legacyItem.path))
        let excluded = try migratedDir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertNotEqual(excluded, true)

        // Catalog file migration keeps unrelated files intact and excludes large mirror from iCloud backup
        let catalogLegacy = cachesRoot.appendingPathComponent("library-catalog-acc1.json")
        let unrelatedLegacy = cachesRoot.appendingPathComponent("other.json")
        try Data("{}".utf8).write(to: catalogLegacy)
        try Data("{}".utf8).write(to: unrelatedLegacy)

        let catalogDest = PersistentStoragePaths.durableDirectory(
            subpath: "LibraryCatalog",
            excludeFromBackup: true,
            appSupportRoot: appSupportRoot,
            cachesRoot: cachesRoot
        )
        PersistentStoragePaths.migrateMatchingFiles(
            prefix: "library-catalog-",
            from: cachesRoot,
            to: catalogDest,
            excludeFromBackup: true
        )
        XCTAssertTrue(fm.fileExists(atPath: catalogDest.appendingPathComponent("library-catalog-acc1.json").path))
        XCTAssertFalse(fm.fileExists(atPath: catalogLegacy.path))
        XCTAssertTrue(fm.fileExists(atPath: unrelatedLegacy.path))
        let catalogExcluded = try catalogDest.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertEqual(catalogExcluded, true)
    }

    func testDualRouteMergeConsolidatesAIInsightsAndTranslations() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("V081Merge-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let insightCache = AIMusicInsightCache(
            rootDirectory: tempRoot.appendingPathComponent("AIInsights", isDirectory: true)
        )
        let translationStore = AITranslationRecordStore(
            rootDirectory: tempRoot.appendingPathComponent("AITranslations", isDirectory: true)
        )

        let primaryKey = "account-v1|https://primary.example|user"
        let lanKey = "account-v1|http://192.168.1.2:4533|user"

        let targetA = AIMusicInsightTarget.album(id: "alb-1", title: "八度空间", artist: "周杰伦", year: 2002, trackTitles: [])
        let targetB = AIMusicInsightTarget.artist(id: "art-1", name: "周杰伦", albumCount: 10, songCount: 100, albumSummaries: [])
        let insightA = AIMusicInsight(objectiveNotes: "objA", subjectiveNotes: "subA", listeningMood: "moodA", tags: ["华语"], generatedAt: Date(timeIntervalSince1970: 1000))
        let insightB = AIMusicInsight(objectiveNotes: "objB", subjectiveNotes: "subB", listeningMood: "moodB", tags: ["经典"], generatedAt: Date(timeIntervalSince1970: 2000))

        insightCache.save(insightA, for: targetA, accountKey: lanKey, model: "deepseek-chat")
        insightCache.save(insightB, for: targetB, accountKey: primaryKey, model: "deepseek-chat")
        insightCache.mergeAccount(from: lanKey, into: primaryKey)

        XCTAssertEqual(insightCache.cachedCount(accountKey: primaryKey), 2)
        XCTAssertEqual(insightCache.records(accountKey: primaryKey).count, 2)
        XCTAssertEqual(insightCache.cachedCount(accountKey: lanKey), 0)
        XCTAssertNotNil(insightCache.load(accountKey: primaryKey, targetKey: targetA.cacheKey))

        translationStore.recordTranslation(accountKey: lanKey, songID: "s-lan", title: "Weather", artist: "Novo Amor", album: "乐趣精选", lineCount: 24, model: "deepseek-chat")
        translationStore.recordTranslation(accountKey: primaryKey, songID: "s-pri", title: "All Too Well", artist: "Taylor Swift", album: "Red", lineCount: 40, model: "deepseek-chat")
        translationStore.markSkipped(accountKey: lanKey, songID: "s-cn")
        translationStore.mergeAccount(from: lanKey, into: primaryKey)

        XCTAssertEqual(translationStore.translatedCount(accountKey: primaryKey), 2)
        XCTAssertEqual(translationStore.skippedCount(accountKey: primaryKey), 1)
        XCTAssertEqual(translationStore.translatedCount(accountKey: lanKey), 0)
    }

    @MainActor
    func testRecommendationCacheProvidesInstantFallbackEvenWhenSignalsShift() throws {
        let suite = "V081RecFallback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let cache = PersonalizedRecommendationCache(defaults: defaults)
        cache.activate(serverURL: "account-v1|https://music.example|alice")
        let song = makeSong(id: "s1", title: "Weather", artist: "Novo Amor", album: "乐趣精选", duration: 230, year: 2017)
        let rec = PersonalizedRecommendation(song: song, reason: .acousticMatch("Anchor"), score: 0.9)

        cache.save([rec], librarySignature: "lib-1", signalSignature: "sig-old", now: Date(timeIntervalSinceNow: -86_400))

        // Strict lookup misses because signalSignature & age changed
        XCTAssertNil(cache.cachedRecommendations(librarySignature: "lib-1", signalSignature: "sig-new"))
        // Instant fallback still returns the saved picks so Home doesn't spin
        let fallback = cache.fallbackCachedRecommendations()
        XCTAssertEqual(fallback?.map(\.id), ["s1"])
    }

    // MARK: - 7. Editorial Home Heavy Rotation & Relative Timestamps

    @MainActor
    func testHeavyRotationExcludesSinglePlaysAndPrioritizesRecentLoops() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let daysAgo: (Double) -> Date = { now.addingTimeInterval(-$0 * 86_400) }

        let history = [
            ListeningHistoryItem(id: "once", title: "One Off", artist: "A", album: "Alb", duration: 200, artworkIdentifier: nil, lastPlayedAt: daysAgo(0), playCount: 1),
            ListeningHistoryItem(id: "stale", title: "Stale Classic", artist: "B", album: "Alb", duration: 200, artworkIdentifier: nil, lastPlayedAt: daysAgo(120), playCount: 9),
            ListeningHistoryItem(id: "recentLoop", title: "Fresh Obsession", artist: "C", album: "Alb", duration: 200, artworkIdentifier: nil, lastPlayedAt: daysAgo(3), playCount: 8),
            ListeningHistoryItem(id: "allTime", title: "True Anthem", artist: "D", album: "Alb", duration: 200, artworkIdentifier: nil, lastPlayedAt: daysAgo(40), playCount: 20),
        ]

        let heavy = HomeDiscoveryEngine.heavyRotationItems(
            from: history,
            limit: 8,
            now: now
        )
        // One-off play is excluded; recent 8-play loop (8*1.25=10.0) outranks 120d-old 9-play track (9*0.85=7.65),
        // while a 20-play anthem (20*1.0=20.0) stays at the top.
        XCTAssertEqual(heavy.map(\.id), ["allTime", "recentLoop", "stale"])
    }

    func testRelativePlayedLabelCoversChronologicalBuckets() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        let now = try XCTUnwrap(
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 15, minute: 0))
        )

        XCTAssertEqual(
            HomeDiscoveryEngine.relativePlayedLabel(from: now.addingTimeInterval(-45), now: now, calendar: calendar),
            "刚刚"
        )
        XCTAssertEqual(
            HomeDiscoveryEngine.relativePlayedLabel(from: now.addingTimeInterval(-15 * 60), now: now, calendar: calendar),
            "15 分钟前"
        )
        XCTAssertEqual(
            HomeDiscoveryEngine.relativePlayedLabel(from: now.addingTimeInterval(-3 * 3600), now: now, calendar: calendar),
            "3 小时前"
        )
        let yesterday = try XCTUnwrap(
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 21, minute: 0))
        )
        XCTAssertEqual(
            HomeDiscoveryEngine.relativePlayedLabel(from: yesterday, now: now, calendar: calendar),
            "昨天"
        )
        let fiveDaysAgo = try XCTUnwrap(
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 10, minute: 0))
        )
        XCTAssertEqual(
            HomeDiscoveryEngine.relativePlayedLabel(from: fiveDaysAgo, now: now, calendar: calendar),
            "5 天前"
        )
        let older = try XCTUnwrap(
            calendar.date(from: DateComponents(year: 2026, month: 11, day: 28, hour: 10, minute: 0))
        )
        XCTAssertEqual(
            HomeDiscoveryEngine.relativePlayedLabel(from: older, now: now, calendar: calendar),
            "11月28日"
        )
    }

    // MARK: - 8. Tesla-Style Recommendation Shadow Mode

    func testShadowCooldownPolicyIsZeroForProductionAndShortSessions() {
        // Production policy never applies any penalty
        XCTAssertFalse(RadioShadowPolicy.production.isEnabled)
        XCTAssertEqual(RadioShadowPolicy.production.penalty(priorSessionCount: 10, currentRoundCount: 1), 0)

        // Cooldown v1 leaves short sessions (0-1 plays) untouched, then gently ramps and caps
        let policy = RadioShadowPolicy.artistCooldownV1
        XCTAssertEqual(policy.penalty(priorSessionCount: 0, currentRoundCount: 0), 0)
        XCTAssertEqual(policy.penalty(priorSessionCount: 1, currentRoundCount: 0), 0)
        XCTAssertEqual(policy.penalty(priorSessionCount: 2, currentRoundCount: 0), 6.0)
        XCTAssertEqual(policy.penalty(priorSessionCount: 2, currentRoundCount: 1), 16.0)
        XCTAssertEqual(policy.penalty(priorSessionCount: 3, currentRoundCount: 0), 12.0)
        XCTAssertEqual(policy.penalty(priorSessionCount: 6, currentRoundCount: 0), 18.0)
    }

    @MainActor
    func testShadowEvaluationIncreasesDiversityWhenHeadlinerDominatesSessionHistory() throws {
        // Build a synthetic catalog with 2 headliner artists + 4 second-tier favorite artists,
        // all sharing identical acoustic vectors so cooldown cleanly surfaces the second tier.
        let baseVec: [Float] = [1, 0, 0, 0]
        var tracksByID: [String: MuseTrackFeature] = [:]
        var vectors: [Float] = []
        var catalog: [SubsonicSong] = []
        var behaviors: [PlaybackBehaviorSummary] = []
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        func addTrack(id: String, artist: String, plays: Int) {
            let song = makeSong(id: id, title: "Song \(id)", artist: artist, album: "Album \(artist)", duration: 220, year: 2022)
            let row = catalog.count
            catalog.append(song)
            tracksByID[id] = MuseTrackFeature(
                id: id,
                row: row,
                title: song.title,
                author: artist,
                album: song.album,
                bpm: 108,
                energy: 0.55,
                energyPct: 0.55,
                mood: ["pop"]
            )
            vectors.append(contentsOf: baseVec)
            var summary = PlaybackBehaviorSummary(
                song: NowPlayingSong(
                    id: id,
                    title: song.title,
                    artist: artist,
                    album: song.album,
                    duration: song.duration,
                    streamURL: URL(string: "navi-demo://song/\(id)")!,
                    artworkURL: nil
                )
            )
            summary.playCount = plays
            summary.completionCount = plays
            summary.lastPlayedAt = now.addingTimeInterval(-30 * 86_400)
            summary.lastCompletedAt = now.addingTimeInterval(-30 * 86_400)
            behaviors.append(summary)
        }

        // Headliners A & B have slightly higher all-time plays (15) than second-tier C/D/E/F (12)
        for i in 1...4 { addTrack(id: "a\(i)", artist: "Headliner A", plays: 15) }
        for i in 1...4 { addTrack(id: "b\(i)", artist: "Headliner B", plays: 15) }
        for i in 1...3 { addTrack(id: "c\(i)", artist: "Fav C", plays: 12) }
        for i in 1...3 { addTrack(id: "d\(i)", artist: "Fav D", plays: 12) }
        for i in 1...3 { addTrack(id: "e\(i)", artist: "Fav E", plays: 12) }
        for i in 1...3 { addTrack(id: "f\(i)", artist: "Fav F", plays: 12) }

        let muse = MuseFeatureSnapshot(
            snapshotID: "test-shadow-snap",
            generatedAt: "2026-12-21T00:00:00Z",
            dimensions: 4,
            tracksByID: tracksByID,
            vectors: vectors
        )

        // Simulate a long session where Headliner A & B each already played 4 times recently
        var recentHistory: [NowPlayingSong] = []
        for i in 1...4 {
            recentHistory.append(
                NowPlayingSong(
                    id: "hist-a\(i)", title: "Prev A\(i)", artist: "Headliner A", album: "Old",
                    duration: 210, streamURL: URL(string: "navi-demo://song/hist-a\(i)")!, artworkURL: nil
                )
            )
            recentHistory.append(
                NowPlayingSong(
                    id: "hist-b\(i)", title: "Prev B\(i)", artist: "Headliner B", album: "Old",
                    duration: 210, streamURL: URL(string: "navi-demo://song/hist-b\(i)")!, artworkURL: nil
                )
            )
        }

        let sharedSalt: UInt64 = 42
        let prodCtx = RadioContext(
            seed: nil, recent: recentHistory, avoidIDs: [], museSnapshot: muse,
            steerMode: .flow, shadowPolicy: .production, salt: sharedSalt
        )
        let prodSongs = PersonalizedRecommendationEngine.recommend(
            songs: catalog, behavior: behaviors, favorites: [],
            excludedSongIDs: [], timeOfDayProfile: nil, radio: prodCtx, now: now, limit: 6
        ).map(\.song)

        let record = RadioPlanner.evaluateShadowOffMain(
            policy: .artistCooldownV1,
            prodEngine: RadioContext.acousticVersion,
            trigger: "heartbeat_replenish",
            catalog: catalog,
            behaviorItems: behaviors,
            favorites: [],
            timeOfDayProfile: nil,
            mutedIDs: [],
            seed: nil,
            recent: recentHistory,
            avoidIDs: [],
            tags: [:],
            museSnapshot: muse,
            steerMode: .flow,
            salt: sharedSalt,
            limit: 6,
            prodSongs: prodSongs,
            prodReasons: [:],
            now: now
        )

        XCTAssertEqual(record.experimentID, "artist_cooldown_v1")
        XCTAssertGreaterThan(record.replacedCount, 0)
        XCTAssertGreaterThanOrEqual(record.shadowMetrics.uniqueArtistCount, record.prodMetrics.uniqueArtistCount)
        let prodHeadlinerCount = record.prodTracks.filter { $0.artist.hasPrefix("Headliner") }.count
        let shadowHeadlinerCount = record.shadowTracks.filter { $0.artist.hasPrefix("Headliner") }.count
        XCTAssertLessThan(shadowHeadlinerCount, prodHeadlinerCount)
    }

    @MainActor
    func testAnalyticsEventStorePersistsUploadsAndClearsShadowEvaluations() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ShadowStore.\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "ShadowStoreDefaults.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AnalyticsEventStore(storageDirectory: dir, defaults: defaults)
        let metrics = ShadowRoundMetrics(
            trackCount: 1, uniqueArtistCount: 1, topArtistName: "A", topArtistCount: 1,
            topArtistShare: 1.0, avgAcousticSimilarity: 0.9, avgBPMJump: nil, adjacentSameArtistCount: 0
        )
        let rec = ShadowEvaluationRecord(
            id: "sh-1", createdAt: Date(), experimentID: "artist_cooldown_v1",
            experimentName: "长听跨轮歌手降温 v1", prodEngine: "local-v3",
            shadowEngine: "local-v3-shadow:artist_cooldown_v1", steerMode: "flow",
            trigger: "heartbeat_replenish", seedSongID: nil, seedTitle: nil, seedArtist: nil,
            sessionWindowSize: 12, candidateCount: 100, overlapCount: 0, replacedCount: 1,
            prodMetrics: metrics, shadowMetrics: metrics, prodTracks: [], shadowTracks: [], elapsedMs: 5.2
        )
        store.recordShadowEvaluation(rec)
        store.persistNow()

        let reloaded = AnalyticsEventStore(storageDirectory: dir, defaults: defaults)
        XCTAssertEqual(reloaded.pendingShadowEvaluations.map(\.id), ["sh-1"])
        let batch = reloaded.makeUploadBatch(trigger: "test")
        XCTAssertEqual(batch.shadowEvaluations?.map(\.id), ["sh-1"])
        reloaded.markUploaded(batch: batch)
        XCTAssertTrue(reloaded.pendingShadowEvaluations.isEmpty)
    }

    // MARK: - Helpers

    private func makeSong(
        id: String,
        title: String,
        artist: String,
        album: String,
        duration: TimeInterval,
        year: Int?
    ) -> SubsonicSong {
        SubsonicSong(
            id: id,
            title: title,
            artist: artist,
            album: album,
            duration: duration,
            suffix: "flac",
            bitRate: 900,
            coverArt: nil,
            isStarred: false,
            year: year
        )
    }

    private func makeNowPlaying(id: String, title: String) -> NowPlayingSong {
        NowPlayingSong(
            id: id,
            title: title,
            artist: "Artist",
            album: "Album",
            duration: 200,
            streamURL: URL(string: "navi-demo://song/\(id)")!,
            artworkURL: nil
        )
    }
}
