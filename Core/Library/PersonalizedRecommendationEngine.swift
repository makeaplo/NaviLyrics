import Foundation
import Observation

nonisolated enum RecommendationReason: Hashable, Sendable {
    case favoriteArtist(String)
    case favoriteAlbum(String)
    case familiarArtist(String)
    case revisitArtist(String)
    case timeOfDayArtist(ListeningTimeSlot, String)
    case acousticMatch(String)
    case acousticDiscovery(String)
    case highCompletion
    case timeOfDayMood(ListeningTimeSlot)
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
        case let .acousticMatch(anchorTitle):
            "与《\(anchorTitle)》听感接近"
        case let .acousticDiscovery(anchorTitle):
            "和《\(anchorTitle)》同频发现"
        case .highCompletion:
            "你常整首听完"
        case let .timeOfDayMood(slot):
            "契合\(slot.title)氛围"
        case .discover:
            "为你发现"
        }
    }

    var shortTag: String {
        switch self {
        case .favoriteArtist:
            "挚爱歌手"
        case .favoriteAlbum:
            "收藏专辑"
        case .familiarArtist:
            "经常收听"
        case .revisitArtist:
            "久违重逢"
        case let .timeOfDayArtist(slot, _):
            "\(slot.title)常听"
        case .acousticMatch:
            "相似推荐"
        case .acousticDiscovery:
            "同频发现"
        case .highCompletion:
            "常整首听完"
        case let .timeOfDayMood(slot):
            "\(slot.title)氛围"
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
    static let forYouVersion = "for-you-v2"

    @concurrent
    static func recommendInBackground(
        songs: [SubsonicSong],
        behavior: [PlaybackBehaviorSummary],
        favorites: [SubsonicSong],
        timeOfDayProfile: TimeOfDayAffinityProfile? = nil,
        excludedSongIDs: Set<String> = [],
        radio: RadioContext? = nil,
        museSnapshot: MuseFeatureSnapshot? = nil,
        recentAnchorSongs: [NowPlayingSong] = [],
        refreshSalt: UInt64 = 0,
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
            museSnapshot: museSnapshot,
            recentAnchorSongs: recentAnchorSongs,
            refreshSalt: refreshSalt,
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
        museSnapshot: MuseFeatureSnapshot? = nil,
        recentAnchorSongs: [NowPlayingSong] = [],
        refreshSalt: UInt64 = 0,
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
        let favoritePrimaryArtists = Set(
            favorites.map { RadioContext.primaryArtistKey($0.artist) }.filter { !$0.isEmpty }
        )
        let favoriteAlbums = Set(
            favorites.filter { !$0.album.isEmpty }.map { albumKey($0.artist, $0.album) }
        )

        guard radio != nil || !favoriteIDs.isEmpty
                || behavior.contains(where: \.hasPositiveSignal)
                || (timeOfDayProfile?.isEmpty == false)
                || (!recentAnchorSongs.isEmpty && museSnapshot != nil) else {
            return []
        }

        let uniqueSongsByID = Dictionary(
            songs.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let uniqueSongs = Array(uniqueSongsByID.values)

        if let radio {
            let scored = uniqueSongs.compactMap { song -> ScoredSong? in
                guard !excludedSongIDs.contains(song.id), song.id != radio.seed?.id else { return nil }
                let summary = behaviorByID[song.id]
                var total = score(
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
                total += radio.intentBonus(for: song)
                return ScoredSong(
                    song: song,
                    score: total,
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
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.song.id < rhs.song.id
            }

            return radio.sequence(
                scored,
                behavior: behaviorByID,
                favoriteIDs: favoriteIDs,
                timeOfDayProfile: timeOfDayProfile,
                now: now,
                limit: limit
            )
        }

        // For You shelf: multi-signal fusion (completion quality + time-of-day + multi-anchor AudioMuse acoustics).
        let currentSlot = timeOfDayProfile?.slot ?? ListeningTimeSlot.current(date: now)
        let anchors: [ForYouAnchor] = museSnapshot.map { snapshot in
            selectForYouAnchors(
                snapshot: snapshot,
                uniqueSongsByID: uniqueSongsByID,
                favorites: favorites,
                behavior: behavior,
                recentAnchorSongs: recentAnchorSongs,
                timeOfDayProfile: timeOfDayProfile,
                refreshSalt: refreshSalt,
                now: now
            )
        } ?? []

        // First pass: collect eligible candidates and raw acoustic similarity to best anchor.
        struct RawCandidate {
            let song: SubsonicSong
            let summary: PlaybackBehaviorSummary?
            let baseScore: Double
            let bestAnchor: ForYouAnchor?
            let rawSim: Double?
            let anchorCoherence: Double
            let circadianFit: Double?
        }

        var rawCandidates: [RawCandidate] = []
        rawCandidates.reserveCapacity(uniqueSongs.count)

        for song in uniqueSongs {
            guard !excludedSongIDs.contains(song.id) else { continue }
            let summary = behaviorByID[song.id]
            if summary?.isCoolingDown(at: now) == true { continue }

            let baseScore = score(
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

            var bestAnchor: ForYouAnchor?
            var bestSim: Double?
            var coherence = 0.0
            var circadianFit: Double?

            if let snapshot = museSnapshot, let feature = snapshot.trustedFeature(for: song) {
                circadianFit = circadianAcousticFit(feature: feature, slot: currentSlot)
                let candidateRecKey = RadioContext.recordingKey(song)
                for anchor in anchors {
                    guard anchor.id != song.id, anchor.recordingKey != candidateRecKey else { continue }
                    guard let sim = snapshot.cosineSimilarity(from: anchor.feature, to: feature) else { continue }
                    if bestSim == nil || sim > bestSim! {
                        bestSim = sim
                        bestAnchor = anchor
                    }
                }
                if let bestAnchor {
                    coherence = tempoEnergyCoherence(from: bestAnchor.feature, to: feature)
                }
            }

            rawCandidates.append(
                RawCandidate(
                    song: song,
                    summary: summary,
                    baseScore: baseScore,
                    bestAnchor: bestAnchor,
                    rawSim: bestSim,
                    anchorCoherence: coherence,
                    circadianFit: circadianFit
                )
            )
        }

        let normalizedAcoustic = RadioContext.normalizedSimilarity(rawCandidates.map(\.rawSim))
        let hasAcousticSignals = museSnapshot != nil && !anchors.isEmpty

        struct RankedCandidate {
            let song: SubsonicSong
            let summary: PlaybackBehaviorSummary?
            let totalScore: Double
            let discoveryScore: Double
            let bestAnchor: ForYouAnchor?
            let acousticNorm: Double
            let circadianFit: Double
            let defaultReason: RecommendationReason
            let isUnseen: Bool
            let isPreferredAge: Bool
            let isRevisitCandidate: Bool
            let isCrossArtistDiscovery: Bool
        }

        let strongKnownPrimaryArtists = Set(
            behavior.compactMap { item -> String? in
                guard item.playWeight >= 1.5 || item.completionWeight >= 1.0 else { return nil }
                let key = RadioContext.primaryArtistKey(item.artist)
                return key.isEmpty ? nil : key
            }
        )

        var ranked: [RankedCandidate] = []
        ranked.reserveCapacity(rawCandidates.count)

        for (index, item) in rawCandidates.enumerated() {
            let acousticNorm = item.rawSim != nil ? normalizedAcoustic[index] : 0.0
            let acousticBonus = item.rawSim != nil
                ? (acousticNorm * 32.0 + item.anchorCoherence * 8.0)
                : 0.0
            let circadianScore = (item.circadianFit ?? 0.0) * (currentSlot == .lateNight ? 8.0 : 6.0)
            let jitter: Double = refreshSalt == 0
                ? 0.0
                : (stableUnitHash(item.song.id, salt: refreshSalt ^ 0x517CC1B727220A95) - 0.5) * 14.0
            let totalScore = item.baseScore + acousticBonus + circadianScore + jitter
            if totalScore <= 0 && !hasAcousticSignals { continue }

            let isPreferredAge: Bool = {
                guard let lastPlayedAt = item.summary?.lastPlayedAt else { return true }
                return now.timeIntervalSince(lastPlayedAt) >= 7 * 86_400
            }()
            let isUnseen = item.summary?.hasPositiveSignal != true
            let isRevisitCandidate: Bool = {
                if let summary = item.summary,
                   summary.hasPositiveSignal,
                   let lastPlayedAt = summary.lastPlayedAt,
                   now.timeIntervalSince(lastPlayedAt) >= 14 * 86_400 {
                    return true
                }
                return isUnseen && favoriteAlbums.contains(albumKey(item.song.artist, item.song.album))
            }()

            let candidatePrimary = RadioContext.primaryArtistKey(item.song.artist)
            let isCrossArtistDiscovery: Bool = {
                guard hasAcousticSignals,
                      isUnseen,
                      !favoriteIDs.contains(item.song.id),
                      let anchor = item.bestAnchor,
                      item.rawSim != nil,
                      acousticNorm >= 0.62 else {
                    return false
                }
                if !candidatePrimary.isEmpty {
                    if favoritePrimaryArtists.contains(candidatePrimary)
                        || strongKnownPrimaryArtists.contains(candidatePrimary)
                        || RadioContext.artistsOverlap(item.song.artist, anchor.artist) {
                        return false
                    }
                }
                return true
            }()

            let discoveryJitter = refreshSalt == 0
                ? 0.0
                : (stableUnitHash(item.song.id, salt: refreshSalt ^ 0x9E3779B97F4A7C15) - 0.5) * 0.14
            let discoveryScore = acousticNorm * 0.72
                + item.anchorCoherence * 0.16
                + (item.circadianFit ?? 0.5) * 0.12
                + discoveryJitter

            let resolvedReason = forYouReason(
                for: item.song,
                summary: item.summary,
                favoriteArtists: favoriteArtists,
                favoriteAlbums: favoriteAlbums,
                artistSignals: artistSignals,
                timeOfDayProfile: timeOfDayProfile,
                currentSlot: currentSlot,
                bestAnchor: item.bestAnchor,
                acousticNorm: acousticNorm,
                circadianFit: item.circadianFit ?? 0,
                hasAcousticSignals: hasAcousticSignals,
                now: now
            )

            ranked.append(
                RankedCandidate(
                    song: item.song,
                    summary: item.summary,
                    totalScore: totalScore,
                    discoveryScore: discoveryScore,
                    bestAnchor: item.bestAnchor,
                    acousticNorm: acousticNorm,
                    circadianFit: item.circadianFit ?? 0,
                    defaultReason: resolvedReason,
                    isUnseen: isUnseen,
                    isPreferredAge: isPreferredAge,
                    isRevisitCandidate: isRevisitCandidate,
                    isCrossArtistDiscovery: isCrossArtistDiscovery
                )
            )
        }

        ranked.sort { lhs, rhs in
            if lhs.totalScore != rhs.totalScore { return lhs.totalScore > rhs.totalScore }
            return lhs.song.id < rhs.song.id
        }

        let preferred = ranked.filter(\.isPreferredAge)
        let activePool = preferred.isEmpty ? ranked : preferred
        let distinctRecordingKeys = Set(activePool.map { RadioContext.recordingKey($0.song) }).count
        let shouldDedupeRecordingKeys = distinctRecordingKeys >= 2

        var selected: [PersonalizedRecommendation] = []
        var usedSongIDs = Set<String>()
        var usedRecordingKeys = Set<String>()
        var artistCounts: [String: Int] = [:]

        func tryAppend(_ item: RankedCandidate, reason: RecommendationReason? = nil, maxPerArtist: Int) -> Bool {
            guard selected.count < limit else { return false }
            guard !usedSongIDs.contains(item.song.id) else { return false }
            let artist = RadioContext.primaryArtistKey(item.song.artist)
            if !artist.isEmpty, artistCounts[artist, default: 0] >= maxPerArtist {
                return false
            }
            let recKey = RadioContext.recordingKey(item.song)
            if shouldDedupeRecordingKeys, usedRecordingKeys.contains(recKey) {
                return false
            }
            usedSongIDs.insert(item.song.id)
            usedRecordingKeys.insert(recKey)
            if !artist.isEmpty {
                artistCounts[artist, default: 0] += 1
            }
            selected.append(
                PersonalizedRecommendation(
                    song: item.song,
                    reason: reason ?? item.defaultReason,
                    score: item.totalScore
                )
            )
            return true
        }

        if hasAcousticSignals, limit >= 4 {
            // Structured 8-card composition:
            // ~3 cross-artist acoustic discoveries, ~3 right-now fits, ~2 revisits/gems.
            let discoveryPool = activePool
                .filter(\.isCrossArtistDiscovery)
                .sorted { lhs, rhs in
                    if lhs.discoveryScore != rhs.discoveryScore { return lhs.discoveryScore > rhs.discoveryScore }
                    return lhs.song.id < rhs.song.id
                }
            let revisitPool = activePool.filter(\.isRevisitCandidate)
            let fitPool = activePool.filter(\.isUnseen) + activePool.filter { !$0.isUnseen }

            enum SlotBucket { case fit, discovery, revisit }
            let cycle: [SlotBucket] = [.fit, .discovery, .fit, .revisit, .discovery, .fit, .revisit, .discovery]

            var discoveryCursor = 0
            var revisitCursor = 0
            var fitCursor = 0

            func pickNext(from bucket: SlotBucket, maxPerArtist: Int) -> Bool {
                switch bucket {
                case .discovery:
                    while discoveryCursor < discoveryPool.count {
                        let cand = discoveryPool[discoveryCursor]
                        discoveryCursor += 1
                        let discReason = cand.bestAnchor.map { RecommendationReason.acousticDiscovery($0.title) }
                            ?? cand.defaultReason
                        if tryAppend(cand, reason: discReason, maxPerArtist: maxPerArtist) {
                            return true
                        }
                    }
                    return false
                case .revisit:
                    while revisitCursor < revisitPool.count {
                        let cand = revisitPool[revisitCursor]
                        revisitCursor += 1
                        if tryAppend(cand, maxPerArtist: maxPerArtist) {
                            return true
                        }
                    }
                    return false
                case .fit:
                    while fitCursor < fitPool.count {
                        let cand = fitPool[fitCursor]
                        fitCursor += 1
                        if tryAppend(cand, maxPerArtist: maxPerArtist) {
                            return true
                        }
                    }
                    return false
                }
            }

            // Pass 1: 1 track per primary artist for rich diversity across the shelf.
            for slotIndex in 0..<limit {
                let bucket = cycle[slotIndex % cycle.count]
                if !pickNext(from: bucket, maxPerArtist: 1) {
                    _ = pickNext(from: .fit, maxPerArtist: 1)
                }
            }

            // Pass 2: small libraries with fewer distinct artists than `limit` allow up to 2 per artist.
            if selected.count < limit {
                for item in fitPool {
                    _ = tryAppend(item, maxPerArtist: 2)
                    if selected.count == limit { break }
                }
            }
            if selected.count < limit, !preferred.isEmpty {
                for item in ranked {
                    _ = tryAppend(item, maxPerArtist: 2)
                    if selected.count == limit { break }
                }
            }
            return selected
        }

        // Classic fallback when AudioMuse snapshot is unavailable or limit < 4.
        let unseen = preferred.filter(\.isUnseen)
        // Keep the discovery-first ordering, but a single unseen song must not
        // shrink an otherwise useful shelf to one item.
        let pool = preferred.isEmpty ? ranked : unseen + preferred.filter { !$0.isUnseen }

        // Pass 1: prefer 1 track per primary artist when library has enough distinct artists.
        for item in pool {
            _ = tryAppend(item, maxPerArtist: 1)
            if selected.count == limit { break }
        }
        // Pass 2: allow up to 2 per primary artist if distinct artists < limit (never bypass cap of 2).
        if selected.count < limit {
            for item in pool {
                _ = tryAppend(item, maxPerArtist: 2)
                if selected.count == limit { break }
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
            if signal.playCount >= 2 {
                let artistRatio = min(max(signal.completionCount / max(signal.playCount, 1), 0), 1.0)
                if artistRatio >= 0.70 {
                    score += artistRatio * 6.0
                } else if signal.playCount >= 4 && artistRatio < 0.25 {
                    score -= 6.0
                }
            }
            score += revisitBonus(for: signal.lastPlayedAt, now: now)
        }
        if let signal = albumSignals[albumKey(song.artist, song.album)] {
            score += min(Double(signal.playCount), 4)
            score += min(Double(signal.completionCount) * 2, 6)
        }

        if let summary {
            score += min(summary.playWeight * 4, 20)
            score += min(summary.completionWeight * 7, 21)
            if let ratio = completionRatio(for: summary) {
                if summary.completionCount >= 1 && ratio >= 0.70 {
                    score += ratio * 10.0
                } else if summary.playCount >= 3 && ratio < 0.30 {
                    score -= (1.0 - ratio) * 10.0
                }
            }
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

    // MARK: - Multi-Anchor Acoustic & Completion Helpers (For You v2)

    private struct ForYouAnchor {
        let id: String
        let title: String
        let artist: String
        let primaryArtist: String
        let recordingKey: String
        let feature: MuseTrackFeature
        let weight: Double
    }

    private static func completionRatio(for summary: PlaybackBehaviorSummary) -> Double? {
        let plays = max(summary.playWeight, Double(summary.playCount) * 0.5)
        guard plays >= 0.5 else { return nil }
        return min(max(summary.completionWeight / plays, 0), 1.0)
    }

    private static func selectForYouAnchors(
        snapshot: MuseFeatureSnapshot,
        uniqueSongsByID: [String: SubsonicSong],
        favorites: [SubsonicSong],
        behavior: [PlaybackBehaviorSummary],
        recentAnchorSongs: [NowPlayingSong],
        timeOfDayProfile: TimeOfDayAffinityProfile?,
        refreshSalt: UInt64,
        now: Date
    ) -> [ForYouAnchor] {
        struct SeedCandidate {
            var id: String
            var title: String
            var artist: String
            var feature: MuseTrackFeature
            var weight: Double
        }

        var seeds: [String: SeedCandidate] = [:]

        func upsert(id: String, title: String, artist: String, feature: MuseTrackFeature, addWeight: Double) {
            if var existing = seeds[id] {
                existing.weight += addWeight
                seeds[id] = existing
            } else {
                seeds[id] = SeedCandidate(id: id, title: title, artist: artist, feature: feature, weight: addWeight)
            }
        }

        for fav in favorites {
            guard let feature = snapshot.trustedFeature(for: fav) else { continue }
            var w = 28.0
            if let profile = timeOfDayProfile {
                if let songAff = profile.songAffinities[fav.id] { w += songAff * 14.0 }
                if let artistAff = artistAffinity(for: fav.artist, in: profile) { w += artistAff * 8.0 }
            }
            upsert(id: fav.id, title: fav.title, artist: fav.artist, feature: feature, addWeight: w)
        }

        for item in behavior where item.hasPositiveSignal {
            guard !item.isCoolingDown(at: now) else { continue }
            let catalogSong = uniqueSongsByID[item.id]
            let title = catalogSong?.title ?? item.title
            let artist = catalogSong?.artist ?? item.artist
            guard let feature = snapshot.trustedFeature(id: item.id, title: title, artist: artist) else { continue }
            var w = min(item.completionWeight * 10.0, 30.0) + min(item.playWeight * 3.0, 12.0)
            if let ratio = completionRatio(for: item) {
                if item.completionCount >= 1 && ratio >= 0.70 {
                    w += ratio * 14.0
                } else if item.playCount >= 3 && ratio < 0.30 {
                    w -= 12.0
                }
            }
            if let completedAt = item.lastCompletedAt {
                let days = max(0, now.timeIntervalSince(completedAt) / 86_400)
                if days <= 21 { w += 8.0 * (1.0 - days / 21.0) }
            }
            if let profile = timeOfDayProfile {
                if let songAff = profile.songAffinities[item.id] { w += songAff * 16.0 }
                if let artistAff = artistAffinity(for: artist, in: profile) { w += artistAff * 10.0 }
            }
            if !item.recentEarlySkips(at: now).isEmpty {
                w -= 16.0
            }
            guard w > 4.0 else { continue }
            upsert(id: item.id, title: title, artist: artist, feature: feature, addWeight: w)
        }

        for recent in recentAnchorSongs.suffix(5) {
            guard let feature = snapshot.trustedFeature(for: recent) else { continue }
            upsert(id: recent.id, title: recent.title, artist: recent.artist, feature: feature, addWeight: 18.0)
        }

        var ordered = seeds.values.map { seed -> ForYouAnchor in
            let subSong = uniqueSongsByID[seed.id]
            let recKey = subSong.map(RadioContext.recordingKey)
                ?? (seed.artist.lowercased() + "\u{1f}" + seed.title.lowercased())
            return ForYouAnchor(
                id: seed.id,
                title: seed.title,
                artist: seed.artist,
                primaryArtist: RadioContext.primaryArtistKey(seed.artist),
                recordingKey: recKey,
                feature: seed.feature,
                weight: seed.weight
            )
        }
        ordered.sort { lhs, rhs in
            if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
            return lhs.id < rhs.id
        }

        if refreshSalt != 0, ordered.count > 3 {
            let poolSize = min(ordered.count, 12)
            let rotated = ordered.prefix(poolSize).sorted { lhs, rhs in
                let lw = lhs.weight * (0.72 + 0.56 * stableUnitHash(lhs.id, salt: refreshSalt))
                let rw = rhs.weight * (0.72 + 0.56 * stableUnitHash(rhs.id, salt: refreshSalt))
                if lw != rw { return lw > rw }
                return lhs.id < rhs.id
            }
            ordered = rotated + ordered.dropFirst(poolSize)
        }

        var chosen: [ForYouAnchor] = []
        var usedArtists = Set<String>()
        for anchor in ordered {
            if !anchor.primaryArtist.isEmpty, usedArtists.contains(anchor.primaryArtist) {
                continue
            }
            chosen.append(anchor)
            if !anchor.primaryArtist.isEmpty { usedArtists.insert(anchor.primaryArtist) }
            if chosen.count == 3 { break }
        }
        if chosen.count < 2 {
            for anchor in ordered where !chosen.contains(where: { $0.id == anchor.id }) {
                chosen.append(anchor)
                if chosen.count == 2 { break }
            }
        }
        return chosen
    }

    private static func tempoEnergyCoherence(from anchor: MuseTrackFeature, to candidate: MuseTrackFeature) -> Double {
        var sum = 0.0
        var count = 0.0
        if let aBpm = anchor.bpm, let cBpm = candidate.bpm, aBpm > 30, cBpm > 30 {
            let ratio = abs(aBpm - cBpm) / max(aBpm, cBpm)
            sum += max(0, 1.0 - ratio / 0.30)
            count += 1
        }
        if let aE = anchor.energyPct, let cE = candidate.energyPct {
            sum += max(0, 1.0 - abs(aE - cE) / 0.40)
            count += 1
        }
        guard count > 0 else { return 0.5 }
        return sum / count
    }

    private static func circadianAcousticFit(
        feature: MuseTrackFeature,
        slot: ListeningTimeSlot
    ) -> Double? {
        let targetEnergy: Double
        let targetBPM: Double
        switch slot {
        case .lateNight: (targetEnergy, targetBPM) = (0.28, 88)
        case .morning:   (targetEnergy, targetBPM) = (0.52, 108)
        case .afternoon: (targetEnergy, targetBPM) = (0.62, 116)
        case .evening:   (targetEnergy, targetBPM) = (0.45, 100)
        }
        var sum = 0.0
        var count = 0.0
        if let energyPct = feature.energyPct {
            sum += max(0, 1.0 - abs(energyPct - targetEnergy) / 0.55)
            count += 1
        }
        if let bpm = feature.bpm, bpm > 30, bpm < 240 {
            sum += max(0, 1.0 - abs(bpm - targetBPM) / 50.0)
            count += 1
        }
        guard count > 0 else { return nil }
        return sum / count
    }

    private static func forYouReason(
        for song: SubsonicSong,
        summary: PlaybackBehaviorSummary?,
        favoriteArtists: Set<String>,
        favoriteAlbums: Set<String>,
        artistSignals: [String: ArtistSignal],
        timeOfDayProfile: TimeOfDayAffinityProfile?,
        currentSlot: ListeningTimeSlot,
        bestAnchor: ForYouAnchor?,
        acousticNorm: Double,
        circadianFit: Double,
        hasAcousticSignals: Bool,
        now: Date
    ) -> RecommendationReason {
        guard hasAcousticSignals else {
            return reason(
                for: song,
                summary: summary,
                favoriteArtists: favoriteArtists,
                favoriteAlbums: favoriteAlbums,
                artistSignals: artistSignals,
                timeOfDayProfile: timeOfDayProfile,
                now: now
            )
        }
        let songArtistKey = artistKey(song.artist)
        if let profile = timeOfDayProfile,
           !song.artist.isEmpty,
           (artistAffinity(for: song.artist, in: profile) ?? 0) >= 0.45 {
            return .timeOfDayArtist(profile.slot, song.artist)
        }
        if let anchor = bestAnchor,
           !anchor.title.isEmpty,
           acousticNorm >= 0.74,
           !RadioContext.artistsOverlap(song.artist, anchor.artist) {
            return .acousticMatch(anchor.title)
        }
        if let summary,
           summary.completionCount >= 2,
           let ratio = completionRatio(for: summary),
           ratio >= 0.70,
           let lastPlayedAt = summary.lastPlayedAt,
           now.timeIntervalSince(lastPlayedAt) >= 14 * 86_400 {
            return .highCompletion
        }
        if !songArtistKey.isEmpty, favoriteArtists.contains(songArtistKey) {
            return .favoriteArtist(song.artist)
        }
        if favoriteAlbums.contains(albumKey(song.artist, song.album)) {
            return .favoriteAlbum(song.album)
        }
        if let anchor = bestAnchor,
           !anchor.title.isEmpty,
           acousticNorm >= 0.70 {
            return .acousticMatch(anchor.title)
        }
        if let signal = artistSignals[songArtistKey], signal.playCount > 0 {
            let daysSincePlay = signal.lastPlayedAt.map { now.timeIntervalSince($0) / 86_400 } ?? 0
            if daysSincePlay >= 21 {
                return .revisitArtist(song.artist)
            }
            return .familiarArtist(song.artist)
        }
        if circadianFit >= 0.80 {
            return .timeOfDayMood(currentSlot)
        }
        return reason(
            for: song,
            summary: summary,
            favoriteArtists: favoriteArtists,
            favoriteAlbums: favoriteAlbums,
            artistSignals: artistSignals,
            timeOfDayProfile: timeOfDayProfile,
            now: now
        )
    }

    private static func stableUnitHash(_ key: String, salt: UInt64) -> Double {
        var h: UInt64 = 14_695_981_039_346_656_037 ^ salt
        for byte in key.utf8 {
            h ^= UInt64(byte)
            h &*= 1_099_511_628_211
        }
        h ^= h >> 30
        h &*= 0xbf58476d1ce4e5b9
        h ^= h >> 27
        h &*= 0x94d049bb133111eb
        h ^= h >> 31
        return Double(h & 0x001F_FFFF_FFFF_FFFF) / Double(1 << 53)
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
            case acousticMatch
            case acousticDiscovery
            case highCompletion
            case timeOfDayMood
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
            case let .acousticMatch(anchorTitle):
                kind = .acousticMatch
                value = anchorTitle
                slotRawValue = nil
            case let .acousticDiscovery(anchorTitle):
                kind = .acousticDiscovery
                value = anchorTitle
                slotRawValue = nil
            case .highCompletion:
                kind = .highCompletion
                value = nil
                slotRawValue = nil
            case let .timeOfDayMood(slot):
                kind = .timeOfDayMood
                value = nil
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
            case .acousticMatch:
                guard let value else { return nil }
                return .acousticMatch(value)
            case .acousticDiscovery:
                guard let value else { return nil }
                return .acousticDiscovery(value)
            case .highCompletion:
                return .highCompletion
            case .timeOfDayMood:
                guard let slotRawValue,
                      let slot = ListeningTimeSlot(rawValue: slotRawValue) else {
                    return nil
                }
                return .timeOfDayMood(slot)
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

    /// Returns the most recent persisted recommendations for the active account
    /// even if signals (time slot, Muse sync, favorites) changed, so Home can
    /// render instantaneously while fresh recommendations compute in the background.
    func fallbackCachedRecommendations() -> [PersonalizedRecommendation]? {
        guard !activeServerURL.isEmpty,
              let snapshot = persistedCache().snapshotsByServer[activeServerURL] else {
            return nil
        }
        let restored = snapshot.recommendations.compactMap { $0.makeRecommendation() }
        return restored.isEmpty ? nil : restored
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
