import Foundation
import XCTest
@testable import NaviLyrics

final class NASRouteAndIdentityTests: XCTestCase {

    // MARK: 1. Account Identity Decoupled From Network Route URLs

    @MainActor
    func testAccountIdentityStaysInvariantAcrossLANRemoteAndDomainRouteEdits() throws {
        let suite = "NASIdentity.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        // Initial login via Tailscale IP
        settings.updateConnection(
            serverURL: "http://100.100.20.10:4533",
            username: "listener",
            password: "secret"
        )
        let originalID = settings.canonicalAccountID(
            forUsername: "listener",
            fallbackServerURL: "http://100.100.20.10:4533"
        )
        XCTAssertEqual(
            originalID,
            LibraryIdentity.account(serverURL: "http://100.100.20.10:4533", username: "listener"),
            "Existing users upgrade in-place onto their exact historical account key"
        )

        // Switching to a custom HTTPS domain + new LAN subnet must NOT split account identity
        settings.updateServerRoutes(
            primaryURL: "https://music.example.com",
            localURL: "http://192.168.50.10:4533"
        )
        let afterRouteEdit = settings.canonicalAccountID(
            forUsername: "listener",
            fallbackServerURL: "https://music.example.com"
        )
        XCTAssertEqual(afterRouteEdit, originalID)

        // Even after sign-out & re-sign-in via LAN IP for the SAME user, identity remains identical
        settings.clearConnection()
        settings.updateConnection(
            serverURL: "http://192.168.50.10:4533",
            username: "listener",
            password: "secret"
        )
        let afterLANReLogin = settings.canonicalAccountID(
            forUsername: "listener",
            fallbackServerURL: "http://192.168.50.10:4533"
        )
        XCTAssertEqual(afterLANReLogin, originalID)

        // A different username stays strictly isolated
        let bobID = settings.canonicalAccountID(
            forUsername: "bob",
            fallbackServerURL: "http://192.168.50.10:4533"
        )
        XCTAssertNotEqual(bobID, originalID)

        // User slot key is deterministic across routes and preserves username case
        let slotAlice = LibraryIdentity.userSlotKey(username: " listener ")
        let slotAlice2 = LibraryIdentity.userSlotKey(username: "listener")
        let slotBob = LibraryIdentity.userSlotKey(username: "bob")
        XCTAssertEqual(slotAlice, slotAlice2)
        XCTAssertFalse(slotAlice.isEmpty)
        XCTAssertNotEqual(slotAlice, slotBob)
        XCTAssertFalse(slotAlice.contains("listener"))
    }

    // MARK: 2. Dual-Route Companion Candidate Resolution

    @MainActor
    func testCompanionCandidatesAutoDeriveDualRoutesAndClassifyLegacyLANEndpoint() throws {
        let suite = "NASCandidates.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let router = NASRouteManager()
        let settings = AppSettings(defaults: defaults)
        settings.serverURL = "http://100.100.20.10:4533"
        settings.localServerURL = "http://192.168.31.10:4533"

        // Case A: Both companion overrides blank -> automatically derives BOTH LAN and Remote :8787
        let autoLANFirst = router.companionCandidates(settings: settings, preferLANFirst: true)
        XCTAssertEqual(autoLANFirst.map(\.url.absoluteString), [
            "http://192.168.31.10:8787",
            "http://100.100.20.10:8787",
        ])
        XCTAssertEqual(autoLANFirst.map(\.routeKind), [.lan, .remote])

        let autoRemoteFirst = router.companionCandidates(settings: settings, preferLANFirst: false)
        XCTAssertEqual(autoRemoteFirst.map(\.url.absoluteString), [
            "http://100.100.20.10:8787",
            "http://192.168.31.10:8787",
        ])

        // Case B: Legacy single-field setup where user previously entered a LAN IP in `analyticsEndpointURL`
        // -> still recognizes it as LAN AND keeps derived Remote Tailscale as failover!
        settings.analyticsEndpointURL = "http://192.168.31.10:8787"
        let legacyLAN = router.companionCandidates(settings: settings, preferLANFirst: false)
        XCTAssertEqual(legacyLAN.map(\.url.absoluteString), [
            "http://100.100.20.10:8787",
            "http://192.168.31.10:8787",
        ])
        XCTAssertEqual(legacyLAN.map(\.routeKind), [.remote, .lan])

        // Case C: Public HTTPS reverse proxy for Navidrome + Tailscale for companion + LAN direct at home
        settings.serverURL = "https://music.example.com"
        settings.analyticsEndpointURL = "http://100.100.20.10:8787"
        settings.localAnalyticsEndpointURL = ""
        let hybrid = router.companionCandidates(settings: settings, preferLANFirst: true)
        XCTAssertEqual(hybrid.map(\.url.absoluteString), [
            "http://192.168.31.10:8787",
            "http://100.100.20.10:8787",
        ])
    }

