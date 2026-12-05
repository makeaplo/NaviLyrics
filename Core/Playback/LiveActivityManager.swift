import ActivityKit
import Foundation
import Observation
import UIKit

/// Manages the iOS Dynamic Island and Lock Screen Live Activity lifecycle,
/// syncing song metadata, live lyric lines, progress timers, and optional thumbnails.
@MainActor
@Observable
final class LiveActivityManager {
    private struct UpdateFingerprint: Equatable {
        let songID: String
        let isPlaying: Bool
        let seekRevision: Int
        let activeLyricID: String?
        let showsTranslation: Bool
        let durationBucket: Int
        let artworkFileName: String?
    }

    private static let minimumCoalesceInterval: TimeInterval = 0.35

    private(set) var isActivityActive = false

    private var activityID: String?
    private var currentSongID: String?
    private var currentLyrics: [LyricLine] = []
    private var currentArtworkFileName: String?
    private var lastFingerprint: UpdateFingerprint?
    private var lastPushDate: Date = .distantPast
    private var lyricsTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var coalesceTask: Task<Void, Never>?
    private var activeLyricsStore: NaviLyricsStore?

    /// Pure state builder exposed for unit tests and payload budget verification.
    nonisolated static func makeContentState(
        song: NowPlayingSong,
        isPlaying: Bool,
        progress: TimeInterval,
        duration: TimeInterval,
        activeLine: LyricLine?,
        showsTranslation: Bool,
        artworkFileName: String?,
        now: Date = Date()
    ) -> NaviLyricsLiveActivityAttributes.ContentState {
        let safeDuration = duration.isFinite ? max(duration, 0) : 0
        let safeProgress: TimeInterval = {
            guard progress.isFinite else { return 0 }
            let clampedLow = max(progress, 0)
            return safeDuration > 0 ? min(clampedLow, safeDuration) : clampedLow
        }()

        let startDate: Date?
        let endDate: Date?
        if isPlaying, safeDuration > 0 {
            let start = now.addingTimeInterval(-safeProgress)
            startDate = start
            endDate = start.addingTimeInterval(safeDuration)
        } else {
            startDate = nil
            endDate = nil
        }

        let primaryLyric = activeLine.map {
            NaviLyricsLiveActivityFormatting.truncated($0.text, maxLength: 120)
        }
        let secondaryLyric: String? = {
            guard showsTranslation,
                  let translation = activeLine?.translation,
                  !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return NaviLyricsLiveActivityFormatting.truncated(translation, maxLength: 100)
        }()

        let seed = song.album.isEmpty ? song.title : song.album
        return NaviLyricsLiveActivityAttributes.ContentState(
            songID: song.id,
            title: NaviLyricsLiveActivityFormatting.truncated(song.title, maxLength: 80),
            artist: NaviLyricsLiveActivityFormatting.truncated(song.artist, maxLength: 80),
            album: NaviLyricsLiveActivityFormatting.truncated(song.album, maxLength: 80),
            currentLyric: primaryLyric?.isEmpty == false ? primaryLyric : nil,
            secondaryLyric: secondaryLyric?.isEmpty == false ? secondaryLyric : nil,
            isPlaying: isPlaying,
            progress: safeProgress,
            duration: safeDuration,
            playbackStartDate: startDate,
            playbackEndDate: endDate,
            artworkFileName: artworkFileName,
            accentHue: NaviLyricsLiveActivityFormatting.accentHue(seed: seed)
        )
    }

    func cleanupOrphanedActivities() async {
        await Self.endActivitiesInBackground(except: activityID)
    }

