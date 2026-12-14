import Foundation
import XCTest
@testable import NaviLyrics

@MainActor
final class PersonalCenterAndAIBatchTests: XCTestCase {
    private final class MemoryCredentialStore: PasswordCredentialStore {
        private var stored: String?
        func load() -> String? { stored }
        func save(_ password: String) -> Bool { stored = password; return true }
        func delete() { stored = nil }
    }

    private nonisolated final class RecordingAIMusicService: AIMusicService, @unchecked Sendable {
        private let lock = NSLock()
        var recordedCalls: [String] = []
        var failWithError: Error?

        func testConnection(configuration: AIConfiguration) async throws {}

        func translateLyrics(
            song: NowPlayingSong,
            lines: [LyricLine],
            configuration: AIConfiguration
        ) async throws -> [Int: String] {
            if let failWithError { throw failWithError }
            lock.withLock { recordedCalls.append("lyrics:\(song.id)") }
            var result: [Int: String] = [:]
            for idx in lines.indices {
                result[idx] = "译文第\(idx + 1)行"
            }
            return result
        }

        func generateInsight(
            for target: AIMusicInsightTarget,
            configuration: AIConfiguration
        ) async throws -> AIMusicInsight {
            if let failWithError { throw failWithError }
            lock.withLock { recordedCalls.append(target.cacheKey) }
            return AIMusicInsight(
                objectiveNotes: "客观说明：\(target.displayTitle)",
                subjectiveNotes: "主观赏析：\(target.displayTitle)",
                listeningMood: "夜晚微风",
                tags: ["精选", target.kind.title],
                generatedAt: Date(timeIntervalSince1970: 1_797_200_000)
            )
        }
    }

    // MARK: - 1. AppSettings 1A Defaults & Player Preferences

    func testAppSettingsDefaultsFollow1AAndPersistPersonalCenterPreferences() throws {
        let suite = "PersonalCenterSettings.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(
            defaults: defaults,
            credentialStore: MemoryCredentialStore(),
            aiKeyStore: MemoryCredentialStore()
        )
        // 1A defaults: all 4 auto-AI switches ON
        XCTAssertTrue(settings.aiAutoTranslateLyrics)
        XCTAssertTrue(settings.aiAutoSongInsight)
        XCTAssertTrue(settings.aiAutoAlbumInsight)
        XCTAssertTrue(settings.aiAutoArtistInsight)
        XCTAssertEqual(settings.playerDefaultView, .rememberLast)
        XCTAssertTrue(settings.coverVinylSpinEnabled)

        settings.aiAutoAlbumInsight = false
        settings.aiAutoArtistInsight = false
        settings.playerDefaultView = .coverFocus
        settings.playerLastUsedCoverFocus = true
        settings.coverVinylSpinEnabled = false

        let reloaded = AppSettings(
            defaults: defaults,
            credentialStore: MemoryCredentialStore(),
            aiKeyStore: MemoryCredentialStore()
        )
        XCTAssertTrue(reloaded.aiAutoTranslateLyrics)
        XCTAssertTrue(reloaded.aiAutoSongInsight)
        XCTAssertFalse(reloaded.aiAutoAlbumInsight)
        XCTAssertFalse(reloaded.aiAutoArtistInsight)
        XCTAssertEqual(reloaded.playerDefaultView, .coverFocus)
        XCTAssertTrue(reloaded.playerLastUsedCoverFocus)
        XCTAssertFalse(reloaded.coverVinylSpinEnabled)

