import Foundation
import XCTest
@testable import NaviLyrics

final class DataSafetyVaultTests: XCTestCase {

    // MARK: - Guardrail 1 & 2: Hard Storage Architecture Redline + Backup Policy

    @MainActor
    func testAllDurableUserStoresResideOutsideCachesAndRespectBackupPolicy() throws {
        let userOwnedStores: [(name: String, dir: URL)] = [
            ("AIMusicInsightCache", AIMusicInsightCache.shared.storageRootDirectory),
            ("AITranslationRecordStore", AITranslationRecordStore.shared.storageRootDirectory),
            ("LyricsDiskCache", LyricsDiskCache.shared.storageRootDirectory),
            ("UserLyricsOverrideStore", UserLyricsOverrideStore.shared.storageRootDirectory),
            ("AnalyticsEventStore", AnalyticsEventStore.shared.storageRootDirectory),
        ]

        let mirrorStores: [(name: String, dir: URL)] = [
            ("MuseFeatureStore", MuseFeatureStore.shared.storageRootDirectory),
            ("LibrarySongCatalogStore", LibrarySongCatalogStore().storageRootDirectory),
        ]

        for entry in userOwnedStores + mirrorStores {
            let path = entry.dir.standardizedFileURL.path
            XCTAssertFalse(
                path.contains("/Library/Caches"),
                "DATA SAFETY VIOLATION: \(entry.name) must NEVER reside under Library/Caches (\(path))"
            )
            XCTAssertTrue(
                path.contains("/Application Support/NaviLyrics"),
                "\(entry.name) must reside under Application Support/NaviLyrics (\(path))"
            )
        }

        // User-owned AI & lyrics archives MUST remain eligible for iPhone/iCloud backups
        for entry in userOwnedStores {
            let excluded = try entry.dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
            XCTAssertNotEqual(
                excluded,
                true,
                "\(entry.name) should NOT be excluded from iPhone backups"
            )
        }

        // Large NAS mirrors (Muse acoustic vectors, song catalog) should stay excluded from iCloud backups
        for entry in mirrorStores {
            let excluded = try entry.dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
            XCTAssertEqual(
                excluded,
                true,
                "\(entry.name) should be excluded from iCloud backups"
            )
        }
    }

    // MARK: - Guardrail 4: End-to-End Bidirectional Vault Sync & Wiped Device Restore