    // MARK: 3. Automatic LAN -> Remote Companion Failover for Vault & Analytics

    @MainActor
    func testVaultSyncTransparentlyFailsOverFromUnreachableLANToRemoteAndSendsUserSlotKey() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("DualRouteVault-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let suite = "DualRouteVault.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        settings.updateConnection(
            serverURL: "http://100.100.20.10:4533",
            username: "listener",
            password: "secret"
        )
        settings.localServerURL = "http://192.168.31.10:4533"
        settings.analyticsToken = "dual-token"
        settings.vaultAutoBackupEnabled = true

        NASRouteManager.shared.invalidateCachedCompanionRoute()
        defer { NASRouteManager.shared.invalidateCachedCompanionRoute() }

        let accountKey = settings.canonicalAccountID(
            forUsername: "listener",
            fallbackServerURL: settings.serverURL
        )

        let transport = FailoverMockTransport(unreachableHost: "192.168.31.10")
        let history = ListeningHistoryStore(defaults: defaults)
        let behavior = PlaybackBehaviorStore(defaults: defaults)
        history.activate(serverURL: accountKey)
        behavior.activate(serverURL: accountKey)

        let vault = PersonalDataVaultStore(
            transport: transport,
            defaults: defaults,
            insightCache: AIMusicInsightCache(rootDirectory: tempRoot.appendingPathComponent("AI", isDirectory: true)),
            translationStore: AITranslationRecordStore(rootDirectory: tempRoot.appendingPathComponent("Trans", isDirectory: true)),
            lyricsCache: LyricsDiskCache(rootDirectory: tempRoot.appendingPathComponent("Lyrics", isDirectory: true)),
            userOverrideStore: UserLyricsOverrideStore(rootDirectory: tempRoot.appendingPathComponent("Overrides", isDirectory: true)),
            eventStore: AnalyticsEventStore(storageDirectory: tempRoot.appendingPathComponent("Events", isDirectory: true), defaults: defaults)
        )

        // Force LAN-first ordering via an active LAN Navidrome URL, while LAN companion is unreachable
        let outcome = await vault.syncBidirectional(
            accountKey: accountKey,
            settings: settings,
            activeServerURL: "http://192.168.31.10:4533",
            history: history,
            behavior: behavior,
            trigger: "test_failover"
        )

        guard case .success = outcome else {
            return XCTFail("Vault sync should transparently fail over from LAN to Remote, got \(outcome)")
        }
        XCTAssertEqual(transport.attemptedHosts, ["192.168.31.10", "100.100.20.10"])
        XCTAssertEqual(NASRouteManager.shared.activeCompanionRouteKind, .remote)
        XCTAssertEqual(transport.lastUserSlotKey, LibraryIdentity.userSlotKey(username: "listener"))
        XCTAssertTrue(transport.lastAliasHashes.contains(
            PersonalDataVaultStore.accountHash(
                for: LibraryIdentity.account(serverURL: "http://192.168.31.10:4533", username: "listener")
            )
        ))
    }