    func sync(
        player: PlayerStore,
        session: NavidromeSession,
        settings: AppSettings
    ) {
        guard settings.liveActivityEnabled,
              session.status == .connected,
              let song = player.currentSong else {
            endActivity()
            return
        }

        if currentSongID != song.id {
            currentSongID = song.id
            currentLyrics = []
            currentArtworkFileName = nil
            lastFingerprint = nil
            loadLyricsAndPrefetch(
                for: song,
                nextSong: player.nextSong,
                client: session.client,
                player: player,
                settings: settings
            )
            prepareArtworkThumbnail(
                for: song,
                player: player,
                settings: settings
            )
        } else if let client = session.client {
            lyricsStore(for: client).prefetch(for: player.nextSong)
        }

        pushIfNeeded(player: player, settings: settings, urgent: false)
    }

    func syncUrgent(
        player: PlayerStore,
        session: NavidromeSession,
        settings: AppSettings
    ) {
        guard settings.liveActivityEnabled,
              session.status == .connected,
              let song = player.currentSong else {
            endActivity()
            return
        }

        if currentSongID != song.id {
            sync(player: player, session: session, settings: settings)
            return
        }
        pushIfNeeded(player: player, settings: settings, urgent: true)
    }

    func endActivity() {
        lyricsTask?.cancel()
        lyricsTask = nil
        artworkTask?.cancel()
        artworkTask = nil
        coalesceTask?.cancel()
        coalesceTask = nil
        currentSongID = nil
        currentLyrics = []
        currentArtworkFileName = nil
        lastFingerprint = nil
        isActivityActive = false

        activityID = nil
        Task {
            await Self.endActivitiesInBackground(except: nil)
            NaviLyricsLiveActivityArtworkStore.clearAll()
        }
    }

    private func lyricsStore(for client: SubsonicClient) -> NaviLyricsStore {
        if let activeLyricsStore,
           activeLyricsStore.client.connectionID == client.connectionID {
            return activeLyricsStore
        }
        let store = NaviLyricsStore(client: client)
        activeLyricsStore = store
        return store
    }

    private func loadLyricsAndPrefetch(
        for song: NowPlayingSong,
        nextSong: NowPlayingSong?,
        client: SubsonicClient?,
        player: PlayerStore,
        settings: AppSettings
    ) {
        lyricsTask?.cancel()
        guard let client else { return }
        let store = lyricsStore(for: client)

        if let cached = store.cachedLyrics(for: song.id) {
            currentLyrics = cached
            store.prefetch(for: nextSong)
            return
        }

        let songID = song.id
        lyricsTask = Task { @MainActor [weak self] in
            await store.load(for: song)
            guard let self,
                  !Task.isCancelled,
                  self.currentSongID == songID else {
                return
            }
            self.currentLyrics = store.lyrics
            store.prefetch(for: player.nextSong)
            self.pushIfNeeded(player: player, settings: settings, urgent: true)
        }
    }

    private func prepareArtworkThumbnail(
        for song: NowPlayingSong,
        player: PlayerStore,
        settings: AppSettings
    ) {
        artworkTask?.cancel()
        guard let artworkURL = song.artworkURL,
              artworkURL.scheme != "navi-demo",
              NaviLyricsLiveActivityArtworkStore.containerURL != nil else {
            return
        }
        let songID = song.id
        artworkTask = Task { @MainActor [weak self] in
            guard let image = await ArtworkImageRepository.shared.image(for: artworkURL),
                  !Task.isCancelled,
                  let self,
                  self.currentSongID == songID else {
                return
            }
            let fileName = await Self.saveThumbnailInBackground(
                image: image,
                songID: songID
            )
            guard !Task.isCancelled,
                  self.currentSongID == songID,
                  let fileName else {
                return
            }
            self.currentArtworkFileName = fileName
            self.pushIfNeeded(player: player, settings: settings, urgent: true)
        }
    }

    @concurrent
    private nonisolated static func saveThumbnailInBackground(
        image: UIImage,
        songID: String
    ) async -> String? {
        NaviLyricsLiveActivityArtworkStore.saveThumbnail(
            from: image,
            songID: songID
        )
    }