    @MainActor
    func testVaultBidirectionalSyncAndFreshWipedDeviceRestoreIsIdempotent() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("VaultE2E-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let accountKey = "account-v1|https://music.example|listener"
        let mockServer = MockVaultHTTPTransport()

        // --- Device A: Populated with AI insights, translations, lyrics, overrides, history, behavior, snoozes, sessions ---
        let suiteA = "VaultDeviceA.\(UUID().uuidString)"
        let defaultsA = try XCTUnwrap(UserDefaults(suiteName: suiteA))
        defer { defaultsA.removePersistentDomain(forName: suiteA) }

        let settingsA = AppSettings(defaults: defaultsA)
        settingsA.analyticsEndpointURL = "http://192.168.1.9:8787"
        settingsA.analyticsToken = "vault-token"
        settingsA.vaultAutoBackupEnabled = true

        let insightsA = AIMusicInsightCache(rootDirectory: tempRoot.appendingPathComponent("A/AIInsights", isDirectory: true))
        let transA = AITranslationRecordStore(rootDirectory: tempRoot.appendingPathComponent("A/AITranslations", isDirectory: true))
        let lyricsA = LyricsDiskCache(rootDirectory: tempRoot.appendingPathComponent("A/Lyrics", isDirectory: true))
        let overridesA = UserLyricsOverrideStore(rootDirectory: tempRoot.appendingPathComponent("A/UserLyrics", isDirectory: true))
        let eventsA = AnalyticsEventStore(storageDirectory: tempRoot.appendingPathComponent("A/Analytics", isDirectory: true), defaults: defaultsA)
        let historyA = ListeningHistoryStore(defaults: defaultsA)
        let behaviorA = PlaybackBehaviorStore(defaults: defaultsA)

        historyA.activate(serverURL: accountKey)
        behaviorA.activate(serverURL: accountKey)

        let target = AIMusicInsightTarget.album(id: "alb-8", title: "八度空间", artist: "周杰伦", year: 2002, trackTitles: ["半兽人"])
        let insight = AIMusicInsight(objectiveNotes: "obj", subjectiveNotes: "sub", listeningMood: "mood", tags: ["华语"], generatedAt: Date(timeIntervalSince1970: 1_765_000_000))
        insightsA.save(insight, for: target, accountKey: accountKey, model: "deepseek-chat")

        transA.recordTranslation(accountKey: accountKey, songID: "song-en", title: "Weather", artist: "Novo Amor", album: "乐趣精选", lineCount: 28, model: "deepseek-chat")
        transA.markSkipped(accountKey: accountKey, songID: "song-cn")
        lyricsA.save(
            CachedLyricsRecord(songID: "song-en", origin: .lrclib, rawLRC: "[00:01.00]And the weight\n[00:01.00]卸下重量", structuredTracks: nil, savedAt: Date(timeIntervalSince1970: 1_765_000_100)),
            accountKey: accountKey
        )
        overridesA.save(
            UserLyricsOverrideRecord(songID: "song-custom", origin: .lrclibSelected, rawLRC: "[00:02.00]Custom", structuredTracks: nil, selectedTitle: "Custom", selectedAlbum: nil, savedAt: Date(timeIntervalSince1970: 1_765_000_200)),
            accountKey: accountKey
        )

        let nowPlaying = NowPlayingSong(id: "song-1", title: "半岛铁盒", artist: "周杰伦", album: "八度空间", duration: 319, streamURL: URL(string: "navi-demo://song/1")!, artworkURL: nil)
        historyA.record(PlaybackHistoryEvent(song: nowPlaying, playedAt: Date(), kind: .qualified), for: accountKey)
        behaviorA.record(PlaybackHistoryEvent(song: nowPlaying, playedAt: Date(), kind: .completed, listenedSeconds: 315), for: accountKey)
        behaviorA.setSnoozed(true, songID: "song-snooze")
        eventsA.recordListeningSession(
            ListeningSessionRecord(
                startedAt: Date(timeIntervalSinceNow: -300),
                endedAt: Date(),
                songID: "song-1",
                title: "半岛铁盒",
                artist: "周杰伦",
                album: "八度空间",
                durationSeconds: 319,
                playedSeconds: 315,
                sourceContext: .album,
                wasSkipped: false,
                wasCompleted: true,
                networkType: "wifi",
                crossfadeUsed: false
            )
        )

        let vaultA = PersonalDataVaultStore(
            transport: mockServer,
            defaults: defaultsA,
            insightCache: insightsA,
            translationStore: transA,
            lyricsCache: lyricsA,
            userOverrideStore: overridesA,
            eventStore: eventsA
        )

        let outcomeA = await vaultA.syncBidirectional(
            accountKey: accountKey,
            settings: settingsA,
            history: historyA,
            behavior: behaviorA,
            trigger: "test_push"
        )
        guard case let .success(pushedA, restoredA, _) = outcomeA else {
            return XCTFail("Device A sync should succeed, got \(outcomeA)")
        }
        XCTAssertTrue(pushedA)
        XCTAssertEqual(restoredA, 0)
        XCTAssertEqual(mockServer.lastAuthHeader, "Bearer vault-token")

        // --- Device B: Completely wiped fresh reinstall ---
        let suiteB = "VaultDeviceB.\(UUID().uuidString)"
        let defaultsB = try XCTUnwrap(UserDefaults(suiteName: suiteB))
        defer { defaultsB.removePersistentDomain(forName: suiteB) }

        let settingsB = AppSettings(defaults: defaultsB)
        settingsB.analyticsEndpointURL = "http://192.168.1.9:8787"
        settingsB.analyticsToken = "vault-token"

        let insightsB = AIMusicInsightCache(rootDirectory: tempRoot.appendingPathComponent("B/AIInsights", isDirectory: true))
        let transB = AITranslationRecordStore(rootDirectory: tempRoot.appendingPathComponent("B/AITranslations", isDirectory: true))
        let lyricsB = LyricsDiskCache(rootDirectory: tempRoot.appendingPathComponent("B/Lyrics", isDirectory: true))
        let overridesB = UserLyricsOverrideStore(rootDirectory: tempRoot.appendingPathComponent("B/UserLyrics", isDirectory: true))
        let eventsB = AnalyticsEventStore(storageDirectory: tempRoot.appendingPathComponent("B/Analytics", isDirectory: true), defaults: defaultsB)
        let historyB = ListeningHistoryStore(defaults: defaultsB)
        let behaviorB = PlaybackBehaviorStore(defaults: defaultsB)

        historyB.activate(serverURL: accountKey)
        behaviorB.activate(serverURL: accountKey)

        let vaultB = PersonalDataVaultStore(
            transport: mockServer,
            defaults: defaultsB,
            insightCache: insightsB,
            translationStore: transB,
            lyricsCache: lyricsB,
            userOverrideStore: overridesB,
            eventStore: eventsB
        )

        // Syncing from an empty wiped Device B must NOT wipe server, and must restore everything locally!
        let outcomeB = await vaultB.syncBidirectional(
            accountKey: accountKey,
            settings: settingsB,
            history: historyB,
            behavior: behaviorB,
            trigger: "test_wiped_reinstall"
        )
        guard case let .success(pushedB, restoredB, _) = outcomeB else {
            return XCTFail("Device B sync should succeed, got \(outcomeB)")
        }
        XCTAssertFalse(pushedB)
        XCTAssertGreaterThanOrEqual(restoredB, 7)

        XCTAssertEqual(insightsB.cachedCount(accountKey: accountKey), 1)
        XCTAssertEqual(insightsB.load(accountKey: accountKey, targetKey: target.cacheKey)?.subjectiveNotes, "sub")
        XCTAssertEqual(transB.translatedCount(accountKey: accountKey), 1)
        XCTAssertEqual(transB.skippedCount(accountKey: accountKey), 1)
        XCTAssertEqual(lyricsB.load(accountKey: accountKey, songID: "song-en")?.rawLRC.contains("卸下重量"), true)
        XCTAssertEqual(overridesB.overrideCount(accountKey: accountKey), 1)
        XCTAssertEqual(historyB.items.count, 1)
        XCTAssertEqual(historyB.items.first?.playCount, 1)
        XCTAssertEqual(behaviorB.items.first?.completionCount, 1)
        XCTAssertTrue(behaviorB.mutedIDs().contains("song-snooze"))
        XCTAssertEqual(eventsB.archivedListeningSessions.count, 1)

        // Re-restoring the exact same vault must be 100% idempotent (playCount stays 1, never doubles!)
        let secondRestore = await vaultB.restoreFromNAS(
            accountKey: accountKey,
            settings: settingsB,
            history: historyB,
            behavior: behaviorB
        )
        guard case let .success(_, restoredAgain, _) = secondRestore else {
            return XCTFail("Second restore should succeed")
        }
        XCTAssertEqual(restoredAgain, 0)
        XCTAssertEqual(historyB.items.first?.playCount, 1)
        XCTAssertEqual(behaviorB.items.first?.completionCount, 1)
    }

