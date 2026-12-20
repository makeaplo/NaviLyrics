import Foundation
import Observation

nonisolated struct PlaybackBehaviorSummary: Codable, Hashable, Identifiable, Sendable {
    let id: String
    var title: String
    var artist: String
    var album: String
    var duration: TimeInterval
    var artworkIdentifier: String?
    var playCount: Int
    var completionCount: Int
    var skipCount: Int
    var lastPlayedAt: Date?
    var lastCompletedAt: Date?
    var lastSkippedAt: Date?
    // Optional so older records remain readable. Legacy skips have no duration.
    var earlySkips: [Date]?
    var automaticPlayCount: Int?
    var automaticCompletionCount: Int?

    var playWeight: Double { Double(playCount) - 0.6 * Double(automaticPlayCount ?? 0) }
    var completionWeight: Double { Double(completionCount) - 0.6 * Double(automaticCompletionCount ?? 0) }

    func recentEarlySkips(at now: Date) -> [Date] {
        (earlySkips ?? []).filter { date in
            date > (lastCompletedAt ?? .distantPast) && date <= now && now.timeIntervalSince(date) < 14 * 86_400
        }
    }

    func isCoolingDown(at now: Date) -> Bool {
        let skips = recentEarlySkips(at: now)
        return skips.count >= 2 && now.timeIntervalSince(skips.max() ?? .distantPast) < 86_400
    }

    init(song: NowPlayingSong) {
        id = song.id
        title = song.title
        artist = song.artist
        album = song.album
        duration = song.duration
        artworkIdentifier = song.artworkIdentifier
        playCount = 0
        completionCount = 0
        skipCount = 0
        lastPlayedAt = nil
        lastCompletedAt = nil
        lastSkippedAt = nil
    }

    var lastActivityAt: Date {
        [lastPlayedAt, lastCompletedAt, lastSkippedAt]
            .compactMap { $0 }
            .max() ?? .distantPast
    }

    var hasPositiveSignal: Bool {
        playCount > 0 || completionCount > 0
    }
}

@MainActor
@Observable
final class PlaybackBehaviorStore {
    static let maximumStoredItems = 3_000

    private struct PersistedBehavior: Codable {
        var entriesByServer: [String: [PlaybackBehaviorSummary]] = [:]
    }

    private let defaults: UserDefaults
    private let storageKey = "playbackBehavior.v1"

    private(set) var mutedUntil: [String: Date] = [:]
    private var muteKey: String { "radio.mutedUntil.v1." + activeServerURL }

    nonisolated struct SnoozedTrackEntry: Identifiable, Hashable, Sendable {
        let id: String
        let expiresAt: Date

        func remainingDays(at now: Date = Date()) -> Int {
            max(1, Int(ceil(expiresAt.timeIntervalSince(now) / 86_400)))
        }
    }

    func mutedIDs(at now: Date = Date()) -> Set<String> {
        Set(mutedUntil.compactMap { $0.value > now ? $0.key : nil })
    }

    func activeSnoozedEntries(at now: Date = Date()) -> [SnoozedTrackEntry] {
        mutedUntil
            .compactMap { key, expires in
                expires > now ? SnoozedTrackEntry(id: key, expiresAt: expires) : nil
            }
            .sorted { lhs, rhs in
                if lhs.expiresAt != rhs.expiresAt { return lhs.expiresAt > rhs.expiresAt }
                return lhs.id < rhs.id
            }
    }

    func clearAllSnoozes() {
        guard !activeServerURL.isEmpty else { return }
        mutedUntil = [:]
        defaults.removeObject(forKey: muteKey)
    }

    func setSnoozed(_ snoozed: Bool, songID: String, now: Date = Date()) {
        guard !activeServerURL.isEmpty, !songID.isEmpty else { return }
        mutedUntil = mutedUntil.filter { $0.value > now }
        mutedUntil[songID] = snoozed ? now.addingTimeInterval(30 * 86_400) : nil
        defaults.set(mutedUntil, forKey: muteKey)
    }

