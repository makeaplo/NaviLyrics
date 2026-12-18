import Foundation

/// Natural circadian listening slots used for time-of-day aware recommendations
/// and Listening Recap visualizations.
nonisolated enum ListeningTimeSlot: String, CaseIterable, Codable, Sendable, Identifiable {
    case morning
    case afternoon
    case evening
    case lateNight

    var id: String { rawValue }

    static func slot(forHour hour: Int) -> ListeningTimeSlot {
        let normalized = ((hour % 24) + 24) % 24
        switch normalized {
        case 5..<11: return .morning
        case 11..<18: return .afternoon
        case 18..<22: return .evening
        default: return .lateNight
        }
    }

    static func current(date: Date = Date(), calendar: Calendar = .current) -> ListeningTimeSlot {
        slot(forHour: calendar.component(.hour, from: date))
    }

    var title: String {
        switch self {
        case .morning: "清晨"
        case .afternoon: "午后"
        case .evening: "傍晚"
        case .lateNight: "深夜"
        }
    }

    var greeting: String {
        switch self {
        case .morning: "早安 · 清晨听歌时段"
        case .afternoon: "午后 · 专注与节奏"
        case .evening: "傍晚 · 下班放松时刻"
        case .lateNight: "深夜 · 静谧独处时光"
        }
    }

    var systemImage: String {
        switch self {
        case .morning: "sunrise.fill"
        case .afternoon: "sun.max.fill"
        case .evening: "sunset.fill"
        case .lateNight: "moon.stars.fill"
        }
    }

    var homeRecommendationsTitle: String {
        switch self {
        case .morning: "清晨想听"
        case .afternoon: "午后想听"
        case .evening: "今晚想听"
        case .lateNight: "今晚想听"
        }
    }
}

nonisolated enum RecapPeriod: String, CaseIterable, Identifiable, Sendable {
    case weekly
    case monthly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .weekly: "近 7 天周报"
        case .monthly: "近 30 天月报"
        }
    }

    var shortTitle: String {
        switch self {
        case .weekly: "本周回顾"
        case .monthly: "本月回顾"
        }
    }

    var days: Int {
        switch self {
        case .weekly: 7
        case .monthly: 30
        }
    }
}

nonisolated struct RecapRankedSong: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let artist: String
    let album: String
    let playCount: Int
    let totalPlayedSeconds: TimeInterval
}

nonisolated struct RecapRankedArtist: Identifiable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let playCount: Int
    let totalPlayedSeconds: TimeInterval
    let uniqueSongCount: Int
}

