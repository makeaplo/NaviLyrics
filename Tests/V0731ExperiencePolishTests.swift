import AVFoundation
import Foundation
import XCTest
@testable import NaviLyrics

@MainActor
final class V0731ExperiencePolishTests: XCTestCase {
    // MARK: - PlayerReturnTracker

    func testSingleJumpFromPlayerReopensOnPopOnce() {
        var tracker = PlayerReturnTracker<MainTab>()
        tracker.recordJumpFromPlayer(tab: .library, depthBeforePush: 1)

        // Push to ArtistView (depth 1 -> 2)
        XCTAssertFalse(tracker.handleNavigationDepthChange(
            tab: .library, newDepth: 2, hasCurrentSong: true, isPlayerPresented: false
        ))
        XCTAssertTrue(tracker.isArmed)

        // Pop back to depth 1 -> reopen Player
        XCTAssertTrue(tracker.handleNavigationDepthChange(
            tab: .library, newDepth: 1, hasCurrentSong: true, isPlayerPresented: false
        ))
        XCTAssertFalse(tracker.isArmed)

        // Further pop (depth 1 -> 0) must not reopen again
        XCTAssertFalse(tracker.handleNavigationDepthChange(
            tab: .library, newDepth: 0, hasCurrentSong: true, isPlayerPresented: false
        ))
    }

    func testMultiHopJumpOnlyReopensAfterLeavingOriginDestination() {
        var tracker = PlayerReturnTracker<MainTab>()
        tracker.recordJumpFromPlayer(tab: .home, depthBeforePush: 0)

        // Player -> Artist (depth 1) -> Album (depth 2)
        XCTAssertFalse(tracker.handleNavigationDepthChange(
            tab: .home, newDepth: 1, hasCurrentSong: true, isPlayerPresented: false
        ))
        XCTAssertFalse(tracker.handleNavigationDepthChange(
            tab: .home, newDepth: 2, hasCurrentSong: true, isPlayerPresented: false
        ))

        // Album -> Artist (depth 1): still inside jump tree, do NOT reopen
        XCTAssertFalse(tracker.handleNavigationDepthChange(
            tab: .home, newDepth: 1, hasCurrentSong: true, isPlayerPresented: false
        ))
        XCTAssertTrue(tracker.isArmed)

        // Artist -> Home root (depth 0): reopen Player
        XCTAssertTrue(tracker.handleNavigationDepthChange(
            tab: .home, newDepth: 0, hasCurrentSong: true, isPlayerPresented: false
        ))
        XCTAssertFalse(tracker.isArmed)
    }

    func testTabSwitchCancelsPlayerReturnAnchor() {
        var tracker = PlayerReturnTracker<MainTab>()
        tracker.recordJumpFromPlayer(tab: .home, depthBeforePush: 0)
        _ = tracker.handleNavigationDepthChange(
            tab: .home, newDepth: 1, hasCurrentSong: true, isPlayerPresented: false
        )

        tracker.handleTabSwitch(to: .search)
        XCTAssertFalse(tracker.isArmed)

        XCTAssertFalse(tracker.handleNavigationDepthChange(
            tab: .home, newDepth: 0, hasCurrentSong: true, isPlayerPresented: false
        ))
    }

    func testReopeningPlayerManuallyCancelsPendingReturnAnchor() {
        var tracker = PlayerReturnTracker<MainTab>()
        tracker.recordJumpFromPlayer(tab: .playlists, depthBeforePush: 1)
        _ = tracker.handleNavigationDepthChange(
            tab: .playlists, newDepth: 2, hasCurrentSong: true, isPlayerPresented: false
        )

        // User tapped a song inside AlbumView which explicitly opened Player
        tracker.handlePlayerPresented()
        XCTAssertFalse(tracker.isArmed)

        XCTAssertFalse(tracker.handleNavigationDepthChange(
            tab: .playlists, newDepth: 1, hasCurrentSong: true, isPlayerPresented: false
        ))
    }