    private func pushIfNeeded(
        player: PlayerStore,
        settings: AppSettings,
        urgent: Bool
    ) {
        guard let song = player.currentSong else { return }
        let progress = player.estimatedProgress()
        let advanceTime = settings.effectiveLyricsAdvanceTime(for: currentLyrics)
        let activeLine = activeLyricLine(
            at: max(progress + advanceTime, 0),
            in: currentLyrics
        )
        let showsTranslation = settings.lyricsTranslationEnabled
        let durationBucket = player.duration > 0 ? Int(player.duration.rounded()) : 0
        let fingerprint = UpdateFingerprint(
            songID: song.id,
            isPlaying: player.isPlaying,
            seekRevision: player.seekRevision,
            activeLyricID: activeLine?.id,
            showsTranslation: showsTranslation,
            durationBucket: durationBucket,
            artworkFileName: currentArtworkFileName
        )

        if fingerprint == lastFingerprint, activityID != nil {
            return
        }

        let state = Self.makeContentState(
            song: song,
            isPlaying: player.isPlaying,
            progress: progress,
            duration: player.duration,
            activeLine: activeLine,
            showsTranslation: showsTranslation,
            artworkFileName: currentArtworkFileName
        )

        let elapsedSinceLastPush = Date().timeIntervalSince(lastPushDate)
        if !urgent, activityID != nil, elapsedSinceLastPush < Self.minimumCoalesceInterval {
            coalesceTask?.cancel()
            let delay = Self.minimumCoalesceInterval - elapsedSinceLastPush
            coalesceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled else { return }
                self.pushIfNeeded(player: player, settings: settings, urgent: true)
            }
            return
        }

        coalesceTask?.cancel()
        coalesceTask = nil
        lastFingerprint = fingerprint
        lastPushDate = Date()
        deliver(state: state)
    }

    private func deliver(state: NaviLyricsLiveActivityAttributes.ContentState) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            isActivityActive = false
            return
        }

        let staleDate: Date? = state.isPlaying
            ? (state.playbackEndDate?.addingTimeInterval(30)
                ?? Date().addingTimeInterval(600))
            : Date().addingTimeInterval(1_800)

        if let activeID = activityID {
            isActivityActive = true
            Task { @MainActor [weak self] in
                let updated = await Self.updateActivityInBackground(
                    id: activeID,
                    state: state,
                    staleDate: staleDate
                )
                guard let self, self.activityID == activeID else { return }
                if !updated {
                    self.activityID = nil
                    self.isActivityActive = false
                }
            }
            return
        }

        do {
            let attributes = NaviLyricsLiveActivityAttributes(
                sessionID: UUID().uuidString
            )
            let content = ActivityContent(state: state, staleDate: staleDate)
            let created = try Activity.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )
            activityID = created.id
            isActivityActive = true
        } catch {
            isActivityActive = false
        }
    }

    @concurrent
    private nonisolated static func updateActivityInBackground(
        id: String,
        state: NaviLyricsLiveActivityAttributes.ContentState,
        staleDate: Date?
    ) async -> Bool {
        guard let target = Activity<NaviLyricsLiveActivityAttributes>.activities
            .first(where: { $0.id == id }) else {
            return false
        }
        let content = ActivityContent(state: state, staleDate: staleDate)
        await target.update(content)
        return true
    }

    @concurrent
    private nonisolated static func endActivitiesInBackground(
        except keepID: String?
    ) async {
        for item in Activity<NaviLyricsLiveActivityAttributes>.activities
            where item.id != keepID {
            await item.end(nil, dismissalPolicy: .immediate)
        }
    }

    private func activeLyricLine(
        at time: TimeInterval,
        in lyrics: [LyricLine]
    ) -> LyricLine? {
        guard !lyrics.isEmpty else { return nil }
        let position = LyricPlaybackTimeline.position(at: time, in: lyrics)
        guard let id = position.highlightedLyricID else { return nil }
        return lyrics.first { $0.id == id }
    }

    isolated deinit {
        lyricsTask?.cancel()
        artworkTask?.cancel()
        coalesceTask?.cancel()
    }
}