    @MainActor
    func testCompanionHTTP401DoesNotMaskAuthErrorWithFailover() async throws {
        let suite = "Failover401.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        settings.serverURL = "http://100.100.20.10:4533"
        settings.localServerURL = "http://192.168.31.10:4533"
        let router = NASRouteManager()

        let transport = AuthFailureMockTransport()
        let (_, response, _) = try await router.executeCompanionRequest(
            path: "api/v1/vault/manifest",
            method: "GET",
            settings: settings,
            activeNavidromeURL: "http://192.168.31.10:4533",
            transport: transport
        )
        XCTAssertEqual(response.statusCode, 401)
        XCTAssertEqual(transport.attemptCount, 1, "HTTP 401 proves server was reached and must not trigger failover")
    }

    // MARK: 4. Expert-Panel P0 Regressions (Client Split-Brain, Keychain Token, Truncated FLAC, Multi-Slot Sessions)

    @MainActor
    func testApplyUpdatedRoutesPreservesSubsonicClientAccountIdentityForFavoritesAndLyrics() async throws {
        let suite = "RouteEditSplitBrain.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        let transport = StubRouteEditTransport()
        let session = NavidromeSession(transport: transport)

        let signedIn = await session.signIn(
            serverURL: "http://100.100.20.10:4533",
            username: "listener",
            password: "secret",
            settings: settings,
            savesCredentials: true
        )
        XCTAssertTrue(signedIn)
        let initialIdentity = session.activeLibraryIdentifier
        XCTAssertEqual(session.client?.accountIdentity, initialIdentity)

        // User edits Remote URL to a custom HTTPS domain while staying signed in
        settings.updateServerRoutes(
            primaryURL: "https://music.example.com",
            localURL: ""
        )
        let applied = await session.applyUpdatedRoutes(using: settings)
        XCTAssertTrue(applied)

        // Critical invariant: BOTH session.activeLibraryIdentifier AND client.accountIdentity MUST match!
        XCTAssertEqual(session.activeLibraryIdentifier, initialIdentity)
        XCTAssertEqual(session.client?.accountIdentity, initialIdentity)
        XCTAssertEqual(session.client?.baseURL.host, "music.example.com")

        // FavoritesStore must keep working seamlessly with the updated client (no silent mismatch abort)
        let favorites = FavoritesStore()
        favorites.activate(serverURL: session.activeLibraryIdentifier)
        await favorites.refresh(using: try XCTUnwrap(session.client))
        XCTAssertTrue(favorites.hasLoaded)
        XCTAssertEqual(favorites.songs.map(\.id), ["fav-1"])
    }

    @MainActor
    func testAnalyticsTokenMigratesFromUserDefaultsToKeychain() throws {
        let suite = "TokenKeychain.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("legacy-nas-token", forKey: "analytics.token")
        let mockKeychain = InMemoryCredentialStore()

        let settings = AppSettings(
            defaults: defaults,
            credentialStore: InMemoryCredentialStore(),
            aiKeyStore: InMemoryCredentialStore(),
            analyticsTokenStore: mockKeychain
        )
        XCTAssertEqual(settings.analyticsToken, "legacy-nas-token")
        XCTAssertEqual(mockKeychain.stored, "legacy-nas-token")
        XCTAssertNil(defaults.string(forKey: "analytics.token"), "Plaintext token must be purged from UserDefaults after Keychain migration")

        settings.analyticsToken = "rotated-token"
        XCTAssertEqual(mockKeychain.stored, "rotated-token")
        XCTAssertNil(defaults.string(forKey: "analytics.token"))
    }

    func testLosslessFLACCacheRejectsTruncatedDownloadByContentLength() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("truncated-\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: tmp) }

        try Data(repeating: 0xAA, count: 100).write(to: tmp)
        XCTAssertThrowsError(try LosslessFLACCache.validateDownloadedFile(at: tmp, expectedContentLength: 1024))
        XCTAssertNoThrow(try LosslessFLACCache.validateDownloadedFile(at: tmp, expectedContentLength: 100))
        XCTAssertNoThrow(try LosslessFLACCache.validateDownloadedFile(at: tmp, expectedContentLength: -1))
    }