    func testNoCurrentSongSuppressesPlayerReopen() {
        var tracker = PlayerReturnTracker<MainTab>()
        tracker.recordJumpFromPlayer(tab: .library, depthBeforePush: 0)
        _ = tracker.handleNavigationDepthChange(
            tab: .library, newDepth: 1, hasCurrentSong: true, isPlayerPresented: false
        )
        XCTAssertFalse(tracker.handleNavigationDepthChange(
            tab: .library, newDepth: 0, hasCurrentSong: false, isPlayerPresented: false
        ))
        XCTAssertFalse(tracker.isArmed)
    }

    // MARK: - AI Artist Insight Target & Cache

    func testArtistInsightTargetMetadataAndDiskCacheRoundTrip() throws {
        let target = AIMusicInsightTarget.artist(
            id: "art-jay",
            name: "周杰伦",
            albumCount: 17,
            songCount: 142,
            albumSummaries: ["范特西 (2001)", "叶惠美 (2003)"]
        )
        XCTAssertEqual(target.cacheKey, "artist-art-jay")
        XCTAssertEqual(target.navigationTitle, "AI 艺人档案")
        XCTAssertEqual(target.displayTitle, "周杰伦")
        XCTAssertEqual(target.displaySubtitle, "17 张专辑 · 142 首曲目")

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NaviLyricsArtistInsightTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = AIMusicInsightCache(rootDirectory: dir)
        let insight = AIMusicInsight(
            objectiveNotes: "华语流行乐坛最具代表性的创作歌手之一。",
            subjectiveNotes: "融合中国风与 R&B，旋律线条极具辨识度。",
            listeningMood: "夜晚通勤或怀旧漫步",
            tags: ["华语流行", "中国风", "R&B"],
            generatedAt: Date(timeIntervalSince1970: 1_797_100_000)
        )
        cache.save(insight, accountKey: "acct-test", targetKey: target.cacheKey)
        let loaded = cache.load(accountKey: "acct-test", targetKey: target.cacheKey)
        XCTAssertEqual(loaded, insight)
    }

    // MARK: - Radio Artist Collaboration & Case-Insensitive Recommendations

    private func makeSong(
        _ id: String,
        artist: String,
        title: String? = nil,
        album: String = "Album"
    ) -> SubsonicSong {
        SubsonicSong(
            id: id,
            title: title ?? id,
            artist: artist,
            album: album,
            duration: 210,
            suffix: "flac",
            bitRate: 1000,
            coverArt: nil,
            isStarred: false,
            bpm: nil,
            genre: "Pop",
            year: 2020,
            samplingRate: 44100,
            bitDepth: 16,
            channelCount: 2
        )
    }

    func testCollaborationTracksCountAsOverlappingLeadArtist() {
        XCTAssertTrue(RadioContext.artistsOverlap("周杰伦", "周杰伦 / 费玉清"))
        XCTAssertTrue(RadioContext.artistsOverlap("周杰伦 ∕ 梁心颐", "周杰伦"))
        XCTAssertTrue(RadioContext.artistsOverlap("Taylor Swift", "Taylor Swift (feat. Bon Iver)"))
        XCTAssertFalse(RadioContext.artistsOverlap("周杰伦", "林俊杰"))
        XCTAssertEqual(RadioContext.primaryArtistKey("周杰伦 / 费玉清"), "周杰伦")

        let seed = makeSong("seed", artist: "周杰伦", title: "晴天")
        let duet = makeSong("duet", artist: "周杰伦 / 费玉清", title: "千里之外")
        let other = makeSong("other", artist: "林俊杰", title: "江南")
        let seedNow = SubsonicClient.demo().makeNowPlayingSong(from: seed)
        let context = RadioContext(seed: seedNow, recent: [], avoidIDs: [], salt: 1)

        let ranked = PersonalizedRecommendationEngine.recommend(
            songs: [seed, duet, other],
            behavior: [],
            favorites: [seed, duet],
            radio: context,
            now: Date(timeIntervalSince1970: 1_797_100_000),
            limit: 5
        )
        // Because duet shares lead artist 周杰伦 with seed, 林俊杰 should come before the duet
        XCTAssertEqual(ranked.first?.id, "other")
    }

