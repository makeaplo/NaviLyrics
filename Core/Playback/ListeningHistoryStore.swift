import Foundation
import Observation

struct ListeningHistoryItem: Codable, Hashable, Identifiable {
    let id: String
    var title: String
    var artist: String
    var album: String
    var duration: TimeInterval
    var artworkIdentifier: String?
    var lastPlayedAt: Date
    var playCount: Int
    // Older history records did not include audio metadata.
    var suffix: String?
    var bitRate: Int?

    init(
        id: String,
        title: String,
        artist: String,
        album: String,
        duration: TimeInterval,
        artworkIdentifier: String?,
        lastPlayedAt: Date,
        playCount: Int = 1,
        suffix: String? = nil,
        bitRate: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration.isFinite ? max(duration, 0) : 0
        self.artworkIdentifier = artworkIdentifier
        self.lastPlayedAt = lastPlayedAt
        self.playCount = max(playCount, 1)
        self.suffix = suffix
        self.bitRate = bitRate
    }
}

enum PlaybackEventKind: String, Codable, Hashable, Sendable {
    case qualified
    case completed
    case skipped
}

struct PlaybackHistoryEvent: Identifiable {
    let id = UUID()
    let song: NowPlayingSong
    let playedAt: Date
    let kind: PlaybackEventKind
    let listenedSeconds: TimeInterval?
    let isAutomaticRecommendation: Bool

    init(
        song: NowPlayingSong,
        playedAt: Date,
        kind: PlaybackEventKind = .qualified,
        listenedSeconds: TimeInterval? = nil,
        isAutomaticRecommendation: Bool = false
    ) {
        self.song = song
        self.playedAt = playedAt
        self.kind = kind
        self.listenedSeconds = listenedSeconds
        self.isAutomaticRecommendation = isAutomaticRecommendation
    }
}

@MainActor
@Observable
final class ListeningHistoryStore {
    static let maximumStoredItems = 2_000

    private struct PersistedHistory: Codable {
        var entriesByServer: [String: [ListeningHistoryItem]] = [:]
    }

    private let defaults: UserDefaults
    private let storageKey = "listeningHistory.v1"

    private(set) var activeServerURL = ""
    private(set) var items: [ListeningHistoryItem] = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func activate(serverURL: String) {
        let normalizedURL = Self.normalizedServerURL(serverURL)
        guard activeServerURL != normalizedURL else { return }

        activeServerURL = normalizedURL
        guard !normalizedURL.isEmpty else {
            items = []
            return
        }
        items = persistedHistory().entriesByServer[normalizedURL] ?? []
    }

    func deactivate() {
        activeServerURL = ""
        items = []
    }

    func record(_ event: PlaybackHistoryEvent, for serverURL: String) {
        activate(serverURL: serverURL)
        guard !activeServerURL.isEmpty,
              event.kind == .qualified else {
            return
        }

        let song = event.song
        if let index = items.firstIndex(where: { $0.id == song.id }) {
            var item = items[index]
            item.title = song.title
            item.artist = song.artist
            item.album = song.album
            item.duration = song.duration
            item.artworkIdentifier = song.artworkIdentifier ?? item.artworkIdentifier
            item.suffix = song.suffix ?? item.suffix
            item.bitRate = song.bitRate ?? item.bitRate
            item.lastPlayedAt = event.playedAt
            item.playCount += 1
            items[index] = item
        } else {
            items.append(
                ListeningHistoryItem(
                    id: song.id,
                    title: song.title,
                    artist: song.artist,
                    album: song.album,
                    duration: song.duration,
                    artworkIdentifier: song.artworkIdentifier,
                    lastPlayedAt: event.playedAt,
                    suffix: song.suffix,
                    bitRate: song.bitRate
                )
            )
        }

        items.sort { $0.lastPlayedAt > $1.lastPlayedAt }
        if items.count > Self.maximumStoredItems {
            items = Array(items.prefix(Self.maximumStoredItems))
        }
        save()
    }

    func recentItems(limit: Int = 6) -> [ListeningHistoryItem] {
        Array(
            items
                .sorted { $0.lastPlayedAt > $1.lastPlayedAt }
                .prefix(max(limit, 0))
        )
    }

    func mostPlayedItems(limit: Int = 6) -> [ListeningHistoryItem] {
        Array(
            items
                .sorted {
                    if $0.playCount != $1.playCount {
                        return $0.playCount > $1.playCount
                    }
                    return $0.lastPlayedAt > $1.lastPlayedAt
                }
                .prefix(max(limit, 0))
        )
    }

    func clearCurrentServerHistory() {
        guard !activeServerURL.isEmpty else { return }
        items = []
        var history = persistedHistory()
        history.entriesByServer.removeValue(forKey: activeServerURL)
        save(history)
    }

    var otherStoredAccountsItemCount: Int {
        guard !activeServerURL.isEmpty else { return 0 }
        let persisted = persistedHistory()
        return persisted.entriesByServer
            .filter { $0.key != activeServerURL }
            .values
            .reduce(0) { $0 + $1.count }
    }