    // Combines timestamped listening sessions (preserving multi-slot affinity even if a night
    // track is replayed once in the daytime) with account-scoped completion summaries
    // (preserving imported Apple Music history that precedes local session logs).
    func listeningProfile(
        now: Date = Date(),
        sessions: [ListeningSessionRecord] = []
    ) -> TimeOfDayAffinityProfile? {
        let slot = ListeningTimeSlot.current(date: now)
        var artists = [String: Double]()
        var songs = [String: Double]()

        // 1. High-fidelity multi-session profile (scoped to songs/artists known to this account when available)
        if !sessions.isEmpty {
            let knownSongIDs = Set(items.map(\.id))
            let scopedSessions = knownSongIDs.isEmpty
                ? sessions
                : sessions.filter { knownSongIDs.contains($0.songID) }
            let sessionProfile = ListeningRecapEngine.buildTimeOfDayProfile(
                sessions: scopedSessions.isEmpty ? sessions : scopedSessions,
                for: slot,
                now: now
            )
            songs = sessionProfile.songAffinities
            artists = sessionProfile.artistAffinities
        }

        // 2. Supplement with behavior summaries (covers imported history without local session records)
        for item in items {
            guard let end = item.lastCompletedAt, end <= now,
                  now.timeIntervalSince(end) < 90 * 86_400,
                  ListeningTimeSlot.slot(forHour: Calendar.current.component(.hour, from: end)) == slot else { continue }
            let strength = min(1, item.completionWeight / 4)
            songs[item.id] = max(songs[item.id] ?? 0, strength)
            if !item.artist.isEmpty {
                artists[item.artist] = min(1, max(artists[item.artist] ?? 0, strength))
            }
        }
        return (songs.isEmpty && artists.isEmpty)
            ? nil
            : TimeOfDayAffinityProfile(slot: slot, artistAffinities: artists, songAffinities: songs)
    }

    private(set) var activeServerURL = ""
    private(set) var items: [PlaybackBehaviorSummary] = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func activate(serverURL: String) {
        let normalizedURL = Self.normalizedServerURL(serverURL)
        guard activeServerURL != normalizedURL else { return }

        activeServerURL = normalizedURL
        mutedUntil = defaults.dictionary(forKey: muteKey) as? [String: Date] ?? [:]
        guard !normalizedURL.isEmpty else {
            items = []
            return
        }
        items = persistedBehavior().entriesByServer[normalizedURL] ?? []
        sortAndTrim()
    }

    func deactivate() {
        activeServerURL = ""
        mutedUntil = [:]
        items = []
    }

    func record(_ event: PlaybackHistoryEvent, for serverURL: String) {
        activate(serverURL: serverURL)
        guard !activeServerURL.isEmpty else { return }

        let index: Int
        if let existingIndex = items.firstIndex(where: { $0.id == event.song.id }) {
            index = existingIndex
        } else {
            items.append(PlaybackBehaviorSummary(song: event.song))
            index = items.index(before: items.endIndex)
        }

        var summary = items[index]
        summary.title = event.song.title
        summary.artist = event.song.artist
        summary.album = event.song.album
        summary.duration = event.song.duration
        summary.artworkIdentifier = event.song.artworkIdentifier

        switch event.kind {
        case .qualified:
            summary.playCount += 1
            if event.isAutomaticRecommendation {
                summary.automaticPlayCount = (summary.automaticPlayCount ?? 0) + 1
            }
            summary.lastPlayedAt = event.playedAt
        case .completed:
            summary.completionCount += 1
            if event.isAutomaticRecommendation {
                summary.automaticCompletionCount = (summary.automaticCompletionCount ?? 0) + 1
            }
            summary.earlySkips = []
            summary.lastCompletedAt = event.playedAt
        case .skipped:
            summary.skipCount += 1
            summary.lastSkippedAt = event.playedAt
            if let seconds = event.listenedSeconds, seconds >= 3, seconds < 15,
               event.song.duration <= 0 || seconds < event.song.duration * 0.5 {
                summary.earlySkips = Array((summary.recentEarlySkips(at: event.playedAt) + [event.playedAt]).suffix(3))
            }
        }

        items[index] = summary
        sortAndTrim()
        save()
    }

    func clearCurrentServerBehavior() {
        guard !activeServerURL.isEmpty else { return }
        items = []
        mutedUntil = [:]
        defaults.removeObject(forKey: muteKey)
        var behavior = persistedBehavior()
        behavior.entriesByServer.removeValue(forKey: activeServerURL)
        save(behavior)
    }

