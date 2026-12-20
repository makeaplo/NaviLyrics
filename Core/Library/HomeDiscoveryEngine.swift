import Foundation

/// A single track surfaced in the Home "久违好歌 / Rediscover" section.
nonisolated struct RediscoverTrackItem: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval
    let artworkIdentifier: String?
    let suffix: String?
    let bitRate: Int?
    let daysSinceLastPlay: Int?
    let playCount: Int
}

nonisolated enum RediscoverSectionKind: Equatable, Sendable {
    case rediscover30Days
    case rediscover7Days
    case libraryDiscovery

    var title: String {
        switch self {
        case .rediscover30Days, .rediscover7Days: "久违好歌"
        case .libraryDiscovery: "曲库发现"
        }
    }

    var subtitle: String {
        switch self {
        case .rediscover30Days: "30 天以上未重听"
        case .rediscover7Days: "7 天以上未重听"
        case .libraryDiscovery: "从音乐库随机发现"
        }
    }
}

/// Pure local discovery helpers powering the editorial `HomeView`
/// ("最常循环" Recency-Weighted Heavy Rotation, "最近播放" relative timestamps,
/// and legacy "久违好歌" Rediscover helpers).
nonisolated enum HomeDiscoveryEngine {
    static func heavyRotationItems(
        from history: [ListeningHistoryItem],
        excluding currentSongID: String? = nil,
        limit: Int = 8,
        minimumPlayCount: Int = 2,
        now: Date = Date()
    ) -> [ListeningHistoryItem] {
        guard limit > 0 else { return [] }
        let threshold = max(1, minimumPlayCount)
        return history
            .filter { $0.id != currentSongID && $0.playCount >= threshold }
            .sorted { lhs, rhs in
                let lhsScore = heavyRotationScore(for: lhs, now: now)
                let rhsScore = heavyRotationScore(for: rhs, now: now)
                if abs(lhsScore - rhsScore) > 0.0001 {
                    return lhsScore > rhsScore
                }
                if lhs.playCount != rhs.playCount {
                    return lhs.playCount > rhs.playCount
                }
                if lhs.lastPlayedAt != rhs.lastPlayedAt {
                    return lhs.lastPlayedAt > rhs.lastPlayedAt
                }
                return lhs.title < rhs.title
            }
            .prefix(limit)
            .map { $0 }
    }

    private static func heavyRotationScore(
        for item: ListeningHistoryItem,
        now: Date
    ) -> Double {
        let days = max(0, now.timeIntervalSince(item.lastPlayedAt) / 86_400)
        let recencyMultiplier: Double
        if days <= 14 {
            recencyMultiplier = 1.25
        } else if days <= 30 {
            recencyMultiplier = 1.10
        } else if days <= 90 {
            recencyMultiplier = 1.00
        } else {
            recencyMultiplier = 0.85
        }
        return Double(item.playCount) * recencyMultiplier
    }

    /// Concise, unmistakable Chinese relative timestamp for "最近播放" rows
    /// so users immediately distinguish chronological recency from "最常循环".
    static func relativePlayedLabel(
        from date: Date,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        let elapsed = now.timeIntervalSince(date)
        if elapsed < 120 {
            return "刚刚"
        }
        if elapsed < 3_600 {
            let minutes = max(2, Int(elapsed / 60))
            return "\(minutes) 分钟前"
        }
        if elapsed < 6 * 3_600 || calendar.isDate(date, inSameDayAs: now) {
            let hours = max(1, Int(elapsed / 3_600))
            return "\(hours) 小时前"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "昨天"
        }
        let startOfDate = calendar.startOfDay(for: date)
        let startOfNow = calendar.startOfDay(for: now)
        let dayDiff = calendar.dateComponents([.day], from: startOfDate, to: startOfNow).day ?? 0
        if dayDiff > 1 && dayDiff <= 14 {
            return "\(dayDiff) 天前"
        }
        let month = calendar.component(.month, from: date)
        let day = calendar.component(.day, from: date)
        return "\(month)月\(day)日"
    }

    static func rediscoverTracks(
        history: [ListeningHistoryItem],
        favorites: [SubsonicSong],
        excluding currentSongID: String? = nil,
        now: Date = Date(),
        limit: Int = 4
    ) -> (kind: RediscoverSectionKind, items: [RediscoverTrackItem]) {
        guard limit > 0 else { return (.libraryDiscovery, []) }
        let favoriteIDs = Set(favorites.map(\.id))

        let tier30 = history
            .filter { item in
                guard item.id != currentSongID else { return false }
                let days = Int(now.timeIntervalSince(item.lastPlayedAt) / 86_400)
                guard days >= 30 else { return false }
                return item.playCount >= 2 || favoriteIDs.contains(item.id)
            }
            .sorted { lhs, rhs in
                if lhs.playCount != rhs.playCount { return lhs.playCount > rhs.playCount }
                return lhs.lastPlayedAt < rhs.lastPlayedAt
            }
            .prefix(limit)
            .map { item in
                RediscoverTrackItem(
                    id: item.id,
                    title: item.title,
                    artist: item.artist,
                    album: item.album,
                    duration: item.duration,
                    artworkIdentifier: item.artworkIdentifier,
                    suffix: item.suffix,
                    bitRate: item.bitRate,
                    daysSinceLastPlay: max(30, Int(now.timeIntervalSince(item.lastPlayedAt) / 86_400)),
                    playCount: item.playCount
                )
            }

        if tier30.count >= min(3, limit) {
            return (.rediscover30Days, Array(tier30))
        }

        let tier7 = history
            .filter { item in
                guard item.id != currentSongID else { return false }
                let days = Int(now.timeIntervalSince(item.lastPlayedAt) / 86_400)
                return days >= 7
            }
            .sorted { lhs, rhs in
                let lhsFav = favoriteIDs.contains(lhs.id) ? 1 : 0
                let rhsFav = favoriteIDs.contains(rhs.id) ? 1 : 0
                if lhsFav != rhsFav { return lhsFav > rhsFav }
                if lhs.playCount != rhs.playCount { return lhs.playCount > rhs.playCount }
                return lhs.lastPlayedAt < rhs.lastPlayedAt
            }
            .prefix(limit)
            .map { item in
                RediscoverTrackItem(
                    id: item.id,
                    title: item.title,
                    artist: item.artist,
                    album: item.album,
                    duration: item.duration,
                    artworkIdentifier: item.artworkIdentifier,
                    suffix: item.suffix,
                    bitRate: item.bitRate,
                    daysSinceLastPlay: max(7, Int(now.timeIntervalSince(item.lastPlayedAt) / 86_400)),
                    playCount: item.playCount
                )
            }

        if !tier7.isEmpty {
            return (.rediscover7Days, Array(tier7))
        }

        // Fallback to unplayed favorites if user has starred songs without history yet.
        let playedIDs = Set(history.map(\.id))
        let unplayedFavorites = favorites
            .filter { $0.id != currentSongID && !playedIDs.contains($0.id) }
            .prefix(limit)
            .map { song in
                RediscoverTrackItem(
                    id: song.id,
                    title: song.title,
                    artist: song.artist,
                    album: song.album,
                    duration: song.duration,
                    artworkIdentifier: song.coverArt,
                    suffix: song.suffix,
                    bitRate: song.bitRate,
                    daysSinceLastPlay: nil,
                    playCount: 0
                )
            }
        return (.libraryDiscovery, Array(unplayedFavorites))
    }
}
