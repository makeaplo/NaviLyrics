import AVFAudio
import Foundation
import XCTest
@testable import NaviLyrics

final class RemoteStreamingAndReliabilityTests: XCTestCase {
    // MARK: 1. Remote Route Classification

    func testRemoteRouteClassificationHandlesDualServerLANAndTailscaleCGNAT() {
        let lanURL = URL(string: "http://192.168.1.10:4533")!
        let localDNSURL = URL(string: "http://nas.local:4533")!
        let tailscaleURL = URL(string: "http://100.64.0.10:4533")!
        let publicURL = URL(string: "https://music.example.com")!

        XCTAssertFalse(
            NavidromeSession.isRemoteServerURL(lanURL, routeLabel: "局域网加速", hasLocalServerConfigured: true)
        )
        XCTAssertFalse(
            NavidromeSession.isRemoteServerURL(tailscaleURL, routeLabel: "本地演示", hasLocalServerConfigured: true)
        )
        XCTAssertTrue(
            NavidromeSession.isRemoteServerURL(tailscaleURL, routeLabel: "主地址", hasLocalServerConfigured: true)
        )
        XCTAssertFalse(
            NavidromeSession.isRemoteServerURL(lanURL, routeLabel: "主地址", hasLocalServerConfigured: false)
        )
        XCTAssertFalse(
            NavidromeSession.isRemoteServerURL(localDNSURL, routeLabel: "主地址", hasLocalServerConfigured: false)
        )
        XCTAssertTrue(
            NavidromeSession.isRemoteServerURL(tailscaleURL, routeLabel: "主地址", hasLocalServerConfigured: false)
        )
        XCTAssertTrue(
            NavidromeSession.isRemoteServerURL(publicURL, routeLabel: "主地址", hasLocalServerConfigured: false)
        )
    }

    // MARK: 2. Route-Aware Streaming & FLAC Prefetch Policy

    @MainActor
    func testRemoteWiFiPausesFLACPrefetchAndAppliesRemoteTranscodingPolicy() {
        let suiteName = "RemotePolicyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let song = NowPlayingSong(
            id: "remote-flac-1",
            title: "最后的战役",
            artist: "周杰伦",
            album: "八度空间",
            duration: 251,
            streamURL: URL(string: "http://100.64.0.10:4533/rest/stream.view?id=remote-flac-1&u=demo")!,
            artworkURL: nil,
            suffix: "flac",
            bitRate: 968
        )

        let store = PlayerStore(defaults: defaults)