nonisolated struct ListeningRecapReport: Equatable, Sendable {
    let period: RecapPeriod
    let generatedAt: Date
    let totalSessions: Int
    let totalPlayedSeconds: TimeInterval
    let uniqueSongCount: Int
    let uniqueArtistCount: Int
    let averageCompletionRatio: Double
    let dominantSlot: ListeningTimeSlot
    let hourlyCounts: [Int] // 24 buckets (0...23)
    let topSongs: [RecapRankedSong]
    let topArtists: [RecapRankedArtist]
    let personalityTitle: String
    let personalitySubtitle: String
    let isBackfilledFromHistory: Bool

    var totalMinutes: Int {
        Int((totalPlayedSeconds / 60.0).rounded())
    }

    var listeningHours: Int {
        totalMinutes / 60
    }

    var listeningRemainingMinutes: Int {
        totalMinutes % 60
    }

    var formattedListeningTime: String {
        let mins = totalMinutes
        if mins < 60 {
            return "\(max(mins, totalSessions > 0 ? 1 : 0)) 分钟"
        }
        let hours = mins / 60
        let rem = mins % 60
        return rem > 0 ? "\(hours) 小时 \(rem) 分钟" : "\(hours) 小时"
    }

    var compactListeningTime: String {
        let mins = totalMinutes
        if mins < 60 {
            return "\(max(mins, totalSessions > 0 ? 1 : 0)) 分钟"
        }
        let hours = mins / 60
        let rem = mins % 60
        return rem > 0 ? "\(hours) 小时 \(rem) 分" : "\(hours) 小时"
    }

    /// Hours outside `dominantSlot` that stand out with high single-hour play counts.
    var standoutNonDominantHours: [Int] {
        guard hourlyCounts.count == 24,
              let maxCount = hourlyCounts.max(),
              maxCount >= 2 else {
            return []
        }
        let threshold = max(2, Int(ceil(Double(maxCount) * 0.65)))
        return (0..<24).filter { hour in
            ListeningTimeSlot.slot(forHour: hour) != dominantSlot
                && hourlyCounts[hour] >= threshold
        }
    }

    /// Factual, locally computed explanation distinguishing dominant slot total vs single-hour peaks.
    var hourlyDistributionSummary: String {
        guard totalSessions > 0,
              hourlyCounts.count == 24,
              let maxCount = hourlyCounts.max(),
              maxCount > 0 else {
            return ""
        }
        let slotLead: String
        switch dominantSlot {
        case .lateNight: slotLead = "深夜时段听得很集中"
        case .morning: slotLead = "清晨时段听得很集中"
        case .afternoon: slotLead = "午后时段听得很集中"
        case .evening: slotLead = "傍晚时段听得很集中"
        }

        let standout = standoutNonDominantHours
        if !standout.isEmpty {
            let highlighted = Array(standout.prefix(2))
            let formattedHours = Self.describeHours(highlighted)
            let countPhrase = highlighted.count >= 2 ? "这\(highlighted.count)小时" : "这一小时"
            return "\(slotLead)，\(formattedHours)\(countPhrase)的播放次数也很突出。"
        }

        if let peakHour = hourlyCounts.indices.max(by: { hourlyCounts[$0] < hourlyCounts[$1] }) {
            return "\(slotLead)，其中\(Self.describeHours([peakHour]))前后播放最频繁。"
        }
        return "\(slotLead)。"
    }

    private static func describeHours(_ hours: [Int]) -> String {
        guard !hours.isEmpty else { return "" }
        func periodPrefix(for hour: Int) -> String {
            switch hour {
            case 0..<5: return "凌晨"
            case 5..<12: return "上午"
            case 12..<18: return "下午"
            default: return "晚上"
            }
        }
        if hours.count == 2, periodPrefix(for: hours[0]) == periodPrefix(for: hours[1]) {
            return "\(periodPrefix(for: hours[0])) \(hours[0]) 点和 \(hours[1]) 点"
        }
        return hours.map { "\(periodPrefix(for: $0)) \($0) 点" }.joined(separator: "、")
    }

    var cacheSignature: String {
        let topSongIDs = topSongs.prefix(3).map(\.id).joined(separator: ",")
        let topArtistNames = topArtists.prefix(3).map(\.name).joined(separator: ",")
        return "\(period.rawValue)|\(totalSessions)|\(totalMinutes)|\(dominantSlot.rawValue)|\(topSongIDs)|\(topArtistNames)"
    }
}

/// Per-time-slot artist affinity derived from completed / high-engagement listening sessions.
nonisolated struct TimeOfDayAffinityProfile: Sendable, Equatable {
    let slot: ListeningTimeSlot
    /// Artist name -> normalized affinity boost in `0...1`.
    let artistAffinities: [String: Double]
    /// Song ID -> normalized affinity boost in `0...1`.
    let songAffinities: [String: Double]

    var isEmpty: Bool {
        artistAffinities.isEmpty && songAffinities.isEmpty
    }
}

