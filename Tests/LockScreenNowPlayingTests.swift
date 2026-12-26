import Foundation
import MediaPlayer
import XCTest
@testable import NaviLyrics

final class LockScreenNowPlayingTests: XCTestCase {
    private func makeSong(
        id: String = "s1",
        title: String = "thank u, next",
        artist: String = "Ariana Grande",
        duration: TimeInterval = 207
    ) -> NowPlayingSong {
        NowPlayingSong(
            id: id,
            title: title,
            artist: artist,
            album: "thank u, next",
            duration: duration,
            streamURL: URL(string: "navi-demo://\(id)")!,
            artworkURL: nil,
            artworkIdentifier: nil,
            suffix: "flac",
            bitRate: 960
        )
    }

    // MARK: - 1. Lock Screen Lyric Resolver (Intro, Active Line, Interlude, Outro, Unsynced)

    @MainActor
    func testResolverReturnsCurrentLineAndRestoresArtistDuringIntroInterludeAndOutro() {
        let lyrics = [
            LyricLine(id: "l1", time: 10.0, duration: 3.5, text: "Thought I'd end up with Sean"),
            LyricLine(id: "l2", time: 14.0, duration: 3.0, text: "But he wasn't a match"),
            // 13-second instrumental break (17.0 -> 30.0) triggers an interlude!
            LyricLine(id: "l3", time: 30.0, duration: 4.0, text: "One taught me love\nOne taught me patience"),
        ]
        let interludes = LyricInterludeTimeline.interludes(in: lyrics)

        // Prelude (before first lyric at 10s) -> nil (shows artist name)
        XCTAssertNil(LockScreenLyricsResolver.activeSubtitle(at: 2.0, lyrics: lyrics, interludes: interludes))
        // First lyric line active
        XCTAssertEqual(
            LockScreenLyricsResolver.activeSubtitle(at: 10.2, lyrics: lyrics, interludes: interludes),
            "Thought I'd end up with Sean"
        )
        // Second lyric line active
        XCTAssertEqual(
            LockScreenLyricsResolver.activeSubtitle(at: 15.0, lyrics: lyrics, interludes: interludes),
            "But he wasn't a match"
        )
        // Instrumental interlude (17.0 ..< 30.0) -> nil (restores artist name)
        XCTAssertNil(LockScreenLyricsResolver.activeSubtitle(at: 22.0, lyrics: lyrics, interludes: interludes))
        // Resumes immediately at 30.0 (multiline normalized cleanly to single line)
        XCTAssertEqual(
            LockScreenLyricsResolver.activeSubtitle(at: 30.0, lyrics: lyrics, interludes: interludes),
            "One taught me love One taught me patience"
        )
        // Outro (after 30 + 4 + 2.5 = 36.5s) -> nil (restores artist name)
        XCTAssertNil(LockScreenLyricsResolver.activeSubtitle(at: 38.0, lyrics: lyrics, interludes: interludes))
    }

    @MainActor
    func testResolverIgnoresUnsyncedStaticLyricsAndAppliesAdvanceOffset() {
        let staticLyrics = [
            LyricLine(id: "u1", time: 0, text: "Line 1"),
            LyricLine(id: "u2", time: 0, text: "Line 2"),
        ]
        XCTAssertFalse(LockScreenLyricsResolver.hasSyncedTimestamps(in: staticLyrics))
        XCTAssertNil(LockScreenLyricsResolver.activeSubtitle(at: 10, lyrics: staticLyrics, interludes: []))

        let synced = [
            LyricLine(id: "s1", time: 10.0, duration: 3.0, text: "First"),
            LyricLine(id: "s2", time: 15.0, duration: 3.0, text: "Second"),
        ]
        // With +0.5s advance offset, at 14.6s we are already at adjustedTime = 15.1s -> "Second"
        XCTAssertEqual(
            LockScreenLyricsResolver.activeSubtitle(at: 14.6, lyrics: synced, interludes: [], advanceTime: 0.5),
            "Second"
        )
    }

    // MARK: - 2. NowPlayingRemoteController Favorite Command & Subtitle Live Updates

    @MainActor
    func testRemoteControllerUpdatesLikeCommandAndPushesSubtitleImmediatelyOnLineChange() {
        let controller = NowPlayingRemoteController()
        let song = makeSong()
        let center = MPRemoteCommandCenter.shared()

        let baseAvailability = NowPlayingRemoteController.CommandAvailability(
            canTogglePlayback: true,
            isPlaying: true,
            canPlayPrevious: true,
            canPlayNext: true,
            duration: song.duration,
            repeatMode: .off,
            isShuffleEnabled: false,
            canToggleFavorite: true,
            isFavorite: false
        )

        // Intro (nil lyricSubtitle) -> artist name shown, likeCommand enabled & inactive
        controller.updateNowPlayingInfo(
            song: song,
            elapsed: 2.0,
            duration: song.duration,
            isPlaying: true,
            availability: baseAvailability,
            lyricSubtitle: nil,
            force: true
        )
        XCTAssertEqual(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "thank u, next")
        XCTAssertEqual(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtist] as? String, "Ariana Grande")
        XCTAssertTrue(center.likeCommand.isEnabled)
        XCTAssertFalse(center.likeCommand.isActive)
        XCTAssertFalse(center.dislikeCommand.isEnabled)
        XCTAssertFalse(center.bookmarkCommand.isEnabled)