    /// Merges history entries stored under an alternate server key (e.g. home LAN IP vs Tailscale IP)
    /// into `primaryAccountKey`, summing play counts and keeping the latest metadata/timestamp.
    @discardableResult
    func mergeAlternateAccount(from alternateKey: String, into primaryAccountKey: String) -> Int {
        let sourceKey = Self.normalizedServerURL(alternateKey)
        let targetKey = Self.normalizedServerURL(primaryAccountKey)
        guard !sourceKey.isEmpty, !targetKey.isEmpty, sourceKey != targetKey else { return 0 }

        var persisted = persistedHistory()
        guard let sourceItems = persisted.entriesByServer[sourceKey], !sourceItems.isEmpty else {
            return 0
        }
        let targetItems = persisted.entriesByServer[targetKey] ?? []
        let merged = Self.mergeEntries(primary: targetItems, incoming: sourceItems)
        persisted.entriesByServer[targetKey] = merged
        persisted.entriesByServer.removeValue(forKey: sourceKey)
        save(persisted)
        if activeServerURL == targetKey {
            items = merged
        }
        return sourceItems.count
    }

    /// Merges all other on-device account buckets into `activeServerURL` (useful after changing
    /// between LAN IP, Tailscale IP, or domain for the same personal Navidrome server).
    @discardableResult
    func mergeAllOtherAccountsIntoActive() -> Int {
        guard !activeServerURL.isEmpty else { return 0 }
        var persisted = persistedHistory()
        let otherKeys = persisted.entriesByServer.keys.filter { $0 != activeServerURL }
        guard !otherKeys.isEmpty else { return 0 }

        var merged = persisted.entriesByServer[activeServerURL] ?? []
        var recoveredCount = 0
        for key in otherKeys {
            if let bucket = persisted.entriesByServer[key], !bucket.isEmpty {
                recoveredCount += bucket.count
                merged = Self.mergeEntries(primary: merged, incoming: bucket)
            }
            persisted.entriesByServer.removeValue(forKey: key)
        }
        persisted.entriesByServer[activeServerURL] = merged
        save(persisted)
        items = merged
        return recoveredCount
    }

    /// Idempotent union-merge used when restoring from a NAS vault backup.
    /// Uses `max(playCount)` so re-importing the same snapshot never inflates counts.
    @discardableResult
    func importVaultItems(_ incoming: [ListeningHistoryItem], for serverURL: String) -> Int {
        let key = Self.normalizedServerURL(serverURL)
        guard !key.isEmpty, !incoming.isEmpty else { return 0 }
        var persisted = persistedHistory()
        let current = persisted.entriesByServer[key] ?? []
        var byID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        var changed = 0

        for item in incoming {
            if var existing = byID[item.id] {
                var didChange = false
                if item.playCount > existing.playCount {
                    existing.playCount = item.playCount
                    didChange = true
                }
                if item.lastPlayedAt > existing.lastPlayedAt {
                    existing.lastPlayedAt = item.lastPlayedAt
                    existing.title = item.title
                    existing.artist = item.artist
                    existing.album = item.album
                    if item.duration > 0 { existing.duration = item.duration }
                    if let art = item.artworkIdentifier { existing.artworkIdentifier = art }
                    if let suffix = item.suffix { existing.suffix = suffix }
                    if let bitRate = item.bitRate { existing.bitRate = bitRate }
                    didChange = true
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
        guard changed > 0 else { return 0 }
        var merged = Array(byID.values).sorted { $0.lastPlayedAt > $1.lastPlayedAt }
        if merged.count > Self.maximumStoredItems {
            merged = Array(merged.prefix(Self.maximumStoredItems))
        }
        persisted.entriesByServer[key] = merged
        save(persisted)
        if activeServerURL == key {
            items = merged
        }
        return changed
    }

    private static func mergeEntries(
        primary: [ListeningHistoryItem],
        incoming: [ListeningHistoryItem]
    ) -> [ListeningHistoryItem] {
        var byID = Dictionary(uniqueKeysWithValues: primary.map { ($0.id, $0) })
        for item in incoming {
            if var existing = byID[item.id] {
                existing.playCount += item.playCount
                let newer = item.lastPlayedAt > existing.lastPlayedAt
                if newer || existing.suffix == nil { existing.suffix = item.suffix ?? existing.suffix }
                if newer || existing.bitRate == nil { existing.bitRate = item.bitRate ?? existing.bitRate }
                if newer {
                    existing.lastPlayedAt = item.lastPlayedAt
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
        combined.sort { $0.lastPlayedAt > $1.lastPlayedAt }
        if combined.count > maximumStoredItems {
            combined = Array(combined.prefix(maximumStoredItems))
        }
        return combined
    }

    private func persistedHistory() -> PersistedHistory {
        guard let data = defaults.data(forKey: storageKey),
              let history = try? JSONDecoder().decode(
                PersistedHistory.self,
                from: data
              ) else {
            return PersistedHistory()
        }
        return history
    }

    private func save() {
        guard !activeServerURL.isEmpty else { return }
        var history = persistedHistory()
        history.entriesByServer[activeServerURL] = items
        save(history)
    }

    private func save(_ history: PersistedHistory) {
        guard let data = try? JSONEncoder().encode(history) else { return }
        defaults.set(data, forKey: storageKey)
    }

    private static func normalizedServerURL(_ value: String) -> String {
        LibraryIdentity.normalizedKey(value)
    }
}
