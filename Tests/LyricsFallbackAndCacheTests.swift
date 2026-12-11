import Foundation
import XCTest
@testable import NaviLyrics

final class LyricsFallbackAndCacheTests: XCTestCase {
    private nonisolated final class StubExternalProvider: ExternalLyricsProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var _requestCount = 0
        private let handler: @Sendable (NowPlayingSong) async throws -> ExternalLyricsResult?

        var requestCount: Int {
            lock.withLock { _requestCount }
        }

        init(handler: @escaping @Sendable (NowPlayingSong) async throws -> ExternalLyricsResult?) {
            self.handler = handler
        }

        func fetchLyrics(for song: NowPlayingSong) async throws -> ExternalLyricsResult? {
            lock.withLock { _requestCount += 1 }
            return try await handler(song)
        }
    }

    private nonisolated final class CountingSubsonicTransport: SubsonicTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var _lyricsRequestCount = 0
        private let handler: @Sendable (URLRequest) throws -> [String: Any]

        var lyricsRequestCount: Int {
            lock.withLock { _lyricsRequestCount }
        }

        init(handler: @escaping @Sendable (URLRequest) throws -> [String: Any]) {
            self.handler = handler
        }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            if let path = request.url?.path,
               path.contains("getLyrics") {
                lock.withLock { _lyricsRequestCount += 1 }
            }
            let payload = try handler(request)
            let data = try JSONSerialization.data(
                withJSONObject: ["subsonic-response": payload]
            )
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (data, response)
        }
    }

    private func makeTempDiskCache() -> (LyricsDiskCache, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NaviLyrics-LyricsCacheTests-\(UUID().uuidString)", isDirectory: true)
        return (LyricsDiskCache(rootDirectory: dir), dir)
    }

    @MainActor
    private func makeClient(_ transport: any SubsonicTransport) -> SubsonicClient {
        SubsonicClient(
            baseURL: URL(string: "https://music.example.com")!,
            username: "listener",
            password: "secret",
            transport: transport
        )
    }

    private func makeSong(id: String = "song-1") -> NowPlayingSong {
        NowPlayingSong(
            id: id,
            title: "City Lights",
            artist: "Midnight Band",
            album: "Night Drive",
            duration: 210,
            streamURL: URL(string: "https://music.example.com/stream/\(id)")!,
            artworkURL: nil
        )
    }

    @MainActor
    func testNavidromeLyricsArePreferredOverExternalAndWrittenBackToDiskCache() async throws {
        NaviLyricsStore.clearSharedCache()
        defer { NaviLyricsStore.clearSharedCache() }

        let (diskCache, tempDir) = makeTempDiskCache()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let transport = CountingSubsonicTransport { request in
            if request.url!.path.contains("getLyricsBySongId") {
                return [
                    "status": "ok",
                    "lyricsList": [
                        "structuredLyrics": [[
                            "kind": "main",
                            "synced": true,
                            "line": [
                                ["start": 1000, "value": "Server line one"],
                                ["start": 6000, "value": "Server line two"],
                            ],
                        ]],
                    ],
                ]
            }
            return ["status": "ok"]
        }
        let external = StubExternalProvider { _ in
            ExternalLyricsResult(
                rawLRC: "[00:01.00]External line",
                isSynced: true,
                origin: .lrclib
            )
        }
        let client = makeClient(transport)
        let song = makeSong(id: "nav-priority")

        let firstStore = NaviLyricsStore(
            client: client,
            allowsExternalFallback: true,
            externalProvider: external,
            diskCache: diskCache
        )
        await firstStore.load(for: song)

        XCTAssertEqual(firstStore.lyrics.map(\.text), ["Server line one", "Server line two"])
        XCTAssertEqual(firstStore.lyricsOrigin, .navidrome)
        XCTAssertFalse(firstStore.loadedFromLocalCache)
        XCTAssertEqual(external.requestCount, 0)
        XCTAssertEqual(diskCache.cachedCount(accountKey: NaviLyricsStore.accountCacheKey(for: client)), 1)

        // Simulate app restart (clear memory cache, new client/store) -> should hit local disk cache first!
        NaviLyricsStore.clearSharedCache()
        let secondClient = makeClient(transport)
        let secondStore = NaviLyricsStore(
            client: secondClient,
            allowsExternalFallback: true,
            externalProvider: external,
            diskCache: diskCache
        )
        let requestsBeforeReload = transport.lyricsRequestCount
        await secondStore.load(for: song)

        XCTAssertEqual(secondStore.lyrics.map(\.text), ["Server line one", "Server line two"])
        XCTAssertEqual(secondStore.lyricsOrigin, .navidrome)
        XCTAssertTrue(secondStore.loadedFromLocalCache)
        XCTAssertEqual(transport.lyricsRequestCount, requestsBeforeReload)
        XCTAssertEqual(external.requestCount, 0)
    }

    @MainActor
    func testLRCLIBFallbackTriggersWhenNavidromeHasNoLyricsAndPersistsLocally() async throws {
        NaviLyricsStore.clearSharedCache()
        defer { NaviLyricsStore.clearSharedCache() }

        let (diskCache, tempDir) = makeTempDiskCache()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let transport = CountingSubsonicTransport { _ in
            ["status": "ok"]
        }
        let external = StubExternalProvider { _ in
            ExternalLyricsResult(
                rawLRC: "[00:05.00]City lights are fading out\n[00:05.00]城市的灯光渐渐暗去\n[00:10.00]Hold my hand before dawn\n[00:10.00]黎明前请握紧我的手",
                isSynced: true,
                origin: .lrclib
            )
        }
        let client = makeClient(transport)
        let song = makeSong(id: "lrclib-song")

        let firstStore = NaviLyricsStore(
            client: client,
            allowsExternalFallback: true,
            externalProvider: external,
            diskCache: diskCache
        )
        await firstStore.load(for: song)

        XCTAssertEqual(firstStore.lyrics.count, 2)
        XCTAssertEqual(firstStore.lyrics[0].text, "City lights are fading out")
        XCTAssertEqual(firstStore.lyrics[0].translation, "城市的灯光渐渐暗去")
        XCTAssertEqual(firstStore.lyricsOrigin, .lrclib)
        XCTAssertFalse(firstStore.loadedFromLocalCache)
        XCTAssertNotNil(firstStore.exportableLRC)
        XCTAssertEqual(external.requestCount, 1)

        // Next session hits local disk cache directly without calling Navidrome or LRCLIB again.
        NaviLyricsStore.clearSharedCache()
        let secondClient = makeClient(transport)
        let secondStore = NaviLyricsStore(
            client: secondClient,
            allowsExternalFallback: true,
            externalProvider: external,
            diskCache: diskCache
        )
        let navRequestsBefore = transport.lyricsRequestCount
        await secondStore.load(for: song)

        XCTAssertEqual(secondStore.lyrics.count, 2)
        XCTAssertEqual(secondStore.lyricsOrigin, .lrclib)
        XCTAssertTrue(secondStore.loadedFromLocalCache)
        XCTAssertEqual(transport.lyricsRequestCount, navRequestsBefore)
        XCTAssertEqual(external.requestCount, 1)

        // Force reload bypasses local cache and re-fetches.
        await secondStore.load(for: song, forceReload: true)
        XCTAssertEqual(external.requestCount, 2)
        XCTAssertFalse(secondStore.loadedFromLocalCache)
    }

    @MainActor
    func testExternalFallbackRespectsDisabledSetting() async throws {
        NaviLyricsStore.clearSharedCache()
        defer { NaviLyricsStore.clearSharedCache() }

        let (diskCache, tempDir) = makeTempDiskCache()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let transport = CountingSubsonicTransport { _ in
            ["status": "ok"]
        }
        let external = StubExternalProvider { _ in
            ExternalLyricsResult(
                rawLRC: "[00:01.00]Should not be fetched",
                isSynced: true,
                origin: .lrclib
            )
        }
        let store = NaviLyricsStore(
            client: makeClient(transport),
            allowsExternalFallback: false,
            externalProvider: external,
            diskCache: diskCache
        )
        await store.load(for: makeSong(id: "disabled-fallback"))

        XCTAssertTrue(store.lyrics.isEmpty)
        XCTAssertEqual(external.requestCount, 0)
        XCTAssertEqual(store.errorMessage, "当前歌曲暂无歌词")
    }

    @MainActor
    func testLRCLIBProviderExactAndSearchSelectionAndInstrumentalFilter() async throws {
        let song = makeSong(id: "lrclib-query")

        // 1. /api/get returns 404 -> falls back to /api/search, skips instrumental & wrong-duration remix.
        let provider = LRCLIBLyricsProvider { request in
            let url = request.url!
            if url.path == "/api/get" {
                let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (Data(), response)
            }
            let candidates: [[String: Any]] = [
                [
                    "id": 1,
                    "trackName": "City Lights",
                    "artistName": "Midnight Band",
                    "duration": 210.0,
                    "instrumental": true,
                    "syncedLyrics": "[00:01.00]Instrumental",
                ],
                [
                    "id": 2,
                    "trackName": "City Lights",
                    "artistName": "Midnight Band",
                    "duration": 360.0,
                    "instrumental": false,
                    "syncedLyrics": "[00:01.00]Wrong extended remix",
                ],
                [
                    "id": 3,
                    "trackName": "City Lights",
                    "artistName": "Midnight Band",
                    "duration": 212.0,
                    "instrumental": false,
                    "syncedLyrics": "[00:08.50]Matched exact song",
                ],
            ]
            let data = try JSONSerialization.data(withJSONObject: candidates)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (data, response)
        }

        let result = try await provider.fetchLyrics(for: song)
        XCTAssertEqual(result?.rawLRC, "[00:08.50]Matched exact song")
        XCTAssertEqual(result?.origin, .lrclib)
        XCTAssertEqual(result?.isSynced, true)
    }

    @MainActor
    func testLRCFormatterProducesValidLRCAndSafeFilename() {
        let lines = [
            LyricLine(time: 12.34, text: "Hello world", translation: "你好世界"),
            LyricLine(time: 65.05, text: "Second line"),
        ]
        let formatted = LRCFormatter.format(
            lines: lines,
            title: "City: Lights / Remix",
            artist: "Midnight Band"
        )
        XCTAssertTrue(formatted.contains("[ti:City: Lights / Remix]"))
        XCTAssertTrue(formatted.contains("[ar:Midnight Band]"))
        XCTAssertTrue(formatted.contains("[00:12.34]Hello world"))
        XCTAssertTrue(formatted.contains("[00:12.34]你好世界"))
        XCTAssertTrue(formatted.contains("[01:05.05]Second line"))

        let fileName = LRCFormatter.suggestedFileName(for: "City: Lights / Remix")
        XCTAssertEqual(fileName, "City  Lights   Remix.lrc")
        XCTAssertFalse(fileName.contains("/"))
        XCTAssertFalse(fileName.contains(":"))
    }

    @MainActor
    func testLRCLIBMatchesSimplifiedTraditionalAndNoisyMetadata() async throws {
        let song = NowPlayingSong(
            id: "cpop-1",
            title: "发如雪 (Live) - 演唱会版",
            artist: "周杰伦 / 合唱",
            album: "十一月的萧邦",
            duration: 299,
            streamURL: URL(string: "https://music.example.com/stream/cpop-1")!,
            artworkURL: nil
        )

        let provider = LRCLIBLyricsProvider { request in
            let url = request.url!
            let query = url.query ?? ""
            if url.path == "/api/get" {
                let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (Data(), response)
            }
            if query.contains("q=") {
                let candidates: [[String: Any]] = [
                    [
                        "id": 99,
                        "trackName": "髮如雪",
                        "artistName": "周杰倫",
                        "duration": 300.0,
                        "instrumental": false,
                        "syncedLyrics": "[00:15.00]狼牙月 伊人憔悴",
                    ],
                ]
                let data = try JSONSerialization.data(withJSONObject: candidates)
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (data, response)
            }
            let data = try JSONSerialization.data(withJSONObject: [] as [[String: Any]])
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (data, response)
        }

        let result = try await provider.fetchLyrics(for: song)
        XCTAssertEqual(result?.rawLRC, "[00:15.00]狼牙月 伊人憔悴")
        XCTAssertEqual(result?.origin, .lrclib)
    }

    func testLyricRendererHelpersExecuteSafelyOffMainThread() async {
        // Regression test for real-device SIGTRAP crash in LyricGlowTextRenderer on ViewGraphDisplayLink thread.
        let result = await Task.detached(priority: .userInitiated) { () -> (Double, Bool) in
            let timing = LyricTimingTextAttribute(
                startTime: 10.0,
                endTime: 12.0,
                syllableStartTime: 10.0,
                syllableEndTime: 12.0,
                characterIndex: 0,
                characterCount: 3,
                wordStartTime: 10.0,
                wordEndTime: 12.0,
                wordCharacterIndex: 0,
                wordCharacterCount: 3,
                usesWordTimingForLongTone: false,
                isWhitespace: false
            )
            let progress = LyricHighlightRevealProgress.progress(
                playbackTime: 11.0,
                timing: timing,
                detectionMode: .character,
                durationThreshold: 0.95
            )
            let emphasis = LyricLongToneEmphasis.state(
                playbackTime: 11.0,
                timing: timing,
                detectionMode: .character,
                durationThreshold: 0.95
            )
            return (progress, emphasis.isLongTone)
        }.value

        XCTAssertGreaterThan(result.0, 0)
        XCTAssertTrue(result.1)
    }

    @MainActor
    func testManualOnlineLyricsFetchOverridesExistingLocalLyricsAndWritesToDiskCache() async throws {
        NaviLyricsStore.clearSharedCache()
        defer { NaviLyricsStore.clearSharedCache() }

        let (diskCache, tempDir) = makeTempDiskCache()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let transport = CountingSubsonicTransport { request in
            if request.url!.path.contains("getLyricsBySongId") {
                return [
                    "status": "ok",
                    "lyricsList": [
                        "structuredLyrics": [[
                            "kind": "main",
                            "synced": false,
                            "line": [["value": "Unsynced server line"]],
                        ]],
                    ],
                ]
            }
            return ["status": "ok"]
        }
        let external = StubExternalProvider { _ in
            ExternalLyricsResult(
                rawLRC: "[00:05.00]Synced LRCLIB line one\n[00:10.00]Synced LRCLIB line two",
                isSynced: true,
                origin: .lrclib
            )
        }
        let client = makeClient(transport)
        let song = makeSong(id: "override-online")
        let store = NaviLyricsStore(
            client: client,
            allowsExternalFallback: true,
            externalProvider: external,
            diskCache: diskCache
        )

        await store.load(for: song)
        XCTAssertEqual(store.lyricsOrigin, .navidrome)
        XCTAssertEqual(store.lyrics.map(\.text), ["Unsynced server line"])

        await store.loadFromOnlineLyrics(for: song)
        XCTAssertEqual(store.lyricsOrigin, .lrclib)
        XCTAssertEqual(store.lyrics.map(\.text), ["Synced LRCLIB line one", "Synced LRCLIB line two"])
        XCTAssertNil(store.onlineFetchNotice)

        // Next session loads the LRCLIB override straight from local disk cache.
        NaviLyricsStore.clearSharedCache()
        let nextStore = NaviLyricsStore(
            client: makeClient(transport),
            allowsExternalFallback: true,
            externalProvider: external,
            diskCache: diskCache
        )
        await nextStore.load(for: song)
        XCTAssertEqual(nextStore.lyricsOrigin, .lrclib)
        XCTAssertTrue(nextStore.loadedFromLocalCache)
        XCTAssertEqual(nextStore.lyrics.map(\.text), ["Synced LRCLIB line one", "Synced LRCLIB line two"])
    }

    @MainActor
    func testManualOnlineLyricsFetchPreservesExistingLyricsWhenUnmatched() async throws {
        NaviLyricsStore.clearSharedCache()
        defer { NaviLyricsStore.clearSharedCache() }

        let (diskCache, tempDir) = makeTempDiskCache()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let transport = CountingSubsonicTransport { request in
            if request.url!.path.contains("getLyricsBySongId") {
                return [
                    "status": "ok",
                    "lyricsList": [
                        "structuredLyrics": [[
                            "kind": "main",
                            "synced": true,
                            "line": [["start": 1000, "value": "Existing server lyric"]],
                        ]],
                    ],
                ]
            }
            return ["status": "ok"]
        }
        let external = StubExternalProvider { _ in nil }
        let store = NaviLyricsStore(
            client: makeClient(transport),
            allowsExternalFallback: true,
            externalProvider: external,
            diskCache: diskCache
        )
        let song = makeSong(id: "preserve-on-miss")

        await store.load(for: song)
        XCTAssertEqual(store.lyrics.map(\.text), ["Existing server lyric"])

        await store.loadFromOnlineLyrics(for: song)
        XCTAssertEqual(store.lyrics.map(\.text), ["Existing server lyric"])
        XCTAssertEqual(store.lyricsOrigin, .navidrome)
        XCTAssertNotNil(store.onlineFetchNotice)
    }

    @MainActor
    func testForceReloadFailurePreservesExistingLyricsAndDiskCache() async throws {
        NaviLyricsStore.clearSharedCache()
        defer { NaviLyricsStore.clearSharedCache() }

        let (diskCache, tempDir) = makeTempDiskCache()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let lock = NSLock()
        nonisolated(unsafe) var shouldFail = false

        let transport = CountingSubsonicTransport { _ in
            let failing = lock.withLock { shouldFail }
            if failing {
                throw URLError(.notConnectedToInternet)
            }
            return ["status": "ok"]
        }
        let external = StubExternalProvider { _ in
            let failing = lock.withLock { shouldFail }
            if failing {
                throw URLError(.notConnectedToInternet)
            }
            return ExternalLyricsResult(
                rawLRC: "[00:05.00]Cached online line",
                isSynced: true,
                origin: .lrclib
            )
        }
        let client = makeClient(transport)
        let song = makeSong(id: "preserve-reload-failure")
        let store = NaviLyricsStore(
            client: client,
            allowsExternalFallback: true,
            externalProvider: external,
            diskCache: diskCache
        )

        await store.load(for: song)
        XCTAssertEqual(store.lyrics.map(\.text), ["Cached online line"])
        XCTAssertNotNil(
            diskCache.load(
                accountKey: NaviLyricsStore.accountCacheKey(for: client),
                songID: song.id
            )
        )

        // Simulate offline / server error during forceReload -> existing lyrics & disk cache stay intact!
        lock.withLock { shouldFail = true }
        await store.load(for: song, forceReload: true)
        XCTAssertEqual(store.lyrics.map(\.text), ["Cached online line"])
        XCTAssertNotNil(store.onlineFetchNotice)
        XCTAssertNotNil(
            diskCache.load(
                accountKey: NaviLyricsStore.accountCacheKey(for: client),
                songID: song.id
            )
        )
    }

    @MainActor
    func testSwitchingSongsDuringOnlineLyricsFetchResetsLoadingState() async throws {
        NaviLyricsStore.clearSharedCache()
        defer { NaviLyricsStore.clearSharedCache() }

        let (diskCache, tempDir) = makeTempDiskCache()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let transport = CountingSubsonicTransport { _ in ["status": "ok"] }
        let external = StubExternalProvider { song in
            if song.id == "song-A" {
                try? await Task.sleep(for: .milliseconds(250))
                return ExternalLyricsResult(
                    rawLRC: "[00:02.00]Late lyrics for song A",
                    isSynced: true,
                    origin: .lrclib
                )
            }
            return nil
        }
        let store = NaviLyricsStore(
            client: makeClient(transport),
            allowsExternalFallback: false,
            externalProvider: external,
            diskCache: diskCache
        )
        let songA = makeSong(id: "song-A")
        let songB = makeSong(id: "song-B")

        let fetchTask = Task {
            await store.loadFromOnlineLyrics(for: songA)
        }
        // Let song A's online fetch start.
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(store.isFetchingOnlineLyrics)

        // Switch to song B (which has no lyrics) while song A's request is still in-flight.
        await store.load(for: songB)
        XCTAssertFalse(store.isFetchingOnlineLyrics)
        XCTAssertTrue(store.lyrics.isEmpty)

        // Wait for song A's stale request to finish and verify it neither re-enables loading nor overwrites song B.
        await fetchTask.value
        XCTAssertFalse(store.isFetchingOnlineLyrics)
        XCTAssertTrue(store.lyrics.isEmpty)
    }

    @MainActor
    func testLyricsAndAIInsightCacheKeysFollowLibraryIdentityCaseSensitivityAndMigrateLegacyEntries() {
        let lyricsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NaviLyrics-IdentityLyrics-\(UUID().uuidString)", isDirectory: true)
        let aiDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NaviLyrics-IdentityAI-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: lyricsDir)
            try? FileManager.default.removeItem(at: aiDir)
        }

        let lyricsCache = LyricsDiskCache(rootDirectory: lyricsDir)
        let aiCache = AIMusicInsightCache(rootDirectory: aiDir)

        let upperClient = SubsonicClient(
            baseURL: URL(string: "https://music.example.com:443/")!,
            username: "Alice",
            password: "p1"
        )
        let lowerClient = SubsonicClient(
            baseURL: URL(string: "https://music.example.com")!,
            username: "alice",
            password: "p2"
        )

        let upperKey = NaviLyricsStore.accountCacheKey(for: upperClient)
        let lowerKey = NaviLyricsStore.accountCacheKey(for: lowerClient)
        XCTAssertEqual(
            upperKey,
            LibraryIdentity.account(serverURL: "https://music.example.com", username: "Alice")
        )
        XCTAssertNotEqual(upperKey, lowerKey)

        // New saves stay strictly isolated by case-sensitive username.
        let record = CachedLyricsRecord(
            songID: "s1",
            origin: .navidrome,
            rawLRC: "[00:01.00]Alice lyric",
            structuredTracks: nil,
            savedAt: Date()
        )
        lyricsCache.save(record, accountKey: upperKey)
        XCTAssertNotNil(lyricsCache.load(accountKey: upperKey, songID: "s1"))
        XCTAssertNil(lyricsCache.load(accountKey: lowerKey, songID: "s1"))

        // Pre-upgrade legacy cache entry migrates once to the canonical key and removes legacy file.
        let legacyKey = NaviLyricsStore.legacyAccountCacheKey(for: lowerClient)
        let legacyRecord = CachedLyricsRecord(
            songID: "legacy-song",
            origin: .lrclib,
            rawLRC: "[00:02.00]Legacy cached lyric",
            structuredTracks: nil,
            savedAt: Date()
        )
        lyricsCache.save(legacyRecord, accountKey: legacyKey)
        let migratedLyric = lyricsCache.load(
            accountKey: lowerKey,
            legacyAccountKey: legacyKey,
            songID: "legacy-song"
        )
        XCTAssertEqual(migratedLyric?.rawLRC, "[00:02.00]Legacy cached lyric")
        XCTAssertNotNil(lyricsCache.load(accountKey: lowerKey, songID: "legacy-song"))
        XCTAssertNil(lyricsCache.load(accountKey: legacyKey, songID: "legacy-song"))

        // Same one-time migration works for AIMusicInsightCache.
        let legacyInsight = AIMusicInsight(
            objectiveNotes: "旧缓存客观",
            subjectiveNotes: "旧缓存主观",
            listeningMood: "夜晚",
            tags: ["测试"],
            generatedAt: Date()
        )
        aiCache.save(legacyInsight, accountKey: legacyKey, targetKey: "album-1")
        let migratedInsight = aiCache.load(
            accountKey: lowerKey,
            legacyAccountKey: legacyKey,
            targetKey: "album-1"
        )
        XCTAssertEqual(migratedInsight?.objectiveNotes, "旧缓存客观")
        XCTAssertNotNil(aiCache.load(accountKey: lowerKey, targetKey: "album-1"))
        XCTAssertNil(aiCache.load(accountKey: legacyKey, targetKey: "album-1"))
    }
}
