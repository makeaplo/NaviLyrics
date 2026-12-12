import Foundation
import XCTest
@testable import NaviLyrics

final class V05FeaturesTests: XCTestCase {
    // MARK: 1. Equal-Power Crossfade Curve & Same-Album Policy

    func testEqualPowerCrossfadeMaintainsConstantPowerAcrossFade() {
        for step in 0...20 {
            let progress = Double(step) / 20.0
            let volumes = CrossfadePolicy.equalPowerVolumes(progress: progress)
            let power = volumes.outgoing * volumes.outgoing + volumes.incoming * volumes.incoming
            XCTAssertEqual(power, 1.0, accuracy: 0.001, "Equal-power sum must remain constant at p=\(progress)")
        }
        let start = CrossfadePolicy.equalPowerVolumes(progress: 0)
        XCTAssertEqual(start.outgoing, 1.0, accuracy: 0.001)
        XCTAssertEqual(start.incoming, 0.0, accuracy: 0.001)

        let end = CrossfadePolicy.equalPowerVolumes(progress: 1)
        XCTAssertEqual(end.outgoing, 0.0, accuracy: 0.001)
        XCTAssertEqual(end.incoming, 1.0, accuracy: 0.001)
    }

    func testCrossfadePolicyRespectsSameAlbumRepeatOneAndSleepTimer() {
        let trackA = makeSong(id: "a", title: "Track A", artist: "The Weeknd", album: "Dawn FM", duration: 210)
        let trackSameAlbum = makeSong(id: "b", title: "Track B", artist: "The Weeknd", album: "Dawn FM", duration: 205)
        let trackDiffAlbum = makeSong(id: "c", title: "Track C", artist: "Jay Chou", album: "Fantasy", duration: 240)
        let shortSkit = makeSong(id: "d", title: "Interlude", artist: "Other", album: "Other", duration: 8)

        // Different albums -> full crossfade
        XCTAssertEqual(
            CrossfadePolicy.effectiveDuration(
                option: .fourSeconds,
                current: trackA,
                next: trackDiffAlbum,
                repeatMode: .off,
                isSleepTimerEndOfTrack: false,
                skipSameAlbum: true
            ),
            4
        )

        // Same album consecutive tracks -> skipped when skipSameAlbum is true
        XCTAssertEqual(
            CrossfadePolicy.effectiveDuration(
                option: .fourSeconds,
                current: trackA,
                next: trackSameAlbum,
                repeatMode: .off,
                isSleepTimerEndOfTrack: false,
                skipSameAlbum: true
            ),
            0
        )

        // Same album allowed when skipSameAlbum is false
        XCTAssertEqual(
            CrossfadePolicy.effectiveDuration(
                option: .fourSeconds,
                current: trackA,
                next: trackSameAlbum,
                repeatMode: .off,
                isSleepTimerEndOfTrack: false,
                skipSameAlbum: false
            ),
            4
        )

        // Repeat-one & End-of-track sleep timer disable crossfade
        XCTAssertEqual(
            CrossfadePolicy.effectiveDuration(
                option: .sixSeconds,
                current: trackA,
                next: trackDiffAlbum,
                repeatMode: .one,
                isSleepTimerEndOfTrack: false,
                skipSameAlbum: false
            ),
            0
        )
        XCTAssertEqual(
            CrossfadePolicy.effectiveDuration(
                option: .sixSeconds,
                current: trackA,
                next: trackDiffAlbum,
                repeatMode: .off,
                isSleepTimerEndOfTrack: true,
                skipSameAlbum: false
            ),
            0
        )

        // Short skit skipped
        XCTAssertEqual(
            CrossfadePolicy.effectiveDuration(
                option: .fourSeconds,
                current: shortSkit,
                next: trackDiffAlbum,
                repeatMode: .off,
                isSleepTimerEndOfTrack: false,
                skipSameAlbum: false
            ),
            0
        )
    }

    // MARK: 2. Analytics Event Store & Self-Hosted NAS Reporter