    @MainActor
    func testPlaybackBehaviorListeningProfilePreservesNightAffinityUsingSessionHistory() throws {
        let suite = "MultiSlotProfile.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let lateNight = cal.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 1, minute: 30))!
        let afternoon = cal.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 14, minute: 0))!
        let priorNight = cal.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 1, minute: 15))!

        let song = NowPlayingSong(
            id: "night-song",
            title: "夜曲",
            artist: "周杰伦",
            album: "十一月的萧邦",
            duration: 226,
            streamURL: URL(string: "navi-demo://song/night-song")!,
            artworkURL: nil
        )
        let store = PlaybackBehaviorStore(defaults: defaults)
        store.activate(serverURL: "account-v1:test")
        // Latest completion was in the afternoon (which used to erase late-night affinity!)
        store.record(
            PlaybackHistoryEvent(song: song, playedAt: afternoon, kind: .completed, listenedSeconds: 226),
            for: "account-v1:test"
        )
        let nightSessions = [
            ListeningSessionRecord(
                startedAt: priorNight,
                endedAt: priorNight.addingTimeInterval(226),
                songID: song.id,
                title: song.title,
                artist: song.artist,
                album: song.album,
                durationSeconds: 226,
                playedSeconds: 226,
                sourceContext: .heartbeatMode,
                wasSkipped: false,
                wasCompleted: true,
                networkType: "wifi",
                crossfadeUsed: false
            )
        ]

        let profile = store.listeningProfile(now: lateNight, sessions: nightSessions)
        XCTAssertNotNil(profile)
        XCTAssertEqual(profile?.slot, .lateNight)
        XCTAssertGreaterThan(profile?.songAffinities["night-song"] ?? 0, 0.5)
    }

    @MainActor
    func testSessionRestoreKeepsCheckingStatusWithoutFlashingLoginView() async throws {
        let suite = "RestoreNoFlash.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(
            defaults: defaults,
            credentialStore: InMemoryCredentialStore(),
            aiKeyStore: InMemoryCredentialStore(),
            analyticsTokenStore: InMemoryCredentialStore()
        )
        settings.updateConnection(
            serverURL: "https://music.example.com",
            username: "makeapp",
            password: "secret"
        )

        let transport = SlowInspectableTransport()
        let session = NavidromeSession(transport: transport)
        XCTAssertEqual(session.status, .checking)

        let restoreTask = Task {
            await session.restore(using: settings)
        }
        await transport.waitUntilPingStarted()
        // While restore is mid-handshake, status MUST stay .checking (never .connecting)
        // so RootView never flashes LoginView before entering Home.
        XCTAssertEqual(session.status, .checking)
        XCTAssertFalse(session.isConnecting)

        transport.release()
        await restoreTask.value
        XCTAssertEqual(session.status, .connected)

        // Meanwhile, an explicit manual sign-in still exposes .connecting for LoginView's button spinner.
        let manualTransport = SlowInspectableTransport()
        let manualSession = NavidromeSession(transport: manualTransport)
        let signInTask = Task {
            await manualSession.signIn(
                serverURL: "https://music.example.com",
                username: "makeapp",
                password: "secret",
                settings: settings,
                savesCredentials: false
            )
        }
        await manualTransport.waitUntilPingStarted()
        XCTAssertEqual(manualSession.status, .connecting)
        XCTAssertTrue(manualSession.isConnecting)
        manualTransport.release()
        let ok = await signInTask.value
        XCTAssertTrue(ok)
        XCTAssertEqual(manualSession.status, .connected)
    }

    func testLosslessFLACCacheRecognizesCoreAudioEOFAndEnforces95PercentIntegrity() {
        let eofErr = NSError(domain: NSOSStatusErrorDomain, code: -39)
        let otherErr = NSError(domain: NSOSStatusErrorDomain, code: -50)
        XCTAssertTrue(LosslessFLACCache.isEndOfFileError(eofErr))
        XCTAssertFalse(LosslessFLACCache.isEndOfFileError(otherErr))

        // 99.8% complete FLAC hitting tail-block EOF is accepted
        XCTAssertTrue(LosslessFLACCache.hasSufficientDecodedFrames(written: 10_980_000, expected: 11_000_000))
        // Exactly 95% boundary is accepted; 94% or truncated downloads are still rejected
        XCTAssertTrue(LosslessFLACCache.hasSufficientDecodedFrames(written: 950_000, expected: 1_000_000))
        XCTAssertFalse(LosslessFLACCache.hasSufficientDecodedFrames(written: 940_000, expected: 1_000_000))
        XCTAssertFalse(LosslessFLACCache.hasSufficientDecodedFrames(written: 0, expected: 1_000_000))
        // Unknown header length (0) accepts non-empty decoded streams
        XCTAssertTrue(LosslessFLACCache.hasSufficientDecodedFrames(written: 44_100, expected: 0))
    }
}