    func testRecordingKeyDeduplicatesTaylorsVersionAndDeluxeSuffixes() {
        let orig = makeSong("1", artist: "Taylor Swift", title: "Love Story")
        let tv = makeSong("2", artist: "Taylor Swift", title: "Love Story (Taylor's Version)")
        let vault = makeSong("3", artist: "Taylor Swift", title: "Love Story (From The Vault) (Taylor's Version)")
        XCTAssertEqual(RadioContext.recordingKey(orig), RadioContext.recordingKey(tv))
        XCTAssertEqual(RadioContext.recordingKey(orig), RadioContext.recordingKey(vault))
    }

    func testPersonalizedRecommendationMatchesArtistsCaseInsensitively() {
        let fav = makeSong("fav", artist: "Dua Lipa", title: "Levitating", album: "Future Nostalgia")
        let candidate = makeSong("cand", artist: "dua lipa", title: "Physical", album: "Other Album")
        let other = makeSong("other", artist: "Someone Else", title: "Track", album: "Another")
        let profile = TimeOfDayAffinityProfile(
            slot: .evening,
            artistAffinities: ["DUA LIPA": 0.8],
            songAffinities: [:]
        )

        let recs = PersonalizedRecommendationEngine.recommend(
            songs: [other, candidate],
            behavior: [],
            favorites: [fav],
            timeOfDayProfile: profile,
            now: Date(timeIntervalSince1970: 1_797_100_000),
            limit: 2
        )
        XCTAssertEqual(recs.first?.id, "cand")
    }

    // MARK: - Recommendation Feedback Attribution

    func testRecommendationFeedbackDistinguishesManualAlbumVsHeartbeat() {
        let store = PlayerStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let song = SubsonicClient.demo().makeNowPlayingSong(from: makeSong("s1", artist: "李宗盛", title: "山丘"))

        store.load(queue: [song], startingAt: 0, autoplay: false, source: .album)
        let manualProps = store.recommendationFeedbackProperties(songID: "s1", action: "favorite")
        XCTAssertEqual(manualProps["source"], "album")
        XCTAssertEqual(manualProps["automatic"], "false")
        XCTAssertNil(manualProps["entryID"])

        store.load(queue: [song], startingAt: 0, autoplay: false, source: .heartbeatMode)
        let autoProps = store.recommendationFeedbackProperties(songID: "s1", action: "favorite")
        XCTAssertEqual(autoProps["source"], "heartbeat_mode")
        XCTAssertEqual(autoProps["automatic"], "true")
        XCTAssertNotNil(autoProps["entryID"])
    }

    // MARK: - Seek Cancels Active Crossfade

    func testSeekCancelsActiveCrossfadeImmediately() async throws {
        let url1 = try makeShortWAV()
        let url2 = try makeShortWAV()
        defer {
            try? FileManager.default.removeItem(at: url1)
            try? FileManager.default.removeItem(at: url2)
        }

        let store = PlayerStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        store.crossfadePolicyProvider = { (CrossfadeOption.sixSeconds, false) }
        let s1 = NowPlayingSong(
            id: "wav1", title: "Track 1", artist: "A", album: "Alb1",
            duration: 16, streamURL: url1, artworkURL: nil, suffix: "wav", bitRate: 128
        )
        let s2 = NowPlayingSong(
            id: "wav2", title: "Track 2", artist: "B", album: "Alb2",
            duration: 16, streamURL: url2, artworkURL: nil, suffix: "wav", bitRate: 128
        )

        store.load(queue: [s1, s2], startingAt: 0, autoplay: true, source: .album)
        try await waitUntil { store.isPlaying }
        store.playNext()
        try await Task.sleep(for: .milliseconds(50))
        // Regardless of micro-fade timing, user seek must cancel any crossfade and leave isCrossfading == false.
        store.seek(to: 4.0)
        XCTAssertFalse(store.isCrossfading)
        store.pause()
    }

    private func makeShortWAV() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 8000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 128_000))
        buffer.frameLength = buffer.frameCapacity
        if let ch = buffer.floatChannelData?[0] {
            ch.initialize(repeating: 0, count: Int(buffer.frameLength))
        }
        try file.write(from: buffer)
        return url
    }

    private func waitUntil(_ predicate: () -> Bool, steps: Int = 150) async throws {
        for _ in 0..<steps {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for condition")
    }
}