    @MainActor
    func testAnalyticsReporterUploadsBatchAndClearsQueueOnlyOnSuccess() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NaviLyrics-Analytics-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "NaviLyrics.V05Analytics.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AnalyticsEventStore(storageDirectory: tempDir, defaults: defaults)
        store.trackUI("open_player", screen: "home", properties: ["mode": "lyrics"])
        let now = Date()
        store.recordListeningSession(
            ListeningSessionRecord(
                startedAt: now.addingTimeInterval(-190),
                endedAt: now,
                songID: "song-42",
                title: "Blinding Lights",
                artist: "The Weeknd",
                album: "After Hours",
                durationSeconds: 200,
                playedSeconds: 190,
                sourceContext: .album,
                wasSkipped: false,
                wasCompleted: true,
                networkType: "wifi",
                crossfadeUsed: true
            )
        )
        XCTAssertEqual(store.pendingUIEvents.count, 1)
        XCTAssertEqual(store.pendingListeningSessions.count, 1)

        let diagLog = PlaybackDiagnosticsLog(logDirectory: tempDir.appendingPathComponent("diag"))
        diagLog.record(category: "AVPlayer", event: "playbackFailure", fields: ["songID": "song-42"])

        let settings = AppSettings(
            defaults: defaults,
            credentialStore: InMemoryCredentialStore(),
            aiKeyStore: InMemoryCredentialStore()
        )
        settings.analyticsAutoReportEnabled = true
        settings.analyticsEndpointURL = "http://100.124.22.25:8787"
        settings.analyticsToken = "secret-nas-token"

        // Failure case must preserve pending queue for retry
        let failingTransport = MockAnalyticsTransport(statusCode: 503, responseBody: Data())
        let failingReporter = AnalyticsReporter(
            eventStore: store,
            transport: failingTransport,
            defaults: defaults
        )
        let failResult = await failingReporter.uploadIfEligible(
            settings: settings,
            trigger: "version_5tap",
            includeAllDiagnostics: true,
            force: true,
            diagnosticsLog: diagLog
        )
        if case .failed = failResult {
            // expected
        } else {
            XCTFail("Expected failed result on HTTP 503")
        }
        XCTAssertEqual(store.pendingUIEvents.count, 1)
        XCTAssertEqual(store.pendingListeningSessions.count, 1)

        // Success case clears uploaded events & sends Bearer token + exact NAS JSON schema
        let responseJSON = """
        {"status":"ok","batchID":"b1","accepted":{"uiEvents":1,"listeningSessions":1,"diagnosticLogs":1}}
        """.data(using: .utf8)!
        let okTransport = MockAnalyticsTransport(statusCode: 200, responseBody: responseJSON)
        let okReporter = AnalyticsReporter(
            eventStore: store,
            transport: okTransport,
            defaults: defaults
        )
        let okResult = await okReporter.uploadIfEligible(
            settings: settings,
            trigger: "version_5tap",
            includeAllDiagnostics: true,
            force: true,
            diagnosticsLog: diagLog
        )
        XCTAssertEqual(okResult, .success(uiEvents: 1, sessions: 1, diagnostics: 1))
        XCTAssertEqual(store.pendingUIEvents.count, 0)
        XCTAssertEqual(store.pendingListeningSessions.count, 0)
        XCTAssertEqual(okTransport.lastRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer secret-nas-token")
        XCTAssertEqual(okTransport.lastRequest?.url?.path, "/api/v1/ingest")

        // Verify suggested endpoint derivation from Tailscale Navidrome URL
        XCTAssertEqual(
            AnalyticsReporter.suggestedEndpoint(from: "http://100.124.22.25:4533"),
            "http://100.124.22.25:8787"
        )

        // Default auto-report should be enabled and derive endpoint from active Navidrome host
        let freshSuite = "NaviLyrics.V05DefaultAuto.\(UUID().uuidString)"
        let freshDefaults = UserDefaults(suiteName: freshSuite)!
        defer { freshDefaults.removePersistentDomain(forName: freshSuite) }
        let freshSettings = AppSettings(
            defaults: freshDefaults,
            credentialStore: InMemoryCredentialStore(),
            aiKeyStore: InMemoryCredentialStore()
        )
        XCTAssertTrue(freshSettings.analyticsAutoReportEnabled)
        XCTAssertEqual(
            AnalyticsReporter.resolvedBaseURL(
                settings: freshSettings,
                activeServerURL: "http://100.124.22.25:4533"
            )?.absoluteString,
            "http://100.124.22.25:8787"
        )
    }