nonisolated enum ListeningRecapEngine {
    static func buildRecap(
        period: RecapPeriod,
        sessions: [ListeningSessionRecord],
        fallbackHistory: [ListeningHistoryItem] = [],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> ListeningRecapReport {
        let cutoff = calendar.date(byAdding: .day, value: -period.days, to: now)
            ?? now.addingTimeInterval(-Double(period.days) * 86_400)

        let recentSessions = sessions.filter { $0.startedAt >= cutoff && $0.playedSeconds >= 3 }
        let recentHistory = fallbackHistory.filter { $0.lastPlayedAt >= cutoff }

        if !recentSessions.isEmpty || !recentHistory.isEmpty {
            return computeMergedRecap(
                sessions: recentSessions,
                history: recentHistory,
                period: period,
                now: now,
                calendar: calendar
            )
        }

        return ListeningRecapReport(
            period: period,
            generatedAt: now,
            totalSessions: 0,
            totalPlayedSeconds: 0,
            uniqueSongCount: 0,
            uniqueArtistCount: 0,
            averageCompletionRatio: 0,
            dominantSlot: ListeningTimeSlot.current(date: now, calendar: calendar),
            hourlyCounts: Array(repeating: 0, count: 24),
            topSongs: [],
            topArtists: [],
            personalityTitle: "等待开启听歌旅程",
            personalitySubtitle: "多听几首喜欢的歌，这里会自动生成你的专属听歌画像。",
            isBackfilledFromHistory: false
        )
    }

    static func buildTimeOfDayProfile(
        sessions: [ListeningSessionRecord],
        for slot: ListeningTimeSlot,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> TimeOfDayAffinityProfile {
        let cutoff = calendar.date(byAdding: .day, value: -90, to: now)
            ?? now.addingTimeInterval(-90 * 86_400)

        var artistWeights: [String: Double] = [:]
        var songWeights: [String: Double] = [:]

        for session in sessions where session.startedAt >= cutoff {
            guard ListeningTimeSlot.slot(forHour: session.hourOfDay) == slot else { continue }
            guard !session.wasSkipped, session.completionRatio >= 0.45 else { continue }
            let weight = session.wasCompleted ? 1.5 : (0.5 + session.completionRatio)
            if !session.artist.isEmpty {
                artistWeights[session.artist, default: 0] += weight
            }
            songWeights[session.songID, default: 0] += weight
        }

        let maxArtist = artistWeights.values.max() ?? 0
        let normalizedArtists: [String: Double] = maxArtist > 0
            ? artistWeights.mapValues { min($0 / maxArtist, 1.0) }
            : [:]

        let maxSong = songWeights.values.max() ?? 0
        let normalizedSongs: [String: Double] = maxSong > 0
            ? songWeights.mapValues { min($0 / maxSong, 1.0) }
            : [:]

        return TimeOfDayAffinityProfile(
            slot: slot,
            artistAffinities: normalizedArtists,
            songAffinities: normalizedSongs
        )
    }

    // MARK: - Private Computations

    /// Combines high-precision `ListeningSessionRecord` entries with any older
    /// `ListeningHistoryItem` plays (e.g. plays recorded before v0.6's permanent
    /// session archive existed) without dropping pre-upgrade history or double-counting.
    private static func computeMergedRecap(
        sessions: [ListeningSessionRecord],
        history: [ListeningHistoryItem],
        period: RecapPeriod,
        now: Date,
        calendar: Calendar
    ) -> ListeningRecapReport {
        var hourly = Array(repeating: 0, count: 24)
        var slotCounts: [ListeningTimeSlot: Int] = [:]
        var songMap: [String: (title: String, artist: String, album: String, count: Int, seconds: Double)] = [:]
        var artistMap: [String: (count: Int, seconds: Double, songIDs: Set<String>)] = [:]
        var sessionCountBySongID: [String: Int] = [:]

        var totalPlayEvents = 0
        var totalSeconds: Double = 0
        var completionSum: Double = 0
        var completionSamples = 0

        for s in sessions {
            let hour = min(max(s.hourOfDay, 0), 23)
            hourly[hour] += 1
            let slot = ListeningTimeSlot.slot(forHour: hour)
            slotCounts[slot, default: 0] += 1
            totalPlayEvents += 1
            totalSeconds += s.playedSeconds
            completionSum += s.completionRatio
            completionSamples += 1
            sessionCountBySongID[s.songID, default: 0] += 1

            var entry = songMap[s.songID] ?? (s.title, s.artist, s.album, 0, 0)
            entry.count += 1
            entry.seconds += s.playedSeconds
            songMap[s.songID] = entry

            let artistName = s.artist.isEmpty ? "未知音乐人" : s.artist
            var aEntry = artistMap[artistName] ?? (0, 0, [])
            aEntry.count += 1
            aEntry.seconds += s.playedSeconds
            aEntry.songIDs.insert(s.songID)
            artistMap[artistName] = aEntry
        }

        var usedHistoryBackfill = false
        for item in history {
            let alreadyCounted = sessionCountBySongID[item.id] ?? 0
            let historicalTotal = max(item.playCount, 1)
            let missingPlays = max(0, historicalTotal - alreadyCounted)
            guard missingPlays > 0 else { continue }

            usedHistoryBackfill = true
            let estDur = item.duration > 0 ? item.duration : 210
            let addedSeconds = estDur * Double(missingPlays)
            let hour = min(max(calendar.component(.hour, from: item.lastPlayedAt), 0), 23)
            hourly[hour] += missingPlays
            let slot = ListeningTimeSlot.slot(forHour: hour)
            slotCounts[slot, default: 0] += missingPlays
            totalPlayEvents += missingPlays
            totalSeconds += addedSeconds

            var entry = songMap[item.id] ?? (item.title, item.artist, item.album, 0, 0)
            entry.count += missingPlays
            entry.seconds += addedSeconds
            songMap[item.id] = entry

            let artistName = item.artist.isEmpty ? "未知音乐人" : item.artist
            var aEntry = artistMap[artistName] ?? (0, 0, [])
            aEntry.count += missingPlays
            aEntry.seconds += addedSeconds
            aEntry.songIDs.insert(item.id)
            artistMap[artistName] = aEntry
        }

        let dominantSlot = slotCounts.max { lhs, rhs in
            lhs.value < rhs.value
        }?.key ?? ListeningTimeSlot.current(date: now, calendar: calendar)

        let topSongs = songMap
            .map { id, v in
                RecapRankedSong(
                    id: id,
                    title: v.title,
                    artist: v.artist,
                    album: v.album,
                    playCount: v.count,
                    totalPlayedSeconds: v.seconds
                )
            }
            .sorted { lhs, rhs in
                if lhs.playCount != rhs.playCount { return lhs.playCount > rhs.playCount }
                return lhs.totalPlayedSeconds > rhs.totalPlayedSeconds
            }
            .prefix(5)
            .map { $0 }

        let topArtists = artistMap
            .map { name, v in
                RecapRankedArtist(
                    name: name,
                    playCount: v.count,
                    totalPlayedSeconds: v.seconds,
                    uniqueSongCount: v.songIDs.count
                )
            }
            .sorted { lhs, rhs in
                if lhs.playCount != rhs.playCount { return lhs.playCount > rhs.playCount }
                return lhs.totalPlayedSeconds > rhs.totalPlayedSeconds
            }
            .prefix(5)
            .map { $0 }

        let avgCompletion = completionSamples > 0
            ? (completionSum / Double(completionSamples))
            : 0.92
        let personality = classifyPersonality(
            dominantSlot: dominantSlot,
            avgCompletion: avgCompletion,
            uniqueArtists: artistMap.count,
            totalSessions: totalPlayEvents,
            topSongPlays: topSongs.first?.playCount ?? 0
        )

        return ListeningRecapReport(
            period: period,
            generatedAt: now,
            totalSessions: totalPlayEvents,
            totalPlayedSeconds: totalSeconds,
            uniqueSongCount: songMap.count,
            uniqueArtistCount: artistMap.count,
            averageCompletionRatio: avgCompletion,
            dominantSlot: dominantSlot,
            hourlyCounts: hourly,
            topSongs: topSongs,
            topArtists: topArtists,
            personalityTitle: personality.title,
            personalitySubtitle: personality.subtitle,
            isBackfilledFromHistory: usedHistoryBackfill
        )
    }

    private static func classifyPersonality(
        dominantSlot: ListeningTimeSlot,
        avgCompletion: Double,
        uniqueArtists: Int,
        totalSessions: Int,
        topSongPlays: Int
    ) -> (title: String, subtitle: String) {
        if totalSessions >= 6, Double(topSongPlays) / Double(max(totalSessions, 1)) >= 0.35 {
            return ("单曲挚爱循环派", "遇到对味的旋律，你会毫不犹豫地反复回味。")
        }
        if dominantSlot == .lateNight {
            return ("深夜沉浸派", "夜色降临时分，是你最享受好音乐陪伴的黄金时刻。")
        }
        if dominantSlot == .morning {
            return ("清晨元气唤醒派", "习惯用好歌点亮一天的开始，节奏清爽而有活力。")
        }
        if avgCompletion >= 0.85, totalSessions >= 5 {
            return ("完整品鉴主义", "平均完播率高达 \(Int((avgCompletion * 100).rounded()))%，你尊重每一首歌的完整情绪。")
        }
        if uniqueArtists >= 8 {
            return ("多元风格探索家", "听歌涉猎广泛，在不同音乐人与曲风之间自由漫游。")
        }
        return ("松弛氛围听众", "随心所欲打开私人曲库，让音乐自然融入日常。")
    }
}
