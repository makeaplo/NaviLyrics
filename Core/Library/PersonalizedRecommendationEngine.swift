import Foundation
import Observation

nonisolated enum RecommendationReason: Hashable, Sendable {
    case favoriteArtist(String)
    case favoriteAlbum(String)
    case familiarArtist(String)
    case revisitArtist(String)
    case timeOfDayArtist(ListeningTimeSlot, String)
    case discover

    var title: String {
        switch self {
        case let .favoriteArtist(artist):
            "因为你喜欢 \(artist)"
        case let .favoriteAlbum(album):
            "来自你喜欢的专辑《\(album)》"
        case let .familiarArtist(artist):
            "因为你常听 \(artist)"
        case let .revisitArtist(artist):
            "你有一段时间没听 \(artist)"
        case let .timeOfDayArtist(slot, artist):
            "你在\(slot.title)常听 \(artist)"
        case .discover:
            "为你发现"
        }
    }
}

nonisolated struct PersonalizedRecommendation: Hashable, Identifiable, Sendable {
    let song: SubsonicSong
    let reason: RecommendationReason
    let score: Double

    var id: String { song.id }
}

nonisolated struct PersonalizedRecommendationEngine {
    @concurrent
    static func recommendInBackground(
        songs: [SubsonicSong],
        behavior: [PlaybackBehaviorSummary],
        favorites: [SubsonicSong],
        timeOfDayProfile: TimeOfDayAffinityProfile? = nil,
        excludedSongIDs: Set<String> = [],
        radio: RadioContext? = nil,
        limit: Int = 8
    ) async throws -> [PersonalizedRecommendation] {
        try Task.checkCancellation()
        let recommendations = recommend(
            songs: songs,
            behavior: behavior,
            favorites: favorites,
            excludedSongIDs: excludedSongIDs,
            timeOfDayProfile: timeOfDayProfile,
            radio: radio,
            limit: limit
        )
        try Task.checkCancellation()
        return recommendations
    }

    static func recommend(
        songs: [SubsonicSong],
        behavior: [PlaybackBehaviorSummary],
        favorites: [SubsonicSong],
        excludedSongIDs: Set<String> = [],
        timeOfDayProfile: TimeOfDayAffinityProfile? = nil,
        radio: RadioContext? = nil,
        now: Date = Date(),
        limit: Int = 8
    ) -> [PersonalizedRecommendation] {
        guard limit > 0 else { return [] }

        let behaviorByID = Dictionary(
            uniqueKeysWithValues: behavior.map { ($0.id, $0) }
        )
        let artistSignals = makeArtistSignals(from: behavior)
        let albumSignals = makeAlbumSignals(from: behavior)
        let favoriteIDs = Set(favorites.map(\.id))
        let favoriteArtists = Set(
            favorites.map { artistKey($0.artist) }.filter { !$0.isEmpty }
        )
        let favoriteAlbums = Set(
            favorites.filter { !$0.album.isEmpty }.map { albumKey($0.artist, $0.album) }
        )

        guard radio != nil || !favoriteIDs.isEmpty
                || behavior.contains(where: \.hasPositiveSignal)
                || (timeOfDayProfile?.isEmpty == false) else {
            return []
        }

        let uniqueSongs = Dictionary(
            songs.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        ).values

        let scored = uniqueSongs.compactMap { song -> ScoredSong? in
            guard !excludedSongIDs.contains(song.id), song.id != radio?.seed?.id else { return nil }
            let summary = behaviorByID[song.id]
            if radio == nil, summary?.isCoolingDown(at: now) == true { return nil }
            var score = score(
                for: song,
                summary: summary,
                favoriteIDs: favoriteIDs,
                favoriteArtists: favoriteArtists,
                favoriteAlbums: favoriteAlbums,
                artistSignals: artistSignals,
                albumSignals: albumSignals,
                timeOfDayProfile: timeOfDayProfile,
                now: now
            )
            if let radio {
                score += radio.intentBonus(for: song)
            } else if score <= 0 { return nil }
            return ScoredSong(
                song: song,
                score: score,
                reason: reason(
                    for: song,
                    summary: summary,
                    favoriteArtists: favoriteArtists,
                    favoriteAlbums: favoriteAlbums,
                    artistSignals: artistSignals,
                    timeOfDayProfile: timeOfDayProfile,
                    now: now
                )
            )
        }
        .sorted { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            return lhs.song.id < rhs.song.id
        }

        if let radio {
            return radio.sequence(
                scored,
                behavior: behaviorByID,
                favoriteIDs: favoriteIDs,
                timeOfDayProfile: timeOfDayProfile,
                now: now,
                limit: limit
            )
        }

        let preferred = scored.filter { item in
            guard let summary = behaviorByID[item.song.id],
                  let lastPlayedAt = summary.lastPlayedAt else {
                return true
            }
            return now.timeIntervalSince(lastPlayedAt) >= 7 * 86_400
        }
        let unseen = preferred.filter { item in
            guard let summary = behaviorByID[item.song.id] else {
                return true
            }
            return !summary.hasPositiveSignal
        }
        // Keep the discovery-first ordering, but a single unseen song must not
        // shrink an otherwise useful shelf to one item.
        let pool = preferred.isEmpty ? scored : unseen + preferred.filter {
            behaviorByID[$0.song.id]?.hasPositiveSignal == true
        }

        var selected: [PersonalizedRecommendation] = []
        var artistCounts: [String: Int] = [:]
        for item in pool {
            let artist = item.song.artist.lowercased()
            if !artist.isEmpty, artistCounts[artist, default: 0] >= 2 {
                continue
            }
            selected.append(
                PersonalizedRecommendation(
                    song: item.song,
                    reason: item.reason,
                    score: item.score
                )
            )
            if !artist.isEmpty {
                artistCounts[artist, default: 0] += 1
            }
            if selected.count == limit {
                break
            }
        }

        return selected
    }

    private static func score(
        for song: SubsonicSong,
        summary: PlaybackBehaviorSummary?,
        favoriteIDs: Set<String>,
        favoriteArtists: Set<String>,
        favoriteAlbums: Set<String>,
        artistSignals: [String: ArtistSignal],
        albumSignals: [String: AlbumSignal],
        timeOfDayProfile: TimeOfDayAffinityProfile?,
        now: Date
    ) -> Double {
        var score = 8.0

        // The artist, album and song can describe a single favorite action.
        let songArtistKey = artistKey(song.artist)
        if favoriteIDs.contains(song.id) {
            score += 35
        } else if favoriteAlbums.contains(albumKey(song.artist, song.album)) {
            score += 24
        } else if !songArtistKey.isEmpty, favoriteArtists.contains(songArtistKey) {
            score += 20
        }
        if let profile = timeOfDayProfile {
            if let artistAffinity = artistAffinity(for: song.artist, in: profile), artistAffinity > 0 {
                score += artistAffinity * 20
            }
            if let songAffinity = profile.songAffinities[song.id], songAffinity > 0 {
                score += songAffinity * 12
            }
        }

        if let signal = artistSignals[songArtistKey] {
            score += min(Double(signal.playCount) * 3, 12)
            score += min(Double(signal.completionCount) * 3, 12)
            score += revisitBonus(for: signal.lastPlayedAt, now: now)
        }
        if let signal = albumSignals[albumKey(song.artist, song.album)] {
            score += min(Double(signal.playCount), 4)
            score += min(Double(signal.completionCount) * 2, 6)
        }

        if let summary {
            score += min(summary.playWeight * 4, 20)
            score += min(summary.completionWeight * 7, 21)
            // One interrupted listen is weak evidence. Repeated recent skips
            // count more, and a later completed listen clears the penalty.
            let skips = summary.recentEarlySkips(at: now)
            if let skipped = skips.max() {
                let days = max(0, now.timeIntervalSince(skipped) / 86_400)
                score -= (skips.count >= 2 ? 36.0 : 8.0) * max(0, 1 - days / 14)
            }

            if let lastPlayedAt = summary.lastPlayedAt {
                let daysSincePlay = max(
                    now.timeIntervalSince(lastPlayedAt) / 86_400,
                    0
                )
                if daysSincePlay < 7 {
                    score -= 24
                } else {
                    score += min(daysSincePlay, 28)
                }
            } else if summary.hasPositiveSignal {
                score += 10
            }
        } else {
            score += 14
        }

        return score
    }

    private static func reason(
        for song: SubsonicSong,
        summary: PlaybackBehaviorSummary?,
        favoriteArtists: Set<String>,
        favoriteAlbums: Set<String>,
        artistSignals: [String: ArtistSignal],
        timeOfDayProfile: TimeOfDayAffinityProfile?,
        now: Date
    ) -> RecommendationReason {
        let songArtistKey = artistKey(song.artist)
        if let profile = timeOfDayProfile,
           !song.artist.isEmpty,
           (artistAffinity(for: song.artist, in: profile) ?? 0) >= 0.45 {
            return .timeOfDayArtist(profile.slot, song.artist)
        }
        if !songArtistKey.isEmpty, favoriteArtists.contains(songArtistKey) {
            return .favoriteArtist(song.artist)
        }
        if favoriteAlbums.contains(albumKey(song.artist, song.album)) {
            return .favoriteAlbum(song.album)
        }
        if let signal = artistSignals[songArtistKey],
           signal.playCount > 0 {
            let daysSincePlay = signal.lastPlayedAt.map {
                now.timeIntervalSince($0) / 86_400
            } ?? 0
            if daysSincePlay >= 21 {
                return .revisitArtist(song.artist)
            }
            return .familiarArtist(song.artist)
        }
        if let summary, let lastPlayedAt = summary.lastPlayedAt {
            let daysSincePlay = now.timeIntervalSince(lastPlayedAt) / 86_400
            if daysSincePlay >= 21 {
                return .revisitArtist(song.artist)
            }
            if summary.hasPositiveSignal {
                return .familiarArtist(song.artist)
            }
        }
        return .discover
    }

    private static func artistKey(_ artist: String) -> String {
        artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func artistAffinity(
        for artist: String,
        in profile: TimeOfDayAffinityProfile
    ) -> Double? {
        if let direct = profile.artistAffinities[artist] {
            return direct
        }
        let target = artistKey(artist)
        guard !target.isEmpty else { return nil }
        return profile.artistAffinities.first { artistKey($0.key) == target }?.value
    }

    private static func makeArtistSignals(
        from behavior: [PlaybackBehaviorSummary]
    ) -> [String: ArtistSignal] {
        var signals: [String: ArtistSignal] = [:]
        for summary in behavior {
            let key = artistKey(summary.artist)
            guard !key.isEmpty else { continue }
            signals[key, default: ArtistSignal()].merge(summary)
        }
        return signals
    }

    private static func albumKey(_ artist: String, _ album: String) -> String {
        artist.lowercased() + "\u{1f}" + album.lowercased()
    }

    private static func makeAlbumSignals(
        from behavior: [PlaybackBehaviorSummary]
    ) -> [String: AlbumSignal] {
        var signals: [String: AlbumSignal] = [:]
        for summary in behavior where !summary.album.isEmpty {
            signals[albumKey(summary.artist, summary.album), default: AlbumSignal()].merge(summary)
        }
        return signals
    }

    private static func revisitBonus(
        for lastPlayedAt: Date?,
        now: Date
    ) -> Double {
        guard let lastPlayedAt else { return 0 }
        let daysSincePlay = max(
            now.timeIntervalSince(lastPlayedAt) / 86_400,
            0
        )
        return daysSincePlay >= 7 ? min(daysSincePlay, 21) : -12
    }
}

nonisolated struct ScoredSong {
    let song: SubsonicSong
    let score: Double
    let reason: RecommendationReason
}

private nonisolated struct ArtistSignal {
    var playCount = 0.0
    var completionCount = 0.0
    var lastPlayedAt: Date?

    mutating func merge(_ summary: PlaybackBehaviorSummary) {
        playCount += summary.playWeight
        completionCount += summary.completionWeight
        if let date = summary.lastPlayedAt,
           date > (lastPlayedAt ?? .distantPast) {
            lastPlayedAt = date
        }
    }
}

private nonisolated struct AlbumSignal {
    var playCount = 0.0
    var completionCount = 0.0

    mutating func merge(_ summary: PlaybackBehaviorSummary) {
        playCount += summary.playWeight
        completionCount += summary.completionWeight
    }
}

@MainActor
@Observable
final class PersonalizedRecommendationCache {
    static let maximumAge: TimeInterval = 6 * 60 * 60
    private struct PersistedCache: Codable {
        var snapshotsByServer: [String: PersistedSnapshot] = [:]
    }

    private struct PersistedSnapshot: Codable {
        let librarySignature: String
        let signalSignature: String
        let recommendations: [PersistedRecommendation]
        let updatedAt: Date
    }

    private struct PersistedRecommendation: Codable {
        let song: PersistedSong
        let reason: PersistedReason
        let score: Double

        init(_ recommendation: PersonalizedRecommendation) {
            song = PersistedSong(recommendation.song)
            reason = PersistedReason(recommendation.reason)
            score = recommendation.score
        }

        func makeRecommendation() -> PersonalizedRecommendation? {
            guard let reason = reason.makeReason() else { return nil }
            return PersonalizedRecommendation(
                song: song.makeSong(),
                reason: reason,
                score: score
            )
        }
    }

    private struct PersistedSong: Codable {
        let value: SubsonicSong
        init(_ song: SubsonicSong) { value = song }
        func makeSong() -> SubsonicSong { value }

        // Retain the flat on-disk layout used by older snapshots.
        init(from decoder: Decoder) throws { value = try SubsonicSong(from: decoder) }
        func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
    }

    private struct PersistedReason: Codable {
        enum Kind: String, Codable {
            case favoriteArtist
            case favoriteAlbum
            case familiarArtist
            case revisitArtist
            case timeOfDayArtist
            case discover
        }

        let kind: Kind
        let value: String?
        let slotRawValue: String?

        init(_ reason: RecommendationReason) {
            switch reason {
            case let .favoriteArtist(artist):
                kind = .favoriteArtist
                value = artist
                slotRawValue = nil
            case let .favoriteAlbum(album):
                kind = .favoriteAlbum
                value = album
                slotRawValue = nil
            case let .familiarArtist(artist):
                kind = .familiarArtist
                value = artist
                slotRawValue = nil
            case let .revisitArtist(artist):
                kind = .revisitArtist
                value = artist
                slotRawValue = nil
            case let .timeOfDayArtist(slot, artist):
                kind = .timeOfDayArtist
                value = artist
                slotRawValue = slot.rawValue
            case .discover:
                kind = .discover
                value = nil
                slotRawValue = nil
            }
        }

        func makeReason() -> RecommendationReason? {
            switch kind {
            case .favoriteArtist:
                guard let value else { return nil }
                return .favoriteArtist(value)
            case .favoriteAlbum:
                guard let value else { return nil }
                return .favoriteAlbum(value)
            case .familiarArtist:
                guard let value else { return nil }
                return .familiarArtist(value)
            case .revisitArtist:
                guard let value else { return nil }
                return .revisitArtist(value)
            case .timeOfDayArtist:
                guard let value,
                      let slotRawValue,
                      let slot = ListeningTimeSlot(rawValue: slotRawValue) else {
                    return nil
                }
                return .timeOfDayArtist(slot, value)
            case .discover:
                return .discover
            }
        }
    }

    private let defaults: UserDefaults
    private let storageKey = "personalizedRecommendationCache.v1"

    private(set) var activeServerURL = ""
    private(set) var clearRevision = 0
    private(set) var hasCachedRecommendations = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func activate(serverURL: String) {
        let normalizedURL = Self.normalizedServerURL(serverURL)
        guard activeServerURL != normalizedURL else { return }
        activeServerURL = normalizedURL
        hasCachedRecommendations = persistedCache().snapshotsByServer[normalizedURL] != nil
    }

    func deactivate() {
        activeServerURL = ""
        hasCachedRecommendations = false
    }

    func cachedRecommendations(
        librarySignature: String,
        signalSignature: String,
        now: Date = Date()
    ) -> [PersonalizedRecommendation]? {
        guard !activeServerURL.isEmpty,
              let snapshot = persistedCache()
                .snapshotsByServer[activeServerURL],
              snapshot.librarySignature == librarySignature,
              snapshot.signalSignature == signalSignature,
              now.timeIntervalSince(snapshot.updatedAt) >= 0,
              now.timeIntervalSince(snapshot.updatedAt) < Self.maximumAge else {
            return nil
        }

        return snapshot.recommendations.compactMap {
            $0.makeRecommendation()
        }
    }

    func save(
        _ recommendations: [PersonalizedRecommendation],
        librarySignature: String,
        signalSignature: String,
        now: Date = Date()
    ) {
        guard !activeServerURL.isEmpty else { return }

        var cache = persistedCache()
        cache.snapshotsByServer[activeServerURL] = PersistedSnapshot(
            librarySignature: librarySignature,
            signalSignature: signalSignature,
            recommendations: recommendations.map(PersistedRecommendation.init),
            updatedAt: now
        )
        save(cache)
        hasCachedRecommendations = true
    }

    func clearCurrentAccount() {
        guard !activeServerURL.isEmpty else { return }
        var cache = persistedCache()
        cache.snapshotsByServer.removeValue(forKey: activeServerURL)
        clearRevision &+= 1
        save(cache)
        hasCachedRecommendations = false
    }

    private func persistedCache() -> PersistedCache {
        guard let data = defaults.data(forKey: storageKey),
              let cache = try? JSONDecoder().decode(
                PersistedCache.self,
                from: data
              ) else {
            return PersistedCache()
        }
        return cache
    }

    private func save(_ cache: PersistedCache) {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        defaults.set(data, forKey: storageKey)
    }

    private static func normalizedServerURL(_ value: String) -> String {
        LibraryIdentity.normalizedKey(value)
    }
}