@MainActor
private final class SlowInspectableTransport: SubsonicTransport {
    private var pingStarted = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func waitUntilPingStarted() async {
        if pingStarted { return }
        await withCheckedContinuation { cont in
            startWaiters.append(cont)
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for w in waiters { w.resume() }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        if url.path.hasSuffix("ping.view") {
            pingStarted = true
            let waiters = startWaiters
            startWaiters.removeAll()
            for w in waiters { w.resume() }

            if !released {
                await withCheckedContinuation { cont in
                    releaseWaiters.append(cont)
                }
            }
        }
        let inner: [String: Any] = url.path.hasSuffix("getAlbumList2.view")
            ? ["status": "ok", "albumList2": ["album": []]]
            : ["status": "ok"]
        let body = try JSONSerialization.data(withJSONObject: ["subsonic-response": inner])
        let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (body, http)
    }
}

private final class StubRouteEditTransport: SubsonicTransport, @unchecked Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let path = url.path
        let inner: [String: Any]
        if path.hasSuffix("ping.view") {
            inner = ["status": "ok"]
        } else if path.hasSuffix("getAlbumList2.view") {
            inner = ["status": "ok", "albumList2": ["album": []]]
        } else if path.hasSuffix("getStarred2.view") {
            inner = [
                "status": "ok",
                "starred2": [
                    "song": [
                        ["id": "fav-1", "title": "普通朋友", "artist": "陶喆", "album": "I'm OK", "duration": 250]
                    ]
                ],
            ]
        } else {
            inner = ["status": "ok"]
        }
        let body = try JSONSerialization.data(withJSONObject: ["subsonic-response": inner])
        let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (body, http)
    }
}

private final class InMemoryCredentialStore: PasswordCredentialStore {
    var stored: String?
    func load() -> String? { stored }
    func save(_ password: String) -> Bool {
        stored = password
        return true
    }
    func delete() { stored = nil }
}

private final class FailoverMockTransport: AnalyticsHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    let unreachableHost: String
    private(set) var attemptedHosts: [String] = []
    private(set) var lastUserSlotKey: String?
    private(set) var lastAliasHashes: [String] = []

    init(unreachableHost: String) {
        self.unreachableHost = unreachableHost
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let host = url.host ?? ""
        return try lock.withLock {
            attemptedHosts.append(host)
            if host == unreachableHost {
                throw URLError(.cannotConnectToHost)
            }
            if let body = request.httpBody,
               let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                lastUserSlotKey = obj["userSlotKey"] as? String
                lastAliasHashes = obj["aliasHashes"] as? [String] ?? []
                let accountHash = (obj["accountHash"] as? String) ?? "abcdef0123456789"
                let responseJSON: [String: Any] = [
                    "status": "ok",
                    "serverChanged": true,
                    "clientNeedsPull": false,
                    "manifest": [
                        "status": "ok",
                        "accountHash": accountHash,
                        "schemaVersion": 1,
                        "counts": [
                            "aiInsights": 0,
                            "aiTranslations": 0,
                            "skippedLyrics": 0,
                            "translatedLyrics": 0,
                            "userLyricsOverrides": 0,
                            "listeningHistory": 0,
                            "playbackBehavior": 0,
                            "snoozedTracks": 0,
                            "listeningSessions": 0,
                        ],
                    ],
                ]
                let data = try JSONSerialization.data(withJSONObject: responseJSON)
                let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (data, http)
            }
            let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(), http)
        }
    }
}

private final class AuthFailureMockTransport: AnalyticsHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var attemptCount = 0

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        return lock.withLock {
            attemptCount += 1
            let http = HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (Data(), http)
        }
    }
}
