import Foundation

/// Pure resolver that picks the single-line lyric text to display in the iOS lock screen /
/// Control Center / CarPlay subtitle slot (`MPMediaItemPropertyArtist`), gracefully falling
/// back to `nil` (so the artist name is restored) during intros, instrumental interludes,
/// outros, or when only unsynced static lyrics exist.
enum LockScreenLyricsResolver {
    private static let outroGraceDuration: TimeInterval = 2.5

    static func hasSyncedTimestamps(in lyrics: [LyricLine]) -> Bool {
        guard !lyrics.isEmpty else { return false }
        if lyrics.contains(where: { $0.time.isFinite && $0.time > 0.05 }) {
            return true
        }
        return lyrics.count == 1
            && !cleanedLineText(lyrics[0].text).isEmpty
            && (lyrics[0].duration ?? 0) > 0
    }

    static func activeSubtitle(
        at playbackTime: TimeInterval,
        lyrics: [LyricLine],
        interludes: [LyricInterlude],
        advanceTime: TimeInterval = 0
    ) -> String? {
        guard playbackTime.isFinite,
              hasSyncedTimestamps(in: lyrics) else {
            return nil
        }

        let clampedAdvance = advanceTime.isFinite ? min(max(advanceTime, -1), 1) : 0
        let adjustedTime = max(0, playbackTime + clampedAdvance)

        // Restore the artist name during long intros and instrumental breaks.
        if interludes.contains(where: {
            adjustedTime >= $0.startTime && adjustedTime < $0.followingLyricTime
        }) {
            return nil
        }

        let position = LyricPlaybackTimeline.position(at: adjustedTime, in: lyrics)
        guard let activeID = position.highlightedLyricID,
              let activeIndex = lyrics.firstIndex(where: { $0.id == activeID }) else {
            return nil
        }

        let line = lyrics[activeIndex]

        // Restore the artist name once the final lyric line has clearly ended.
        if activeIndex == lyrics.index(before: lyrics.endIndex),
           let endTime = preciseEndTime(for: line),
           adjustedTime > endTime + outroGraceDuration {
            return nil
        }

        let text = cleanedLineText(line.text)
        guard !text.isEmpty else { return nil }
        return text
    }

    private static func cleanedLineText(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func preciseEndTime(for line: LyricLine) -> TimeInterval? {
        if let lastEnd = line.syllables.last?.endTime, lastEnd.isFinite, lastEnd > line.time {
            return lastEnd
        }
        if let duration = line.duration, duration.isFinite, duration > 0 {
            return line.time + duration
        }
        return nil
    }
}

/// Keeps synchronized lyrics loaded for the active track even while the screen is locked
/// and `PlayerView` is not mounted, feeding line-change updates back to `PlayerStore`.
@MainActor
final class LockScreenLyricsCoordinator {
    static let shared = LockScreenLyricsCoordinator()

    var onLyricsReady: (() -> Void)?

    private var activeSongID: String?
    private var loadedSongID: String?
    private var lines: [LyricLine] = []
    private var interludes: [LyricInterlude] = []
    private var loadTask: Task<Void, Never>?

    init() {}

    func updateTrack(
        _ song: NowPlayingSong?,
        client: SubsonicClient?,
        enabled: Bool,
        allowsExternalFallback: Bool
    ) {
        let nextID = song?.id
        activeSongID = nextID

        guard enabled, let song, let client else {
            loadTask?.cancel()
            loadTask = nil
            let hadLyrics = !lines.isEmpty || loadedSongID != nil
            loadedSongID = nil
            lines = []
            interludes = []
            if hadLyrics {
                onLyricsReady?()
            }
            return
        }

        if loadedSongID == song.id, !lines.isEmpty {
            onLyricsReady?()
            return
        }

        loadTask?.cancel()
        loadedSongID = nil
        lines = []
        interludes = []

        let store = NaviLyricsStore(
            client: client,
            allowsExternalFallback: allowsExternalFallback
        )
        if let cached = store.cachedLyrics(for: song.id), !cached.isEmpty {
            loadedSongID = song.id
            lines = cached
            interludes = LyricInterludeTimeline.interludes(in: cached)
            onLyricsReady?()
            return
        }

        let targetID = song.id
        loadTask = Task { @MainActor [weak self] in
            await store.load(for: song)
            guard let self,
                  !Task.isCancelled,
                  self.activeSongID == targetID else {
                return
            }
            self.loadedSongID = targetID
            self.lines = store.lyrics
            self.interludes = LyricInterludeTimeline.interludes(in: store.lyrics)
            self.onLyricsReady?()
        }
    }

    /// Mirrors lyric refreshes triggered in `PlayerView` (e.g. picking another candidate
    /// or finishing online fetch) straight to the lock screen without reloading.
    func applyExternalLyricsUpdate(songID: String, lines updatedLines: [LyricLine]) {
        guard activeSongID == songID else { return }
        loadTask?.cancel()
        loadTask = nil
        loadedSongID = songID
        lines = updatedLines
        interludes = LyricInterludeTimeline.interludes(in: updatedLines)
        onLyricsReady?()
    }

    func subtitle(
        for songID: String,
        at elapsed: TimeInterval,
        enabled: Bool,
        advanceTime: TimeInterval = 0
    ) -> String? {
        guard enabled,
              loadedSongID == songID,
              !lines.isEmpty else {
            return nil
        }
        return LockScreenLyricsResolver.activeSubtitle(
            at: elapsed,
            lyrics: lines,
            interludes: interludes,
            advanceTime: advanceTime
        )
    }

    func reset() {
        loadTask?.cancel()
        loadTask = nil
        activeSongID = nil
        loadedSongID = nil
        lines = []
        interludes = []
    }
}