    // MARK: 3. Dual-Server Auto-Switching & Primary Identity Preservation

    @MainActor
    func testDualServerPrefersReachableLANAndFallsBackToPrimary() async {
        let lanReachableTransport = DualServerProbeTransport(reachableHost: "192.168.1.10")
        let session = NavidromeSession(transport: lanReachableTransport)
        let pickedLAN = await session.selectReachableServerURL(
            primaryURLString: "http://100.124.22.25:4533",
            localURLString: "http://192.168.1.10:4533",
            username: "makeapp",
            password: "pw",
            localProbeTimeout: 0.5
        )
        XCTAssertEqual(pickedLAN.connectURL, "http://192.168.1.10:4533")
        XCTAssertEqual(pickedLAN.routeLabel, "局域网加速")

        let lanUnreachableTransport = DualServerProbeTransport(reachableHost: "100.124.22.25")
        let fallbackSession = NavidromeSession(transport: lanUnreachableTransport)
        let pickedPrimary = await fallbackSession.selectReachableServerURL(
            primaryURLString: "http://100.124.22.25:4533",
            localURLString: "http://192.168.1.10:4533",
            username: "makeapp",
            password: "pw",
            localProbeTimeout: 0.5
        )
        XCTAssertEqual(pickedPrimary.connectURL, "http://100.124.22.25:4533")
        XCTAssertEqual(pickedPrimary.routeLabel, "主地址")
    }

    // MARK: 4. All Songs Sorting & Filtering

    func testAllSongsSortingAndFiltering() {
        let songs = [
            SubsonicSong(id: "1", title: "晴天", artist: "周杰伦", album: "叶惠美", duration: 269, suffix: "flac", bitRate: 900, coverArt: nil, isStarred: false),
            SubsonicSong(id: "2", title: "Blinding Lights", artist: "The Weeknd", album: "After Hours", duration: 200, suffix: "flac", bitRate: 950, coverArt: nil, isStarred: false),
            SubsonicSong(id: "3", title: "After Hours", artist: "The Weeknd", album: "After Hours", duration: 361, suffix: "flac", bitRate: 980, coverArt: nil, isStarred: false),
        ]

        let filtered = AllSongsSortOption.filter(songs, query: "weeknd")
        XCTAssertEqual(filtered.count, 2)

        let byTitle = AllSongsSortOption.title.sort(filtered)
        XCTAssertEqual(byTitle.map(\.id), ["3", "2"])

        let byAlbum = AllSongsSortOption.album.sort(filtered)
        XCTAssertEqual(byAlbum.map(\.id), ["3", "2"])
    }

    // MARK: Helpers

    private func makeSong(
        id: String,
        title: String,
        artist: String,
        album: String,
        duration: TimeInterval
    ) -> NowPlayingSong {
        NowPlayingSong(
            id: id,
            title: title,
            artist: artist,
            album: album,
            duration: duration,
            streamURL: URL(string: "http://100.124.22.25:4533/rest/stream.view?id=\(id)")!,
            artworkURL: nil,
            suffix: "flac",
            bitRate: 900
        )
    }
}

private final class MockAnalyticsTransport: AnalyticsHTTPTransport, @unchecked Sendable {
    let statusCode: Int
    let responseBody: Data
    var lastRequest: URLRequest?

    init(statusCode: Int, responseBody: Data) {
        self.statusCode = statusCode
        self.responseBody = responseBody
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lastRequest = request
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        )!
        return (responseBody, response)
    }
}

private final class DualServerProbeTransport: SubsonicTransport, @unchecked Sendable {
    let reachableHost: String

    init(reachableHost: String) {
        self.reachableHost = reachableHost
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url, url.host == reachableHost else {
            throw URLError(.cannotConnectToHost)
        }
        let body = #"{"subsonic-response":{"status":"ok","version":"1.16.1"}}"#.data(using: .utf8)!
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        )!
        return (body, response)
    }
}

@MainActor
private final class InMemoryCredentialStore: PasswordCredentialStore {
    private var stored: String?
    func load() -> String? { stored }
    func save(_ password: String) -> Bool { stored = password; return true }
    func delete() { stored = nil }
}