        // Lyric line changes just 0.2s later (force = false!) -> MUST bypass 1s throttle immediately!
        controller.updateNowPlayingInfo(
            song: song,
            elapsed: 2.2,
            duration: song.duration,
            isPlaying: true,
            availability: baseAvailability,
            lyricSubtitle: "Thought I'd end up with Sean",
            force: false
        )
        XCTAssertEqual(
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtist] as? String,
            "Thought I'd end up with Sean"
        )

        // Favoriting updates likeCommand.isActive to true
        let likedAvailability = NowPlayingRemoteController.CommandAvailability(
            canTogglePlayback: true,
            isPlaying: true,
            canPlayPrevious: true,
            canPlayNext: true,
            duration: song.duration,
            repeatMode: .off,
            isShuffleEnabled: false,
            canToggleFavorite: true,
            isFavorite: true
        )
        controller.updateAvailability(likedAvailability)
        XCTAssertTrue(center.likeCommand.isEnabled)
        XCTAssertTrue(center.likeCommand.isActive)

        // Clean up global center state
        controller.reset(availability: NowPlayingRemoteController.CommandAvailability(
            canTogglePlayback: false,
            isPlaying: false,
            canPlayPrevious: false,
            canPlayNext: false,
            duration: 0,
            repeatMode: .off,
            isShuffleEnabled: false,
            canToggleFavorite: false,
            isFavorite: false
        ))
    }

    // MARK: - 3. PlayerStore Hooks, Coordinator External Update & AppSettings Persistence

    @MainActor
    func testPlayerStoreNotifiesSongChangeAndFeedsLockScreenLyricSubtitle() throws {
        let suite = "LockScreenPlayer.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        XCTAssertTrue(settings.lockScreenLyricsEnabled)
        settings.lockScreenLyricsEnabled = false
        let reloadedSettings = AppSettings(defaults: defaults)
        XCTAssertFalse(reloadedSettings.lockScreenLyricsEnabled)

        let player = PlayerStore(defaults: defaults)
        defer { player.reset() }

        let coordinator = LockScreenLyricsCoordinator()
        var observedSongIDs: [String?] = []
        player.onCurrentSongChanged = { song in
            observedSongIDs.append(song?.id)
        }
        player.isFavoriteProvider = { $0 == "s1" }
        player.onSetFavoriteRequested = { _, _ in }
        player.lockScreenLyricSubtitleProvider = { song, elapsed in
            coordinator.subtitle(for: song.id, at: elapsed, enabled: true)
        }

        // Verify explicit isNegative semantics on MPFeedbackCommandEvent
        XCTAssertTrue(NowPlayingRemoteController.targetFavoriteState(forIsNegative: false))
        XCTAssertFalse(NowPlayingRemoteController.targetFavoriteState(forIsNegative: true))

        let song = makeSong(id: "s1")
        player.load(song: song, autoplay: false)
        XCTAssertEqual(observedSongIDs, ["s1"])
        XCTAssertTrue(MPRemoteCommandCenter.shared().likeCommand.isEnabled)
        XCTAssertTrue(MPRemoteCommandCenter.shared().likeCommand.isActive)

        // Feed lyrics via external update (matching PlayerView load / override flow)
        let lines = [
            LyricLine(id: "a", time: 1.0, duration: 3.0, text: "Thank u, next"),
        ]
        // Activate tracking for s1 before applying external update
        coordinator.updateTrack(song, client: nil, enabled: false, allowsExternalFallback: false)
        coordinator.applyExternalLyricsUpdate(songID: "s1", lines: lines)
        XCTAssertEqual(coordinator.subtitle(for: "s1", at: 1.5, enabled: true), "Thank u, next")
        XCTAssertNil(coordinator.subtitle(for: "s1", at: 1.5, enabled: false))

        // Restoring server lyrics with empty result MUST clear lock-screen lyric residue immediately!
        coordinator.applyExternalLyricsUpdate(songID: "s1", lines: [])
        XCTAssertNil(coordinator.subtitle(for: "s1", at: 1.5, enabled: true))
    }

    @MainActor
    func testFavoritesStoreSetFavoriteIsIdempotentAndDoesNotUnfavoriteOnDuplicateLike() async throws {
        let client = SubsonicClient.demo()
        let store = FavoritesStore()
        store.activate(serverURL: client.accountIdentity)
        await store.refresh(using: client)

        let song = try XCTUnwrap(client.demoPreviewSongs().first)
        var changeCalls = 0
        store.onChange = { changeCalls += 1 }

        // Explicitly set favorite = true
        let first = await store.setFavorite(song: song, isFavorite: true, using: client)
        XCTAssertEqual(first, true)
        XCTAssertTrue(store.isFavorite(songID: song.id))

        // Repeating explicit favorite = true (e.g. CarPlay/Siri duplicate command) MUST stay true!
        let callsBefore = changeCalls
        let second = await store.setFavorite(song: song, isFavorite: true, using: client)
        XCTAssertEqual(second, true)
        XCTAssertTrue(store.isFavorite(songID: song.id))
        XCTAssertGreaterThan(changeCalls, callsBefore)

        // Explicit favorite = false unfavorites cleanly
        let third = await store.setFavorite(song: song, isFavorite: false, using: client)
        XCTAssertEqual(third, false)
        XCTAssertFalse(store.isFavorite(songID: song.id))
    }
}
