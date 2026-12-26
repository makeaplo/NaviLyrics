import Foundation
import XCTest
@testable import NaviLyrics

final class AppleReunionTests: XCTestCase {
    private struct MockTransport: AnalyticsHTTPTransport {
        let routes: [String: (Int, Data)]

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let url = try XCTUnwrap(request.url)
            let path = url.path
            let (status, body) = routes[path] ?? (404, Data("{\"error\":\"not_found\"}".utf8))
            let response = try XCTUnwrap(
                HTTPURLResponse(
                    url: url,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )
            )
            return (body, response)
        }
    }

    private func makeSong(
        id: String,
        artist: String,
        title: String,
        album: String = "Test Album"
    ) -> SubsonicSong {
        SubsonicSong(
            id: id,
            title: title,
            artist: artist,
            album: album,
            duration: 210,
            suffix: "flac",
            bitRate: 960,
            coverArt: nil,
            isStarred: false
        )
    }

    private func makeEntry(
        artist: String,
        title: String,
        qualifyingDays: Int = 6,
        qualifyingDates: [String]? = nil,
        lastQualifyingDate: String = "2024-06-15",
        appleTrackIDCount: Int = 1
    ) -> AppleReunionEntry {
        AppleReunionEntry(
            normArtist: AppleReunionEngine.normalizeText(artist),
            normTitle: AppleReunionEngine.normalizeText(title),
            displayArtist: artist,
            displayTitle: title,
            qualifyingDays: qualifyingDays,
            qualifyingPlays: qualifyingDays * 2,
            qualifyingDates: qualifyingDates,
            totalDays: qualifyingDays,
            totalPlays: qualifyingDays * 2,
            lastQualifyingDate: lastQualifyingDate,
            lastPlayedDate: lastQualifyingDate,
            appleTrackIDCount: appleTrackIDCount
        )
    }

    private func makeNowPlaying(id: String, title: String, artist: String = "Artist") -> NowPlayingSong {
        NowPlayingSong(
            id: id,
            title: title,
            artist: artist,
            album: "Album",
            duration: 200,
            streamURL: URL(string: "navi-demo://\(id)")!,
            artworkURL: nil,
            artworkIdentifier: nil,
            suffix: "flac",
            bitRate: 900
        )
    }

    private func isoDate(_ day: String) -> Date {
        AppleReunionEngine.parseISODayEnd(day)!
    }

    // MARK: - 1. Normalization & Version Isolation

    func testNormalizationUnifiesTraditionalSimplifiedAndPreservesVersions() {
        XCTAssertEqual(
            AppleReunionEngine.normalizeText("周杰倫"),
            AppleReunionEngine.normalizeText("周杰伦")
        )
        XCTAssertEqual(
            AppleReunionEngine.normalizeText("給我一首歌的時間"),
            AppleReunionEngine.normalizeText("给我一首歌的时间")
        )
        XCTAssertEqual(
            AppleReunionEngine.normalizeText("All Too Well (Taylor’s Version)"),
            AppleReunionEngine.normalizeText("all too well (taylor's version)")
        )
        XCTAssertNotEqual(
            AppleReunionEngine.normalizeText("晴天"),
            AppleReunionEngine.normalizeText("晴天 (Live)")
        )
        XCTAssertNotEqual(
            AppleReunionEngine.normalizeText("Blank Space"),
            AppleReunionEngine.normalizeText("Blank Space (Acoustic)")
        )
    }

    // MARK: - 2. Strict Matching & Smart Local Play Exclusion

    func testMatchingEnforcesUniquenessVersionSafetyAndSmartLocalPlayExclusion() {
        let entries = [
            makeEntry(artist: "周杰倫", title: "給我一首歌的時間", qualifyingDays: 12, lastQualifyingDate: "2024-06-10"),
            makeEntry(artist: "Ed Sheeran", title: "Galway Girl", qualifyingDays: 9, lastQualifyingDate: "2026-05-08"),
            makeEntry(artist: "Taylor Swift", title: "Blank Space", qualifyingDays: 10, lastQualifyingDate: "2025-01-11"),
            makeEntry(artist: "Adele", title: "Rolling in the Deep", qualifyingDays: 8, lastQualifyingDate: "2025-03-04"),
            makeEntry(artist: "Sia", title: "Chandelier", qualifyingDays: 7, lastQualifyingDate: "2024-09-20"),
            makeEntry(artist: "IU", title: "Celebrity", qualifyingDays: 2, lastQualifyingDate: "2024-07-01"),
            makeEntry(artist: "Coldplay", title: "Yellow", qualifyingDays: 6, lastQualifyingDate: "2024-04-02"),
        ]

        let catalog = [
            // Traditional -> Simplified exact single match
            makeSong(id: "jay-1", artist: "周杰伦", title: "给我一首歌的时间"),
            // Pre-import Vault date (2026-05-08 <= 2026-12-11): must REMAIN eligible!
            makeSong(id: "ed-1", artist: "Ed Sheeran", title: "Galway Girl"),
            // Live version must NOT match studio entry; studio entry matches only if exact
            makeSong(id: "ts-live", artist: "Taylor Swift", title: "Blank Space (Live)"),
            // Played locally in NaviLyrics sessions: must be EXCLUDED
            makeSong(id: "adele-1", artist: "Adele", title: "Rolling in the Deep"),
            // Played locally AFTER Apple export max date (2026-12-20 > 2026-12-11): must be EXCLUDED
            makeSong(id: "sia-1", artist: "Sia", title: "Chandelier"),
            // Below qualifyingDays >= 3 threshold: must be EXCLUDED
            makeSong(id: "iu-1", artist: "IU", title: "Celebrity"),
            // Ambiguous duplicate in Navidrome catalog: must be SKIPPED rather than guessed
            makeSong(id: "cp-1", artist: "Coldplay", title: "Yellow", album: "Parachutes"),
            makeSong(id: "cp-2", artist: "Coldplay", title: "Yellow", album: "Greatest Hits"),
        ]

        let historyDates: [String: Date] = [
            "ed-1": isoDate("2026-05-08"),   // old Dec 19 imported Vault timestamp
            "sia-1": isoDate("2026-12-20"),  // genuine post-export local play
        ]

        let picks = AppleReunionEngine.matchCandidates(
            entries: entries,
            catalogSongs: catalog,
            localPlayedSongIDs: ["adele-1"],
            historyLastPlayedDates: historyDates,
            importMaxDate: "2026-12-11",
            excludedSongIDs: [],
            rejectedSongIDs: []
        )

        XCTAssertEqual(picks.map(\.id), ["jay-1", "ed-1"])
        XCTAssertEqual(picks[0].reasonText, "曾在 12 天里听过 · 上次记录在 2024 年 6 月")
        XCTAssertEqual(picks[1].reasonText, "曾在 9 天里听过 · 上次记录在 2026 年 5 月")
    }

    // MARK: - 3. Daily Lock, Artist Diversity, 14-Day Cooldown & Wrong-Match Refill

    @MainActor
    func testDailyShelfLocksPerDayLimitsOnePerArtistEnforcesCooldownAndRefillsWrongMatch() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ReunionTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempDir) }
        let suite = "ReunionSuite.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let entries = [
            makeEntry(artist: "周杰伦", title: "晴天", qualifyingDays: 20, lastQualifyingDate: "2024-03-01"),
            makeEntry(artist: "周杰伦", title: "花海", qualifyingDays: 19, lastQualifyingDate: "2024-03-02"),
            makeEntry(artist: "林俊杰", title: "江南", qualifyingDays: 15, lastQualifyingDate: "2024-04-01"),
            makeEntry(artist: "孙燕姿", title: "遇见", qualifyingDays: 12, lastQualifyingDate: "2024-05-01"),
            makeEntry(artist: "陈奕迅", title: "十年", qualifyingDays: 10, lastQualifyingDate: "2024-06-01"),
            makeEntry(artist: "王菲", title: "红豆", qualifyingDays: 9, lastQualifyingDate: "2024-07-01"),
            // Mid-frequency "发如雪" gem: only 4 days, but most recently cooled down -> wins Slot 3!
            makeEntry(artist: "陶喆", title: "爱很简单", qualifyingDays: 4, lastQualifyingDate: "2026-09-01"),
        ]
        let payload = AppleReunionPayload(
            status: "ok",
            schemaVersion: 1,
            snapshotID: "snap-1",
            importedAt: "2026-12-26T00:00:00Z",
            sha256: "abc",
            sourceFile: "Play History Daily Tracks.csv",
            dateRange: AppleReunionDateRange(min: "2018-01-01", max: "2026-12-11", cutoff90d: "2026-09-12"),
            stats: AppleReunionStats(totalRows: 100, audioRows: 100, skippedNonAudio: 0, uniqueSongs: 7, qualifyingCount: 7),
            entries: entries
        )
        let manifest = AppleReunionPayload(
            status: "ok",
            schemaVersion: 1,
            snapshotID: "snap-1",
            importedAt: "2026-12-26T00:00:00Z",
            sha256: "abc",
            sourceFile: "Play History Daily Tracks.csv",
            dateRange: payload.dateRange,
            stats: payload.stats,
            entries: nil
        )
        let transport = MockTransport(routes: [
            "/api/v1/reunion/manifest": (200, try JSONEncoder().encode(manifest)),
            "/api/v1/reunion/entries": (200, try JSONEncoder().encode(payload)),
        ])

        let store = AppleReunionStore(rootDirectory: tempDir, transport: transport, defaults: defaults)
        let synced = await store.sync(baseURL: URL(string: "http://example.local:8787")!, token: "", account: "acc-1")
        XCTAssertTrue(synced)
        XCTAssertEqual(store.entryCount, 7)

        let catalog = [
            makeSong(id: "j1", artist: "周杰伦", title: "晴天"),
            makeSong(id: "j2", artist: "周杰伦", title: "花海"),
            makeSong(id: "jj", artist: "林俊杰", title: "江南"),
            makeSong(id: "syz", artist: "孙燕姿", title: "遇见"),
            makeSong(id: "eason", artist: "陈奕迅", title: "十年"),
            makeSong(id: "faye", artist: "王菲", title: "红豆"),
            makeSong(id: "dt", artist: "陶喆", title: "爱很简单"),
        ]

        let day1 = isoDate("2026-12-26")
        let picksDay1 = store.resolveDailyPicks(
            catalogSongs: catalog,
            localPlayedSongIDs: [],
            historyItems: [],
            excludedSongIDs: [],
            limit: 3,
            now: day1
        )
        // Must pick max 1 Jay Chou song ("j1") + 2nd highest ACT-R ("jj") + Slot 3 most recently cooled-down ("dt")!
        XCTAssertEqual(picksDay1.map(\.id), ["j1", "jj", "dt"])
        XCTAssertEqual(picksDay1.map(\.slotKind), [.memoryDecay, .memoryDecay, .recentlyCooledDown])

        // Exposure recorded today must NOT disturb today's locked picks
        for pick in picksDay1 {
            store.recordExposure(songID: pick.id, at: day1)
        }
        let picksDay1Again = store.resolveDailyPicks(
            catalogSongs: catalog,
            localPlayedSongIDs: [],
            historyItems: [],
            excludedSongIDs: [],
            limit: 3,
            now: day1
        )
        XCTAssertEqual(picksDay1Again.map(\.id), ["j1", "jj", "dt"])

        // Marking Slot 2 ("jj", memoryDecay) as wrong match removes it and refills with next ACT-R ("syz")
        // while keeping locked Slot 1 ("j1") and Slot 3 ("dt") intact!
        store.markWrongMatch(songID: "jj")
        let picksAfterWrongMatch = store.resolveDailyPicks(
            catalogSongs: catalog,
            localPlayedSongIDs: [],
            historyItems: [],
            excludedSongIDs: [],
            limit: 3,
            now: day1
        )
        XCTAssertEqual(picksAfterWrongMatch.map(\.id), ["j1", "dt", "syz"])
        store.recordExposure(songID: "syz", at: day1)

        // Next day: tracks exposed yesterday enter 7-day cooldown -> completely fresh 2+1 batch!
        let day2 = day1.addingTimeInterval(86_400)
        let picksDay2 = store.resolveDailyPicks(
            catalogSongs: catalog,
            localPlayedSongIDs: [],
            historyItems: [],
            excludedSongIDs: [],
            limit: 3,
            now: day2
        )
        XCTAssertEqual(picksDay2.map(\.id), ["j2", "eason", "faye"])
        XCTAssertEqual(picksDay2.map(\.slotKind), [.memoryDecay, .memoryDecay, .recentlyCooledDown])

        // Day 8 (after 7-day cooldown expires): day-1 tracks become eligible again,
        // while a currently playing track ("j1") is excluded from fresh selection!
        let day8 = day1.addingTimeInterval(8 * 86_400)
        let picksDay8WhilePlayingJ1 = store.resolveDailyPicks(
            catalogSongs: catalog,
            localPlayedSongIDs: [],
            historyItems: [],
            excludedSongIDs: [],
            currentlyPlayingSongID: "j1",
            limit: 3,
            now: day8
        )
        XCTAssertFalse(picksDay8WhilePlayingJ1.map(\.id).contains("j1"))
        XCTAssertEqual(picksDay8WhilePlayingJ1.count, 3)

        // Once today's shelf is locked, tapping one of its tracks to play keeps it locked (no jump under finger)
        let tappedLockedID = try XCTUnwrap(picksDay8WhilePlayingJ1.first?.id)
        let picksDay8AfterTap = store.resolveDailyPicks(
            catalogSongs: catalog,
            localPlayedSongIDs: [],
            historyItems: [],
            excludedSongIDs: [],
            currentlyPlayingSongID: tappedLockedID,
            limit: 3,
            now: day8
        )
        XCTAssertEqual(picksDay8AfterTap.map(\.id), picksDay8WhilePlayingJ1.map(\.id))

        // Persistence across restart & one-tap clear
        let reloaded = AppleReunionStore(rootDirectory: tempDir, transport: transport, defaults: defaults)
        reloaded.activate(account: "acc-1")
        XCTAssertTrue(reloaded.hasImportedData)
        XCTAssertTrue(reloaded.rejectedSongIDs.contains("jj"))

        reloaded.clear(for: "acc-1")
        XCTAssertFalse(reloaded.hasImportedData)
        XCTAssertTrue(reloaded.rejectedSongIDs.isEmpty)
        XCTAssertTrue(reloaded.exposedDatesBySongID.isEmpty)
    }

    // MARK: - 4. PlayerStore.playInsertedNow Preserves Queue & Heartbeat State

    @MainActor
    func testPlayInsertedNowInsertsAfterCurrentWithoutWipingQueueOrEnablingHeartbeat() throws {
        let suite = "ReunionPlayer.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let player = PlayerStore(defaults: defaults)
        defer { player.reset() }

        let songA = makeNowPlaying(id: "a", title: "Song A")
        let songB = makeNowPlaying(id: "b", title: "Song B")
        let songC = makeNowPlaying(id: "c", title: "Song C")
        let reunionSong = makeNowPlaying(id: "reunion-1", title: "Galway Girl")

        // Empty queue case: loads cleanly without starting Heartbeat Mode
        player.playInsertedNow(reunionSong, autoplay: false, source: .homeRediscover)
        XCTAssertEqual(player.queue.map(\.id), ["reunion-1"])
        XCTAssertEqual(player.currentSong?.id, "reunion-1")
        XCTAssertFalse(player.isHeartbeatModeEnabled)

        // Existing queue case: inserts immediately after current track and jumps to it, keeping B & C intact
        player.load(queue: [songA, songB, songC], startingAt: 0, autoplay: false, shuffle: false, source: .album)
        XCTAssertFalse(player.isHeartbeatModeEnabled)

        player.playInsertedNow(
            reunionSong,
            autoplay: false,
            source: .homeRediscover,
            recommendationEngine: AppleReunionEngine.strategyVersion,
            rank: 3,
            slotKind: AppleReunionPick.SlotKind.recentlyCooledDown.rawValue
        )
        XCTAssertEqual(player.queue.map(\.id), ["a", "reunion-1", "b", "c"])
        XCTAssertEqual(player.queueIndex, 1)
        XCTAssertEqual(player.currentSong?.id, "reunion-1")
        XCTAssertTrue(player.isManuallyQueued(at: 1))
        XCTAssertFalse(player.isHeartbeatModeEnabled)
        XCTAssertEqual(player.recommendationAttribution?["source"], "home_rediscover")
        XCTAssertEqual(player.recommendationAttribution?["engine"], AppleReunionEngine.strategyVersion)
        XCTAssertEqual(player.recommendationAttribution?["slotKind"], "recent_cooldown")
        XCTAssertEqual(player.recommendationAttribution?["automatic"], "false")

        // Moving to original album track B must NOT inherit home_rediscover attribution
        player.playQueueItem(at: 2, autoplay: false)
        XCTAssertNil(player.recommendationAttribution)
    }

    // MARK: - 5. Exact ACT-R Power-Law Memory Decay Formula

    func testACTRMemoryScoreMatchesExactPowerLawFormula() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let ref = try XCTUnwrap(AppleReunionEngine.parseISODayStart("2026-12-26"))
        func dayMinus(_ days: Int) -> String {
            let d = ref.addingTimeInterval(-Double(days) * 86_400)
            return AppleReunionEngine.localDayKey(for: d, calendar: cal)
        }
        // 100, 144, 225 days ago -> 1/10 + 1/12 + 1/15 = 0.25 exactly
        let entry = makeEntry(
            artist: "周杰伦",
            title: "发如雪",
            qualifyingDays: 3,
            qualifyingDates: [dayMinus(225), dayMinus(144), dayMinus(100)],
            lastQualifyingDate: dayMinus(100)
        )
        let score = AppleReunionEngine.memoryScore(for: entry, referenceDate: ref, calendar: cal)
        XCTAssertEqual(score, 0.25, accuracy: 1e-9)
    }

    // MARK: - 6. Queue-Entry Attribution Isolation & Persistence Across Restarts

    @MainActor
    func testPerEntryAttributionIsolatesForYouHeartbeatReunionAndPersists() throws {
        let suite = "ReunionAttr.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let player = PlayerStore(defaults: defaults)
        defer { player.reset() }

        let f1 = makeNowPlaying(id: "f1", title: "For You Pick 1")
        let f2 = makeNowPlaying(id: "f2", title: "For You Pick 2")
        let h1 = makeNowPlaying(id: "h1", title: "Heartbeat 1")
        let h2 = makeNowPlaying(id: "h2", title: "Heartbeat 2")
        let r1 = makeNowPlaying(id: "r1", title: "Reunion Track")

        // Simulate global activeRecommendationEngine set by an earlier Heartbeat session
        player.activeRecommendationEngine = "muse-v3"

        // Tapping For You index 0 must bind `for-you-v3-muse` directly to entries, not global `muse-v3`!
        player.load(
            queue: [f1, f2],
            startingAt: 0,
            autoplay: false,
            shuffle: false,
            source: .homeRecommend,
            recommendationEngine: "for-you-v3-muse",
            shelfID: "shelf-99"
        )
        XCTAssertEqual(player.recommendationAttribution?["engine"], "for-you-v3-muse")
        XCTAssertEqual(player.recommendationAttribution?["source"], "home_recommend")
        XCTAssertEqual(player.recommendationAttribution?["automatic"], "false")
        XCTAssertEqual(player.recommendationAttribution?["shelfID"], "shelf-99")

        // Advancing to auto-queued f2 keeps `for-you-v3-muse` with `automatic = true`
        player.playQueueItem(at: 1, autoplay: false)
        XCTAssertEqual(player.recommendationAttribution?["engine"], "for-you-v3-muse")
        XCTAssertEqual(player.recommendationAttribution?["automatic"], "true")

        // Load Heartbeat queue, then insert a Reunion track mid-queue:
        // H1 & H2 keep `muse-v3 / heartbeat_mode`, R1 gets `apple-reunion-actr-2plus1-v1 / home_rediscover`
        player.load(
            queue: [h1, h2],
            startingAt: 0,
            autoplay: false,
            shuffle: false,
            source: .heartbeatMode,
            recommendationEngine: "muse-v3"
        )
        player.playInsertedNow(
            r1,
            autoplay: false,
            source: .homeRediscover,
            recommendationEngine: AppleReunionEngine.strategyVersion,
            rank: 1,
            slotKind: "memory_decay"
        )
        XCTAssertEqual(player.recommendationAttribution?["source"], "home_rediscover")
        XCTAssertEqual(player.recommendationAttribution?["engine"], AppleReunionEngine.strategyVersion)
        XCTAssertEqual(player.recommendationAttribution?["automatic"], "false")

        // Advancing back to H2 resumes exact Heartbeat attribution
        player.playQueueItem(at: 2, autoplay: false)
        XCTAssertEqual(player.recommendationAttribution?["source"], "heartbeat_mode")
        XCTAssertEqual(player.recommendationAttribution?["engine"], "muse-v3")
        XCTAssertEqual(player.recommendationAttribution?["automatic"], "true")

        // Verify PlaybackPersistenceStore round-trips `entryAttributionByID` cleanly
        let persistence = PlaybackPersistenceStore(defaults: defaults)
        let idA = UUID()
        let idB = UUID()
        let attrMap: [UUID: QueueEntryAttribution] = [
            idA: QueueEntryAttribution(source: .homeRediscover, engine: AppleReunionEngine.strategyVersion, automatic: false, rank: 3, slotKind: "recent_cooldown"),
            idB: QueueEntryAttribution(source: .heartbeatMode, engine: "muse-v3", automatic: true),
        ]
        persistence.saveSnapshot(
            account: "https://demo.local|user",
            queue: [r1, h2],
            queueEntryIDs: [idA, idB],
            queueIndex: 0,
            resolvedDuration: 200,
            progress: 12,
            queueRevision: "rev-1",
            source: .heartbeatMode,
            recommendedEntryIDs: [idB],
            explicitManualEntryIDs: [idA],
            entryAttributionByID: attrMap
        )
        let client = SubsonicClient(
            baseURL: URL(string: "https://demo.local")!,
            username: "user",
            password: "pw"
        )
        let restored = try XCTUnwrap(persistence.loadRestoredState(for: "https://demo.local|user", using: client))
        XCTAssertEqual(restored.entryAttributionByID[idA], attrMap[idA])
        XCTAssertEqual(restored.entryAttributionByID[idB], attrMap[idB])
    }

    // MARK: - 7. Confidence Tiering (High-Confidence Single-ID First, Multi-ID Supplement)

    func testConfidenceTieringPrefersSingleAppleIDBeforeMultiIDSupplements() {
        let day = isoDate("2026-12-26")
        let candidates = [
            AppleReunionPick(
                song: makeSong(id: "multi-huge", artist: "Taylor Swift", title: "Bejeweled"),
                entry: makeEntry(artist: "Taylor Swift", title: "Bejeweled", qualifyingDays: 40, lastQualifyingDate: "2026-09-01", appleTrackIDCount: 3)
            ),
            AppleReunionPick(
                song: makeSong(id: "single-1", artist: "Stalking Gia", title: "Second Nature"),
                entry: makeEntry(artist: "Stalking Gia", title: "Second Nature", qualifyingDays: 20, lastQualifyingDate: "2026-04-11", appleTrackIDCount: 1)
            ),
            AppleReunionPick(
                song: makeSong(id: "single-2", artist: "蔡健雅", title: "十万毫升泪水"),
                entry: makeEntry(artist: "蔡健雅", title: "十万毫升泪水", qualifyingDays: 10, lastQualifyingDate: "2026-08-24", appleTrackIDCount: 1)
            ),
        ]

        // Slots 1 & 2 prefer single-ID tracks ("single-1", "single-2"), and multi-ID ("multi-huge") supplements Slot 3!
        let picks = AppleReunionEngine.selectDailyPicks(
            candidates: candidates,
            lockedSongIDsForToday: [],
            exposedDatesBySongID: [:],
            limit: 3,
            now: day
        )
        XCTAssertEqual(picks.map(\.id), ["single-1", "single-2", "multi-huge"])
    }
}