        // Case A: Outside Wi-Fi (isCellular == false, isRemoteRoute == true) with lossless + pause prefetch
        store.streamingPolicyProvider = { (false, .originalLossless, true) }
        store.isRemoteRouteProvider = { true }
        XCTAssertFalse(store.willPrefetchFLAC(for: song))
        XCTAssertNil(URLComponents(url: store.effectivePlaybackURL(for: song), resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "format" }))
        store.load(queue: [song], startingAt: 0, autoplay: false, source: .album)
        XCTAssertEqual(store.activeAudioQualityBadge?.label, "无损 · FLAC · 968 kbps")
        XCTAssertEqual(store.activeAudioQualityBadge?.isLossless, true)
        XCTAssertTrue(store.activeAudioQualityBadge?.detail?.contains("FLAC") ?? false)
        XCTAssertTrue(store.activeAudioQualityBadge?.detail?.contains("外出网络") ?? false)

        // Case B: Outside Wi-Fi with AAC 320 remote quality setting
        store.streamingPolicyProvider = { (false, .aac320, true) }
        store.isRemoteRouteProvider = { true }
        XCTAssertFalse(store.willPrefetchFLAC(for: song))
        let transcodedItems = URLComponents(
            url: store.effectivePlaybackURL(for: song),
            resolvingAgainstBaseURL: false
        )?.queryItems ?? []
        XCTAssertEqual(transcodedItems.first(where: { $0.name == "format" })?.value, "aac")
        XCTAssertEqual(transcodedItems.first(where: { $0.name == "maxBitRate" })?.value, "320")
        store.load(queue: [song], startingAt: 0, autoplay: false, source: .album)
        XCTAssertEqual(store.activeAudioQualityBadge?.label, "AAC · 320 kbps")
        XCTAssertEqual(store.activeAudioQualityBadge?.isLossless, false)
        XCTAssertTrue(store.activeAudioQualityBadge?.detail?.contains("外出转码") ?? false)

        // Case C: Home LAN Wi-Fi (isCellular == false, isRemoteRoute == false) ignores remote transcode & keeps FLAC prefetch
        store.streamingPolicyProvider = { (false, .aac320, true) }
        store.isRemoteRouteProvider = { false }
        XCTAssertTrue(store.willPrefetchFLAC(for: song))
        XCTAssertNil(URLComponents(url: store.effectivePlaybackURL(for: song), resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "format" }))
        store.load(queue: [song], startingAt: 0, autoplay: false, source: .album)
        XCTAssertEqual(store.activeAudioQualityBadge?.label, "无损 · FLAC · 968 kbps")
        XCTAssertEqual(store.activeAudioQualityBadge?.isLossless, true)
        XCTAssertTrue(store.activeAudioQualityBadge?.detail?.contains("家里 Wi-Fi") ?? false)

        // Case D: Hi-Res 24-bit/96kHz FLAC shows pro Hi-Res badge
        let hiResSong = NowPlayingSong(
            id: "hires-1",
            title: "Hi-Res Track",
            artist: "Artist",
            album: "Album",
            duration: 240,
            streamURL: URL(string: "http://192.168.1.10:4533/rest/stream.view?id=hires-1")!,
            artworkURL: nil,
            suffix: "flac",
            bitRate: 2800,
            samplingRate: 96_000,
            bitDepth: 24
        )
        store.load(queue: [hiResSong], startingAt: 0, autoplay: false, source: .album)
        XCTAssertEqual(store.activeAudioQualityBadge?.label, "Hi-Res · FLAC · 24-bit/96kHz")
        XCTAssertEqual(store.activeAudioQualityBadge?.isLossless, true)
        store.reset()
    }

    @MainActor
    func testListeningHistoryRetainsMoreThan100UniqueTracks() {
        let suiteName = "HistoryCapTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let history = ListeningHistoryStore(defaults: defaults)
        let account = "http://192.168.1.10:4533|demo"
        let baseDate = Date(timeIntervalSince1970: 1_797_100_000)
        for i in 0..<125 {
            let song = NowPlayingSong(
                id: "track-\(i)",
                title: "Song \(i)",
                artist: "Artist",
                album: "Album",
                duration: 200,
                streamURL: URL(string: "navi-demo://track-\(i)")!,
                artworkURL: nil
            )
            history.record(
                PlaybackHistoryEvent(song: song, playedAt: baseDate.addingTimeInterval(Double(i)), kind: .qualified),
                for: account
            )
        }
        XCTAssertEqual(history.items.count, 125)
    }

    // MARK: 3. Serialized LosslessFLACCache & Stale Download Cancellation

    func testLosslessFLACCacheSerializesDownloadsAndCancelsStalePrefetches() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SerializedFLACCache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tracker = ConcurrencyTracker()
        let cache = LosslessFLACCache(rootDirectory: dir, maxCachedFiles: 3) { url in
            await tracker.enter()
            defer { Task { await tracker.leave() } }
            try await Task.sleep(for: .milliseconds(80))
            try Task.checkCancellation()
            throw URLError(.cannotDecodeContentData) // stop before audio decode; we're testing download concurrency
        }

        let t1 = cache.prepareLosslessFile(songID: "s1", streamURL: URL(string: "http://100.64.0.10:4533/s1")!)
        let t2 = cache.prepareLosslessFile(songID: "s2", streamURL: URL(string: "http://100.64.0.10:4533/s2")!)
        let t3 = cache.prepareLosslessFile(songID: "s3", streamURL: URL(string: "http://100.64.0.10:4533/s3")!)

        // Cancel s2 while queued, keeping s1 and s3.
        cache.cancelAllExcept(keeping: ["s1", "s3"])
        XCTAssertFalse(cache.inFlightSongIDs.contains("s2"))

        _ = await t1.value
        _ = await t2.value
        _ = await t3.value

        let maxConcurrent = await tracker.maxConcurrent
        let startedCount = await tracker.totalStarted
        XCTAssertEqual(maxConcurrent, 1, "FLAC cache must serialize downloads to avoid saturating home uplink")
        XCTAssertLessThanOrEqual(startedCount, 2, "Cancelled queued task s2 should not execute")
    }

    // MARK: 4. NetworkPathMonitor Wi-Fi-to-Wi-Fi Route Signature Change

    @MainActor
    func testNetworkPathMonitorFiresRouteChangeOnWiFiSignatureSwitch() {
        let monitor = NetworkPathMonitor(startMonitoring: false)
        var routeChanges = 0
        monitor.onNetworkRouteChanged = { routeChanges += 1 }

        monitor.applyPathState(isCellular: false, isReachable: true, routeSignature: "en0:wifi|gw:192.168.1.1")
        XCTAssertEqual(routeChanges, 0)

        // Identical signature does not spuriously trigger re-probe
        monitor.applyPathState(isCellular: false, isReachable: true, routeSignature: "en0:wifi|gw:192.168.1.1")
        XCTAssertEqual(routeChanges, 0)

        // Moving from home Wi-Fi to office Wi-Fi (different gateway / Tailscale interface) fires route change
        monitor.applyPathState(isCellular: false, isReachable: true, routeSignature: "en0:wifi,utun4:other|gw:10.0.0.1")
        XCTAssertEqual(routeChanges, 1)
    }

    // MARK: 5. 1-Shot Automatic Network Failure Recovery

    @MainActor
    func testPlayerStoreAutoRecoversOnceOnTransientNetworkErrorAndStopsLooping() async {
        let suiteName = "AutoRetryTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Classifier coverage
        XCTAssertTrue(PlayerStore.isTransientNetworkError(error: URLError(.timedOut), message: nil))
        XCTAssertTrue(PlayerStore.isTransientNetworkError(error: URLError(.networkConnectionLost), message: nil))
        let wrappedError = NSError(
            domain: "AVFoundationErrorDomain",
            code: -11800,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)]
        )
        XCTAssertTrue(PlayerStore.isTransientNetworkError(error: wrappedError, message: nil))
        XCTAssertTrue(PlayerStore.isTransientNetworkError(error: nil, message: "请求超时。"))
        XCTAssertFalse(PlayerStore.isTransientNetworkError(error: nil, message: "不支持的音频编码格式"))

        let lanClient = SubsonicClient(
            baseURL: URL(string: "http://192.168.1.10:4533")!,
            username: "demo",
            password: "pw"
        )
        let remoteClient = SubsonicClient(
            baseURL: URL(string: "http://100.64.0.10:4533")!,
            username: "demo",
            password: "pw",
            canonicalServerURL: URL(string: "http://100.64.0.10:4533")!
        )
        let song = lanClient.makeNowPlayingSong(
            from: SubsonicSong(
                id: "retry-1",
                title: "半岛铁盒",
                artist: "周杰伦",
                album: "八度空间",
                duration: 319,
                suffix: "flac",
                bitRate: 925,
                coverArt: nil,
                isStarred: false
            )
        )

        let store = PlayerStore(defaults: defaults)
        var recoveryCalls = 0
        var reportedErrors: [String] = []
        store.onTransientNetworkFailure = {
            recoveryCalls += 1
            return remoteClient
        }
        store.onPlaybackErrorReported = { msg in
            reportedErrors.append(msg)
        }

        store.load(queue: [song], startingAt: 0, autoplay: false, source: .album)
        XCTAssertEqual(store.currentSong?.streamURL.host, "192.168.1.10")

        // First transient timeout triggers 1-shot route re-probe + URL rebind without surfacing error banner
        store.simulatePlaybackFailureForTesting(error: URLError(.timedOut), message: "请求超时。")
        try? await Task.sleep(for: .milliseconds(120))

        XCTAssertEqual(recoveryCalls, 1)
        XCTAssertEqual(store.currentSong?.streamURL.host, "100.64.0.10")
        XCTAssertNil(store.playbackErrorMessage)
        XCTAssertTrue(reportedErrors.isEmpty)

        // Second consecutive timeout on the retried item must NOT loop; it surfaces the error cleanly
        store.simulatePlaybackFailureForTesting(error: URLError(.timedOut), message: "请求超时。")
        try? await Task.sleep(for: .milliseconds(80))

        XCTAssertEqual(recoveryCalls, 1, "Auto-recovery must be strictly 1-shot per failure episode")
        XCTAssertNotNil(store.playbackErrorMessage)
        XCTAssertEqual(reportedErrors.count, 1)
        store.reset()
    }

    // MARK: 6. Track Issue Auto-Snooze Defaults & Event Payload

    func testTrackIssueFlagAutoSnoozeDefaultsAndEventPayload() {
        XCTAssertTrue(TrackIssueFlagSheet.defaultSnooze(for: .audio))
        XCTAssertTrue(TrackIssueFlagSheet.defaultSnooze(for: .deleteRequest))
        XCTAssertFalse(TrackIssueFlagSheet.defaultSnooze(for: .metadata))
        XCTAssertFalse(TrackIssueFlagSheet.defaultSnooze(for: .lyrics))
        XCTAssertFalse(TrackIssueFlagSheet.defaultSnooze(for: .duplicate))
        XCTAssertFalse(TrackIssueFlagSheet.defaultSnooze(for: .other))

        let track = FlaggableTrack(
            song: NowPlayingSong(
                id: "bad-audio-1",
                title: "Test Track",
                artist: "Artist",
                album: "Album",
                duration: 210,
                streamURL: URL(string: "navi-demo://bad-audio-1")!,
                artworkURL: nil,
                suffix: "flac",
                bitRate: 900
            ),
            progress: 42
        )
        let snoozedProps = track.buildEventProperties(category: .audio, note: "杂音", snoozed: true)
        XCTAssertEqual(snoozedProps["snoozed"], "true")
        XCTAssertEqual(snoozedProps["issueType"], "audio_defect")

        let normalProps = track.buildEventProperties(category: .metadata, note: "", snoozed: false)
        XCTAssertNil(normalProps["snoozed"])
    }
}

private actor ConcurrencyTracker {
    private var current = 0
    private(set) var maxConcurrent = 0
    private(set) var totalStarted = 0

    func enter() {
        current += 1
        totalStarted += 1
        if current > maxConcurrent {
            maxConcurrent = current
        }
    }

    func leave() {
        current = max(current - 1, 0)
    }
}
