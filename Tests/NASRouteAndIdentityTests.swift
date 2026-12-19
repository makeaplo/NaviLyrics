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