        reloaded.resetAIPreferences()
        XCTAssertTrue(reloaded.aiAutoAlbumInsight)
        XCTAssertTrue(reloaded.aiAutoArtistInsight)
    }

    // MARK: - 2. AIMusicInsightCache Metadata Index & Legacy Compatibility

    func testAIMusicInsightCacheMaintainsIndexExcludesIndexFromCountAndFiltersByKind() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AIMusicInsightCacheTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cache = AIMusicInsightCache(rootDirectory: tempDir)
        let account = "acc-1"
        let insight = AIMusicInsight(
            objectiveNotes: "obj",
            subjectiveNotes: "sub",
            listeningMood: "calm",
            tags: ["R&B"],
            generatedAt: Date(timeIntervalSince1970: 1_797_200_000)
        )

        let artistTarget = AIMusicInsightTarget.artist(
            id: "ar1", name: "周杰伦", albumCount: 10, songCount: 100, albumSummaries: ["范特西"]
        )
        let albumTarget = AIMusicInsightTarget.album(
            id: "al1", title: "范特西", artist: "周杰伦", year: 2001, trackTitles: ["爱在西元前"]
        )
        let songTarget = AIMusicInsightTarget.song(
            id: "s1", title: "爱在西元前", artist: "周杰伦", album: "范特西", lyricsExcerpt: nil
        )

        cache.save(insight, for: artistTarget, accountKey: account, model: "deepseek-flash")
        cache.save(insight, for: albumTarget, accountKey: account, model: "deepseek-flash")
        cache.save(insight, for: songTarget, accountKey: account, model: "deepseek-flash")

        // cachedCount must exclude index.json
        XCTAssertEqual(cache.cachedCount(accountKey: account), 3)
        let counts = cache.countsByKind(accountKey: account)
        XCTAssertEqual(counts[.artist], 1)
        XCTAssertEqual(counts[.album], 1)
        XCTAssertEqual(counts[.song], 1)
        XCTAssertEqual(cache.records(accountKey: account, kind: .album).first?.title, "范特西")

        cache.removeAll(accountKey: account, kind: .album)
        XCTAssertEqual(cache.cachedCount(accountKey: account), 2)
        XCTAssertFalse(cache.hasCached(accountKey: account, targetKey: "album-al1"))

        cache.remove(accountKey: account, targetKey: "song-s1")
        XCTAssertEqual(cache.cachedCount(accountKey: account), 1)
    }

    // MARK: - 3. AITranslationRecordStore

    func testAITranslationRecordStoreTracksTranslationsAndSkips() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AITranslationRecordTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = AITranslationRecordStore(rootDirectory: tempDir)
        let acc = "acc-trans"
        store.recordTranslation(
            accountKey: acc,
            songID: "en1",
            title: "Afterglow",
            artist: "Taylor Swift",
            album: "Lover",
            lineCount: 24,
            model: "deepseek-flash"
        )
        store.markSkipped(accountKey: acc, songID: "zh1")

        XCTAssertTrue(store.isTranslated(accountKey: acc, songID: "en1"))
        XCTAssertTrue(store.isSkipped(accountKey: acc, songID: "zh1"))
        XCTAssertEqual(store.translatedCount(accountKey: acc), 1)
        XCTAssertEqual(store.skippedCount(accountKey: acc), 1)

        store.removeRecord(accountKey: acc, songID: "en1")
        XCTAssertFalse(store.isTranslated(accountKey: acc, songID: "en1"))
        store.clearSkipped(accountKey: acc)
        XCTAssertEqual(store.skippedCount(accountKey: acc), 0)
    }

    // MARK: - 4. Four-Layer One-Click Batch Enrichment Engine

    func testBatchCoordinatorRunsInFourLayerOrderPrioritizesFavoritesSkipsChineseAndResumesCleanly() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AIBatchEngineTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let insightCache = AIMusicInsightCache(rootDirectory: root.appendingPathComponent("insights"))
        let translationStore = AITranslationRecordStore(rootDirectory: root.appendingPathComponent("translations"))
        let lyricsCache = LyricsDiskCache(rootDirectory: root.appendingPathComponent("lyrics"))
        let overrideStore = UserLyricsOverrideStore(rootDirectory: root.appendingPathComponent("overrides"))
        let mockService = RecordingAIMusicService()

        let coordinator = AIBatchEnrichmentCoordinator(
            aiService: mockService,
            insightCache: insightCache,
            translationStore: translationStore,
            lyricsDiskCache: lyricsCache,
            userOverrideStore: overrideStore,
            interItemDelay: .zero
        )

        let artist = SubsonicArtist(id: "ar1", name: "Taylor Swift", albumCount: 1)
        let album = SubsonicAlbum(id: "al1", title: "Lover", artist: "Taylor Swift", coverArt: nil, year: 2019)
        let songNormal = makeSong(id: "s-normal", title: "Quiet Song", artist: "Other", album: "Other")
        let songFav = makeSong(id: "s-fav", title: "Afterglow", artist: "Taylor Swift", album: "Lover")
        let songChinese = makeSong(id: "s-zh", title: "安静", artist: "周杰伦", album: "范特西")

        let historyItem = ListeningHistoryItem(
            id: songChinese.id,
            title: songChinese.title,
            artist: songChinese.artist,
            album: songChinese.album,
            duration: 210,
            artworkIdentifier: nil,
            lastPlayedAt: Date(),
            playCount: 8
        )
        let prioritized = AIBatchEnrichmentCoordinator.prioritizeSongs(
            songs: [songNormal, songChinese, songFav],
            favorites: [songFav],
            history: [historyItem]
        )
        XCTAssertEqual(prioritized.map(\.id), ["s-fav", "s-zh", "s-normal"])

        let dataset = AIBatchDataset(
            accountKey: "batch-acc",
            legacyAccountKey: nil,
            artists: [(artist, [album], 1)],
            albums: [(album, ["Afterglow"])],
            songs: prioritized,
            lyricsLoader: { song in
                if song.id == "s-fav" {
                    let lines = [
                        LyricLine(id: "0", time: 1, text: "I blew things out of proportion now you're blue"),
                        LyricLine(id: "1", time: 5, text: "Put you in jail for something you didn't do"),
                    ]
                    return AIBatchLyricsPayload(
                        lines: lines,
                        origin: .navidrome,
                        rawLRC: "[00:01.00]I blew things out of proportion",
                        structuredTracks: nil,
                        isUserOverride: false
                    )
                }
                if song.id == "s-zh" {
                    let lines = [
                        LyricLine(id: "0", time: 1, text: "只剩下钢琴陪我谈了一天"),
                        LyricLine(id: "1", time: 5, text: "睡着的大提琴安静的旧旧的"),
                    ]
                    return AIBatchLyricsPayload(
                        lines: lines,
                        origin: .navidrome,
                        rawLRC: "[00:01.00]只剩下钢琴陪我谈了一天",
                        structuredTracks: nil,
                        isUserOverride: false
                    )
                }
                return nil
            }
        )

        let config = AIConfiguration(baseURL: "https://api.deepseek.com", model: "deepseek-flash", apiKey: "sk-test")
        await coordinator.run(dataset: dataset, configuration: config)

        XCTAssertEqual(coordinator.state, .completed)
        // Exact order: Artist -> Album -> Songs (Fav -> Most Played -> Normal) -> Foreign Lyrics ONLY (Chinese skipped!)
        XCTAssertEqual(
            mockService.recordedCalls,
            ["artist-ar1", "album-al1", "song-s-fav", "song-s-zh", "song-s-normal", "lyrics:s-fav"]
        )
        XCTAssertEqual(coordinator.generatedCount, 6)
        XCTAssertEqual(coordinator.skippedCount, 2) // s-zh Chinese skipped + s-normal no lyrics skipped
        XCTAssertTrue(translationStore.isTranslated(accountKey: "batch-acc", songID: "s-fav"))
        XCTAssertTrue(translationStore.isSkipped(accountKey: "batch-acc", songID: "s-zh"))
        XCTAssertNotNil(lyricsCache.load(accountKey: "batch-acc", songID: "s-fav"))

        // Re-running must make 0 calls for already-cached artists/albums/songs/lyrics
        mockService.recordedCalls.removeAll()
        await coordinator.run(dataset: dataset, layers: [.artists, .albums, .songs], configuration: config)
        XCTAssertTrue(mockService.recordedCalls.isEmpty)
        XCTAssertEqual(coordinator.state, .completed)
    }

    func testBatchCoordinatorStopsImmediatelyOnHTTP402InsufficientBalance() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AIBatchFatalTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let mockService = RecordingAIMusicService()
        mockService.failWithError = AIServiceError.serverError(statusCode: 402, message: "Insufficient Balance")

        let coordinator = AIBatchEnrichmentCoordinator(
            aiService: mockService,
            insightCache: AIMusicInsightCache(rootDirectory: root.appendingPathComponent("insights")),
            translationStore: AITranslationRecordStore(rootDirectory: root.appendingPathComponent("translations")),
            lyricsDiskCache: LyricsDiskCache(rootDirectory: root.appendingPathComponent("lyrics")),
            userOverrideStore: UserLyricsOverrideStore(rootDirectory: root.appendingPathComponent("overrides")),
            interItemDelay: .zero
        )

        let artists = [
            SubsonicArtist(id: "a1", name: "Artist 1", albumCount: 1),
            SubsonicArtist(id: "a2", name: "Artist 2", albumCount: 1),
        ]
        let dataset = AIBatchDataset(
            accountKey: "fatal-acc",
            legacyAccountKey: nil,
            artists: artists.map { ($0, [], 1) },
            albums: [],
            songs: [],
            lyricsLoader: { _ in nil }
        )

        let config = AIConfiguration(baseURL: "https://api.deepseek.com", model: "deepseek-flash", apiKey: "sk-test")
        await coordinator.run(dataset: dataset, layers: [.artists], configuration: config)

        if case let .stoppedWithError(message) = coordinator.state {
            XCTAssertTrue(message.contains("402"))
        } else {
            XCTFail("Expected fatal stop on HTTP 402, got \(coordinator.state)")
        }
        XCTAssertEqual(coordinator.generatedCount, 0)
    }

    // MARK: - 5. 30-Day Snooze Management & FLAC Cache Stats

    func testSnoozedEntriesExposeRemainingDaysAndRestoreCleanly() throws {
        let suite = "SnoozeManagement.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PlaybackBehaviorStore(defaults: defaults)
        store.activate(serverURL: "https://music.example")
        let now = Date(timeIntervalSince1970: 1_797_200_000)
        store.setSnoozed(true, songID: "s1", now: now)
        store.setSnoozed(true, songID: "s2", now: now)

        let entries = store.activeSnoozedEntries(at: now)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.first?.remainingDays(at: now), 30)

        store.setSnoozed(false, songID: "s1", now: now)
        XCTAssertEqual(store.activeSnoozedEntries(at: now).map(\.id), ["s2"])

        store.clearAllSnoozes()
        XCTAssertTrue(store.activeSnoozedEntries(at: now).isEmpty)
    }

    func testLosslessFLACCacheCachedStatsReportsExactFilesAndBytes() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FLACCacheStats-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = LosslessFLACCache(rootDirectory: dir, maxCachedFiles: 5)
        XCTAssertEqual(cache.cachedStats().fileCount, 0)
        XCTAssertEqual(cache.cachedStats().totalBytes, 0)

        try Data(repeating: 1, count: 1024).write(to: dir.appendingPathComponent("a.m4a"))
        try Data(repeating: 2, count: 2048).write(to: dir.appendingPathComponent("b.m4a"))

        let stats = cache.cachedStats()
        XCTAssertEqual(stats.fileCount, 2)
        XCTAssertEqual(stats.totalBytes, 3072)

        cache.clearAll()
        XCTAssertEqual(cache.cachedStats().fileCount, 0)
    }

    private func makeSong(id: String, title: String, artist: String, album: String) -> SubsonicSong {
        SubsonicSong(
            id: id,
            title: title,
            artist: artist,
            album: album,
            duration: 210,
            suffix: "flac",
            bitRate: 1000,
            coverArt: nil,
            isStarred: false
        )
    }
}