    @discardableResult
    func mergeAlternateAccount(from alternateKey: String, into primaryAccountKey: String) -> Int {
        let sourceKey = Self.normalizedServerURL(alternateKey)
        let targetKey = Self.normalizedServerURL(primaryAccountKey)
        guard !sourceKey.isEmpty, !targetKey.isEmpty, sourceKey != targetKey else { return 0 }

        var persisted = persistedBehavior()
        guard let sourceItems = persisted.entriesByServer[sourceKey], !sourceItems.isEmpty else {
            return 0
        }
        let targetItems = persisted.entriesByServer[targetKey] ?? []
        let merged = Self.mergeSummaries(primary: targetItems, incoming: sourceItems)
        persisted.entriesByServer[targetKey] = merged
        persisted.entriesByServer.removeValue(forKey: sourceKey)
        save(persisted)
        if activeServerURL == targetKey {
            items = merged
            sortAndTrim()
        }
        return sourceItems.count
    }

    @discardableResult
    func mergeAllOtherAccountsIntoActive() -> Int {
        guard !activeServerURL.isEmpty else { return 0 }
        var persisted = persistedBehavior()
        let otherKeys = persisted.entriesByServer.keys.filter { $0 != activeServerURL }
        guard !otherKeys.isEmpty else { return 0 }

        var merged = persisted.entriesByServer[activeServerURL] ?? []
        var recovered = 0
        for key in otherKeys {
            if let bucket = persisted.entriesByServer[key], !bucket.isEmpty {
                recovered += bucket.count
                merged = Self.mergeSummaries(primary: merged, incoming: bucket)
            }
            persisted.entriesByServer.removeValue(forKey: key)
        }
        persisted.entriesByServer[activeServerURL] = merged
        save(persisted)
        items = merged
        sortAndTrim()
        return recovered
    }

    /// Idempotent union-merge used when restoring from a NAS vault backup.
    /// Uses `max(...)` for counts so repeated syncs never inflate listening statistics.
    @discardableResult
    func importVaultSnapshot(
        items incoming: [PlaybackBehaviorSummary],
        snoozed incomingSnoozes: [String: Date],
        for serverURL: String,
        now: Date = Date()
    ) -> Int {
        let key = Self.normalizedServerURL(serverURL)
        guard !key.isEmpty else { return 0 }
        var changed = 0

        if !incoming.isEmpty {
            var persisted = persistedBehavior()
            let current = persisted.entriesByServer[key] ?? []
            var byID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })

            for item in incoming {
                if var existing = byID[item.id] {
                    var didChange = false
                    if item.playCount > existing.playCount { existing.playCount = item.playCount; didChange = true }
                    if item.completionCount > existing.completionCount { existing.completionCount = item.completionCount; didChange = true }
                    if item.skipCount > existing.skipCount { existing.skipCount = item.skipCount; didChange = true }
                    let mergedAutoPlay = max(existing.automaticPlayCount ?? 0, item.automaticPlayCount ?? 0)
                    if mergedAutoPlay > (existing.automaticPlayCount ?? 0) { existing.automaticPlayCount = mergedAutoPlay; didChange = true }
                    let mergedAutoComplete = max(existing.automaticCompletionCount ?? 0, item.automaticCompletionCount ?? 0)
                    if mergedAutoComplete > (existing.automaticCompletionCount ?? 0) { existing.automaticCompletionCount = mergedAutoComplete; didChange = true }

                    let maxPlayed = [existing.lastPlayedAt, item.lastPlayedAt].compactMap { $0 }.max()
                    if maxPlayed != existing.lastPlayedAt { existing.lastPlayedAt = maxPlayed; didChange = true }
                    let maxCompleted = [existing.lastCompletedAt, item.lastCompletedAt].compactMap { $0 }.max()
                    if maxCompleted != existing.lastCompletedAt { existing.lastCompletedAt = maxCompleted; didChange = true }
                    let maxSkipped = [existing.lastSkippedAt, item.lastSkippedAt].compactMap { $0 }.max()
                    if maxSkipped != existing.lastSkippedAt { existing.lastSkippedAt = maxSkipped; didChange = true }

                    let uniqueSkips = Array(Set((existing.earlySkips ?? []) + (item.earlySkips ?? []))).sorted().suffix(3)
                    let mergedSkips = Array(uniqueSkips)
                    if mergedSkips != (existing.earlySkips ?? []) && !mergedSkips.isEmpty {
                        existing.earlySkips = mergedSkips
                        didChange = true
                    }
                    if item.lastActivityAt > existing.lastActivityAt {
                        existing.title = item.title
                        existing.artist = item.artist
                        existing.album = item.album
                        if item.duration > 0 { existing.duration = item.duration }
                        if let art = item.artworkIdentifier { existing.artworkIdentifier = art }
                    }
                    if didChange {
                        byID[item.id] = existing
                        changed += 1
                    }
                } else {
                    byID[item.id] = item
                    changed += 1
                }
            }