    @MainActor
    func testVaultAutoBackupDefaultsFalseForOpenSourceSafetyAndPersists() throws {
        let suite = "VaultSettings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        XCTAssertFalse(settings.vaultAutoBackupEnabled)
        settings.vaultAutoBackupEnabled = true

        let reloaded = AppSettings(defaults: defaults)
        XCTAssertTrue(reloaded.vaultAutoBackupEnabled)
    }
}

private final class MockVaultHTTPTransport: AnalyticsHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var storedVault: PersonalVaultPayload?
    var lastAuthHeader: String?

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let path = url.path

        return lock.withLock {
            lastAuthHeader = request.value(forHTTPHeaderField: "Authorization")

            if path == "/api/v1/vault/sync" {
                let body = request.httpBody ?? Data()
                let decoder = PersonalDataVaultStore.makeDecoder()
                struct Envelope: Decodable {
                    let accountHash: String
                    let vault: PersonalVaultPayload
                }
                let env = try! decoder.decode(Envelope.self, from: body)

                let serverChanged: Bool
                let clientNeedsPull: Bool
                if let existing = storedVault {
                    let incomingEmpty = env.vault.aiInsights.isEmpty && env.vault.userLyricsOverrides.isEmpty && env.vault.listeningSessions.isEmpty
                    if incomingEmpty {
                        serverChanged = false
                        clientNeedsPull = true
                    } else {
                        storedVault = env.vault
                        serverChanged = true
                        clientNeedsPull = false
                    }
                    _ = existing
                } else {
                    storedVault = env.vault
                    serverChanged = true
                    clientNeedsPull = false
                }

                let current = storedVault!
                let counts = PersonalVaultCounts(
                    aiInsights: current.aiInsights.count,
                    aiTranslations: current.aiTranslations.records.count,
                    skippedLyrics: current.aiTranslations.skippedSongIDs.count,
                    translatedLyrics: current.translatedLyrics.count,
                    userLyricsOverrides: current.userLyricsOverrides.count,
                    listeningHistory: current.listeningHistory.count,
                    playbackBehavior: current.playbackBehavior.count,
                    snoozedTracks: current.snoozedTracks.count,
                    listeningSessions: current.listeningSessions.count
                )
                let manifest = PersonalVaultManifest(
                    status: "ok",
                    accountHash: env.accountHash,
                    schemaVersion: 1,
                    updatedAt: "2026-12-15T06:00:00Z",
                    sizeBytes: body.count,
                    compressedBytes: body.count / 3,
                    sha256: "abc123",
                    snapshotCount: 1,
                    lastDeviceModel: "iPhone",
                    lastAppVersion: "0.8.1",
                    counts: counts
                )
                struct Resp: Encodable {
                    let status: String
                    let serverChanged: Bool
                    let clientNeedsPull: Bool
                    let manifest: PersonalVaultManifest
                }
                let out = try! PersonalDataVaultStore.makeEncoder().encode(
                    Resp(status: "ok", serverChanged: serverChanged, clientNeedsPull: clientNeedsPull, manifest: manifest)
                )
                return (out, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }

            if path == "/api/v1/vault/download" {
                guard let current = storedVault else {
                    return (Data("{\"status\":\"empty\"}".utf8), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
                }
                let out = try! PersonalDataVaultStore.makeEncoder().encode(current)
                return (out, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }

            if path == "/api/v1/vault/manifest" {
                guard let current = storedVault else {
                    return (Data("{\"status\":\"empty\",\"accountHash\":\"abc\"}".utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                let counts = PersonalVaultCounts(
                    aiInsights: current.aiInsights.count,
                    aiTranslations: current.aiTranslations.records.count,
                    skippedLyrics: current.aiTranslations.skippedSongIDs.count,
                    translatedLyrics: current.translatedLyrics.count,
                    userLyricsOverrides: current.userLyricsOverrides.count,
                    listeningHistory: current.listeningHistory.count,
                    playbackBehavior: current.playbackBehavior.count,
                    snoozedTracks: current.snoozedTracks.count,
                    listeningSessions: current.listeningSessions.count
                )
                let manifest = PersonalVaultManifest(
                    status: "ok",
                    accountHash: current.accountHash,
                    schemaVersion: 1,
                    updatedAt: "2026-12-15T06:00:00Z",
                    sizeBytes: 2048,
                    compressedBytes: 512,
                    sha256: "abc123",
                    snapshotCount: 1,
                    lastDeviceModel: "iPhone",
                    lastAppVersion: "0.8.1",
                    counts: counts
                )
                let out = try! PersonalDataVaultStore.makeEncoder().encode(manifest)
                return (out, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }

            return (Data(), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        }
    }
}
