import Foundation
import XCTest
@testable import NaviLyrics

final class V04FeaturesTests: XCTestCase {
    private nonisolated final class StubTransport: SubsonicTransport, @unchecked Sendable {
        let handler: @Sendable (URLRequest) throws -> [String: Any]
        init(handler: @escaping @Sendable (URLRequest) throws -> [String: Any]) {
            self.handler = handler
        }
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let payload = try handler(request)
            let data = try JSONSerialization.data(withJSONObject: ["subsonic-response": payload])
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (data, response)
        }
    }

    @MainActor
    func testUserSelectedLyricsSurvivesClearingDiskCacheAndRestoresCleanly() async throws {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NaviLyrics-v04-cache-\(UUID().uuidString)", isDirectory: true)
        let overrideDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NaviLyrics-v04-user-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: cacheDir)
            try? FileManager.default.removeItem(at: overrideDir)
        }

        let diskCache = LyricsDiskCache(rootDirectory: cacheDir)
        let overrideStore = UserLyricsOverrideStore(rootDirectory: overrideDir)
        let transport = StubTransport { _ in
            [
                "status": "ok",
                "lyrics": ["value": "[00:05.00]Server original line"],
            ]
        }
        let client = SubsonicClient(
            baseURL: URL(string: "https://nas.example.com")!,
            username: "Alice",
            password: "pw",
            transport: transport
        )
        let song = NowPlayingSong(
            id: "song-protect-1",
            title: "New Romantics",
            artist: "Taylor Swift",
            album: "1989",
            duration: 230,
            streamURL: URL(string: "https://nas.example.com/rest/stream.view?id=song-protect-1&format=raw")!,
            artworkURL: nil
        )

        NaviLyricsStore.clearSharedCache()
        let store = NaviLyricsStore(
            client: client,
            allowsExternalFallback: false,
            externalProvider: nil,
            diskCache: diskCache,
            userOverrideStore: overrideStore
        )

        // 1. Initial load reads server lyrics
        await store.load(for: song)
        XCTAssertEqual(store.lyrics.first?.text, "Server original line")
        XCTAssertEqual(store.lyricsOrigin, .navidrome)
        XCTAssertFalse(store.isUserSelectedOverride)

        // 2. Apply user-selected LRCLIB candidate
        let candidate = ExternalLyricsCandidate(
            id: "lrclib-101",
            trackName: "New Romantics (Deluxe)",
            artistName: "Taylor Swift",
            albumName: "1989 (Deluxe)",
            duration: 230,
            isSynced: true,
            rawLRC: "[00:10.00]The best people in life are free",
            previewLines: ["The best people in life are free"]
        )
        let applied = await store.applySelectedCandidate(candidate, for: song)
        XCTAssertTrue(applied)
        XCTAssertEqual(store.lyrics.first?.text, "The best people in life are free")
        XCTAssertEqual(store.lyricsOrigin, .lrclibSelected)
        XCTAssertTrue(store.isUserSelectedOverride)

        // 3. Clear both memory cache and disk cache — user selection must survive!
        let accountKey = NaviLyricsStore.accountCacheKey(for: client)
        diskCache.clearAccount(accountKey: accountKey)
        NaviLyricsStore.clearSharedCache()

        await store.load(for: song)
        XCTAssertEqual(store.lyrics.first?.text, "The best people in life are free")
        XCTAssertEqual(store.lyricsOrigin, .lrclibSelected)
        XCTAssertTrue(store.isUserSelectedOverride)
        XCTAssertEqual(overrideStore.overrideCount(accountKey: accountKey), 1)

        // 4. Restore server original lyrics
        await store.restoreServerLyrics(for: song)
        XCTAssertEqual(store.lyrics.first?.text, "Server original line")
        XCTAssertEqual(store.lyricsOrigin, .navidrome)
        XCTAssertFalse(store.isUserSelectedOverride)
        XCTAssertEqual(overrideStore.overrideCount(accountKey: accountKey), 0)
    }

    func testLRCLIBCandidateRankingPrefersSyncedAndExactDuration() {
        let records = [
            LRCLIBTrackRecord(
                id: 1,
                trackName: "New Romantics (Live)",
                artistName: "Taylor Swift",
                albumName: "World Tour",
                duration: 265,
                instrumental: false,
                plainLyrics: "Live plain",
                syncedLyrics: "[00:10.00]Live line"
            ),
            LRCLIBTrackRecord(
                id: 2,
                trackName: "New Romantics",
                artistName: "Taylor Swift",
                albumName: "1989 (Deluxe)",
                duration: 230,
                instrumental: false,
                plainLyrics: "Plain",
                syncedLyrics: "[ti:New Romantics]\n[00:12.34]The best people in life are free\n[00:18.00]Please take my hand"
            ),
            LRCLIBTrackRecord(
                id: 2, // duplicate id should be deduplicated
                trackName: "New Romantics",
                artistName: "Taylor Swift",
                albumName: "1989 (Deluxe)",
                duration: 230,
                instrumental: false,
                plainLyrics: nil,
                syncedLyrics: "[00:12.34]Duplicate"
            ),
            LRCLIBTrackRecord(
                id: 3,
                trackName: "New Romantics",
                artistName: "Taylor Swift",
                albumName: "1989",
                duration: 230,
                instrumental: false,
                plainLyrics: "Unsynced only line",
                syncedLyrics: nil
            ),
        ]

        let ranked = LRCLIBLyricsProvider.rankCandidates(
            from: records,
            title: "New Romantics",
            artist: "Taylor Swift",
            duration: 230
        )

        XCTAssertEqual(ranked.count, 3)
        XCTAssertEqual(ranked.first?.id, "lrclib-2")
        XCTAssertEqual(ranked.first?.previewLines, ["The best people in life are free", "Please take my hand"])
        XCTAssertEqual(ranked.last?.id, "lrclib-3")
        XCTAssertFalse(ranked.last?.isSynced ?? true)
    }

    @MainActor
    func testHomeDiscoveryEngineHeavyRotationAndRediscoverTiers() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let daysAgo: (Double) -> Date = { now.addingTimeInterval(-$0 * 86_400) }

        let history = [
            ListeningHistoryItem(id: "s1", title: "Current", artist: "A", album: "Alb", duration: 200, artworkIdentifier: nil, lastPlayedAt: daysAgo(0), playCount: 50),
            ListeningHistoryItem(id: "s2", title: "Old Fav 1", artist: "A", album: "Alb", duration: 200, artworkIdentifier: nil, lastPlayedAt: daysAgo(45), playCount: 12),
            ListeningHistoryItem(id: "s3", title: "Old Fav 2", artist: "B", album: "Alb", duration: 200, artworkIdentifier: nil, lastPlayedAt: daysAgo(35), playCount: 6),
            ListeningHistoryItem(id: "s4", title: "Old Fav 3", artist: "C", album: "Alb", duration: 200, artworkIdentifier: nil, lastPlayedAt: daysAgo(60), playCount: 4),
            ListeningHistoryItem(id: "s5", title: "Recent", artist: "D", album: "Alb", duration: 200, artworkIdentifier: nil, lastPlayedAt: daysAgo(2), playCount: 15),
        ]

        let heavy = HomeDiscoveryEngine.heavyRotationItems(from: history, excluding: "s1", limit: 3)
        XCTAssertEqual(heavy.map(\.id), ["s5", "s2", "s3"])

        let rediscover30 = HomeDiscoveryEngine.rediscoverTracks(
            history: history,
            favorites: [],
            excluding: "s1",
            now: now,
            limit: 4
        )
        XCTAssertEqual(rediscover30.kind, .rediscover30Days)
        XCTAssertEqual(rediscover30.items.map(\.id), ["s2", "s3", "s4"])

        // When fewer than 3 tracks are 30+ days old, fall back cleanly to 7-day tier
        let shortHistory = [
            ListeningHistoryItem(id: "s6", title: "Week Old", artist: "A", album: "Alb", duration: 200, artworkIdentifier: nil, lastPlayedAt: daysAgo(10), playCount: 3),
        ]
        let rediscover7 = HomeDiscoveryEngine.rediscoverTracks(
            history: shortHistory,
            favorites: [],
            now: now,
            limit: 4
        )
        XCTAssertEqual(rediscover7.kind, .rediscover7Days)
        XCTAssertEqual(rediscover7.items.map(\.id), ["s6"])
    }

    @MainActor
    func testCellularStreamingPolicyAndURLRewriting() {
        let suiteName = "NaviLyrics.V04Settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        // Defaults: Wi-Fi & 5G lossless, pause FLAC prefetch on cellular, scrobble ON
        XCTAssertEqual(settings.cellularStreamingQuality, .originalLossless)
        XCTAssertTrue(settings.pauseFLACPrefetchOnCellular)
        XCTAssertTrue(settings.scrobbleEnabled)
        XCTAssertTrue(settings.shouldPrefetchLosslessFLAC(isCellular: false))
        XCTAssertFalse(settings.shouldPrefetchLosslessFLAC(isCellular: true))

        settings.cellularStreamingQuality = .aac320
        let params = settings.streamingParameters(isCellular: true)
        XCTAssertEqual(params.format, "aac")
        XCTAssertEqual(params.maxBitRate, 320)

        let rawURL = URL(string: "http://100.64.0.10:4533/rest/stream.view?u=demo-user&id=42&format=raw")!
        let transcoded = SubsonicClient.applyStreamingQuality(to: rawURL, format: "aac", maxBitRate: 320)
        let items = URLComponents(url: transcoded, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first(where: { $0.name == "format" })?.value, "aac")
        XCTAssertEqual(items.first(where: { $0.name == "maxBitRate" })?.value, "320")
    }

    @MainActor
    func testSleepTimerCountdownAndEndOfCurrentTrack() {
        let timer = SleepTimerController()
        var expiredCount = 0
        timer.onTimerExpired = { expiredCount += 1 }

        let start = Date(timeIntervalSince1970: 1_700_000_000)
        timer.start(preset: .minutes15, now: start)
        XCTAssertTrue(timer.isActive)
        XCTAssertFalse(timer.evaluate(at: start.addingTimeInterval(600)))
        XCTAssertEqual(expiredCount, 0)
        XCTAssertTrue(timer.evaluate(at: start.addingTimeInterval(901)))
        XCTAssertEqual(expiredCount, 1)
        XCTAssertFalse(timer.isActive)

        timer.start(preset: .endOfCurrentTrack)
        XCTAssertTrue(timer.isEndOfCurrentTrack)
        XCTAssertTrue(timer.consumeEndOfTrackStopIfNeeded())
        XCTAssertFalse(timer.isActive)
        XCTAssertFalse(timer.consumeEndOfTrackStopIfNeeded())
    }

    @MainActor
    func testScrobbleSyncStoreQueuesOfflineAndFlushesOnRecovery() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NaviLyrics-Scrobble-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ScrobbleSyncStore(rootDirectory: dir)
        let account = "account-v1:test-scrobble"
        store.activate(accountKey: account)

        let now = Date(timeIntervalSince1970: 1_750_000_000)
        // 1. Offline failure queues entry
        await store.submitPlay(songID: "track-9", playedAt: now, accountKey: account, enabled: true) { _, _, _ in
            throw URLError(.notConnectedToInternet)
        }
        XCTAssertEqual(store.pendingCount, 1)

        // 2. Duplicate within 15s is deduplicated
        await store.submitPlay(songID: "track-9", playedAt: now.addingTimeInterval(5), accountKey: account, enabled: true) { _, _, _ in
            throw URLError(.notConnectedToInternet)
        }
        XCTAssertEqual(store.pendingCount, 1)

        // 3. Flush succeeds after recovery and drains persistent queue
        var sentIDs: [String] = []
        await store.flushPending(accountKey: account, enabled: true) { songID, _, submission in
            XCTAssertTrue(submission)
            await MainActor.run { sentIDs.append(songID) }
        }
        XCTAssertEqual(sentIDs, ["track-9"])
        XCTAssertEqual(store.pendingCount, 0)
    }

    func testArtistSectionIndexGroupsChinesePinyinAndEnglishCleanly() {
        let artists = [
            SubsonicArtist(id: "1", name: "陶喆", albumCount: 5),
            SubsonicArtist(id: "2", name: "Taylor Swift", albumCount: 8),
            SubsonicArtist(id: "3", name: "周杰伦", albumCount: 12),
            SubsonicArtist(id: "4", name: "1975", albumCount: 3),
            SubsonicArtist(id: "5", name: "陈奕迅", albumCount: 9),
        ]

        let sections = ArtistSectionIndex.group(artists)
        XCTAssertEqual(sections.map(\.letter), ["C", "T", "Z", "#"])
        XCTAssertEqual(sections.first(where: { $0.letter == "T" })?.artists.count, 2)
        XCTAssertEqual(sections.first(where: { $0.letter == "C" })?.artists.first?.name, "陈奕迅")
        XCTAssertEqual(sections.first(where: { $0.letter == "Z" })?.artists.first?.name, "周杰伦")
        XCTAssertEqual(sections.first(where: { $0.letter == "#" })?.artists.first?.name, "1975")
    }
}