            if changed > 0 {
                var merged = Array(byID.values).sorted {
                    if $0.lastActivityAt != $1.lastActivityAt { return $0.lastActivityAt > $1.lastActivityAt }
                    return $0.id < $1.id
                }
                if merged.count > Self.maximumStoredItems {
                    merged = Array(merged.prefix(Self.maximumStoredItems))
                }
                persisted.entriesByServer[key] = merged
                save(persisted)
                if activeServerURL == key {
                    items = merged
                }
            }
        }

        if !incomingSnoozes.isEmpty {
            let storageMuteKey = "radio.mutedUntil.v1." + key
            var currentSnoozes = (defaults.dictionary(forKey: storageMuteKey) as? [String: Date] ?? [:])
                .filter { $0.value > now }
            var snoozeChanged = false
            for (songID, expires) in incomingSnoozes where expires > now && !songID.isEmpty {
                if let existing = currentSnoozes[songID], existing >= expires { continue }
                currentSnoozes[songID] = expires
                snoozeChanged = true
                changed += 1
            }
            if snoozeChanged {
                defaults.set(currentSnoozes, forKey: storageMuteKey)
                if activeServerURL == key {
                    mutedUntil = currentSnoozes
                }
            }
        }

        return changed
    }

    private static func mergeSummaries(
        primary: [PlaybackBehaviorSummary],
        incoming: [PlaybackBehaviorSummary]
    ) -> [PlaybackBehaviorSummary] {
        var byID = Dictionary(uniqueKeysWithValues: primary.map { ($0.id, $0) })
        for item in incoming {
            if var existing = byID[item.id] {
                existing.playCount += item.playCount
                existing.completionCount += item.completionCount
                existing.skipCount += item.skipCount
                existing.earlySkips = Array(((existing.earlySkips ?? []) + (item.earlySkips ?? [])).sorted().suffix(3))
                existing.automaticPlayCount = (existing.automaticPlayCount ?? 0) + (item.automaticPlayCount ?? 0)
                existing.automaticCompletionCount = (existing.automaticCompletionCount ?? 0) + (item.automaticCompletionCount ?? 0)
                existing.lastPlayedAt = [existing.lastPlayedAt, item.lastPlayedAt].compactMap { $0 }.max()
                existing.lastCompletedAt = [existing.lastCompletedAt, item.lastCompletedAt].compactMap { $0 }.max()
                existing.lastSkippedAt = [existing.lastSkippedAt, item.lastSkippedAt].compactMap { $0 }.max()
                if item.lastActivityAt > existing.lastActivityAt {
                    existing.title = item.title
                    existing.artist = item.artist
                    existing.album = item.album
                    if item.duration > 0 { existing.duration = item.duration }
                    if let art = item.artworkIdentifier { existing.artworkIdentifier = art }
                }
                byID[item.id] = existing
            } else {
                byID[item.id] = item
            }
        }
        var combined = Array(byID.values)
        combined.sort {
            if $0.lastActivityAt != $1.lastActivityAt { return $0.lastActivityAt > $1.lastActivityAt }
            return $0.id < $1.id
        }
        if combined.count > maximumStoredItems {
            combined = Array(combined.prefix(maximumStoredItems))
        }
        return combined
    }

    private func sortAndTrim() {
        items.sort {
            if $0.lastActivityAt != $1.lastActivityAt {
                return $0.lastActivityAt > $1.lastActivityAt
            }
            return $0.id < $1.id
        }
        if items.count > Self.maximumStoredItems {
            items = Array(items.prefix(Self.maximumStoredItems))
        }
    }

    private func persistedBehavior() -> PersistedBehavior {
        guard let data = defaults.data(forKey: storageKey),
              let behavior = try? JSONDecoder().decode(
                  PersistedBehavior.self,
                  from: data
              ) else {
            return PersistedBehavior()
        }
        return behavior
    }

    private func save() {
        guard !activeServerURL.isEmpty else { return }
        var behavior = persistedBehavior()
        behavior.entriesByServer[activeServerURL] = items
        save(behavior)
    }

    private func save(_ behavior: PersistedBehavior) {
        guard let data = try? JSONEncoder().encode(behavior) else { return }
        defaults.set(data, forKey: storageKey)
    }

    private static func normalizedServerURL(_ value: String) -> String {
        LibraryIdentity.normalizedKey(value)
    }
}
