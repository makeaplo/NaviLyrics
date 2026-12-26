import CryptoKit
import Foundation
import Observation

/// A single sanitized song summary imported from Apple Music's `Play History Daily Tracks.csv`.
/// Contains zero raw archive data, device identifiers, or user account info.
nonisolated struct AppleReunionEntry: Codable, Sendable, Equatable, Hashable {
    let normArtist: String
    let normTitle: String
    let displayArtist: String
    let displayTitle: String
    let qualifyingDays: Int
    let qualifyingPlays: Int
    /// Distinct qualifying ISO dates (`YYYY-MM-DD`) used for ACT-R time-decay scoring.
    /// Optional for backward compatibility with older snapshots.
    let qualifyingDates: [String]?
    let totalDays: Int
    let totalPlays: Int
    let lastQualifyingDate: String
    let lastPlayedDate: String
    let appleTrackIDCount: Int?

    /// True when Apple history contains only a single Track Identifier for this artist+title
    /// (zero cross-edition merge ambiguity). Multi-ID entries remain available as supplements.
    var isHighConfidenceMatch: Bool {
        (appleTrackIDCount ?? 1) <= 1
    }

    init(
        normArtist: String,
        normTitle: String,
        displayArtist: String,
        displayTitle: String,
        qualifyingDays: Int,
        qualifyingPlays: Int,
        qualifyingDates: [String]? = nil,
        totalDays: Int,
        totalPlays: Int,
        lastQualifyingDate: String,
        lastPlayedDate: String,
        appleTrackIDCount: Int?
    ) {
        self.normArtist = normArtist
        self.normTitle = normTitle
        self.displayArtist = displayArtist
        self.displayTitle = displayTitle
        self.qualifyingDays = qualifyingDays
        self.qualifyingPlays = qualifyingPlays
        self.qualifyingDates = qualifyingDates
        self.totalDays = totalDays
        self.totalPlays = totalPlays
        self.lastQualifyingDate = lastQualifyingDate
        self.lastPlayedDate = lastPlayedDate
        self.appleTrackIDCount = appleTrackIDCount
    }
}

nonisolated struct AppleReunionDateRange: Codable, Sendable, Equatable {
    let min: String?
    let max: String?
    let cutoff90d: String?
}

nonisolated struct AppleReunionStats: Codable, Sendable, Equatable {
    let totalRows: Int?
    let audioRows: Int?
    let skippedNonAudio: Int?
    let uniqueSongs: Int?
    let qualifyingCount: Int?
}

nonisolated struct AppleReunionPayload: Codable, Sendable, Equatable {
    let status: String
    let schemaVersion: Int?
    let snapshotID: String?
    let importedAt: String?
    let sha256: String?
    let sourceFile: String?
    let dateRange: AppleReunionDateRange?
    let stats: AppleReunionStats?
    let entries: [AppleReunionEntry]?
}

/// A resolved, playable track ready to display on Page 2 of Home "为你推荐" ("久违重逢").
nonisolated struct AppleReunionPick: Identifiable, Sendable, Equatable {
    enum SlotKind: String, Codable, Sendable, Equatable {
        case memoryDecay = "memory_decay"
        case recentlyCooledDown = "recent_cooldown"
    }

    let song: SubsonicSong
    let entry: AppleReunionEntry
    let slotKind: SlotKind

    init(song: SubsonicSong, entry: AppleReunionEntry, slotKind: SlotKind = .memoryDecay) {
        self.song = song
        self.entry = entry
        self.slotKind = slotKind
    }

    var id: String { song.id }

    /// Warm, transparent explanation sourced strictly from qualifying recommendation days.
    var reasonText: String {
        if let ym = Self.formatYearMonth(entry.lastQualifyingDate) {
            return "曾在 \(entry.qualifyingDays) 天里听过 · 上次记录在 \(ym)"
        }
        return "曾在 \(entry.qualifyingDays) 天里听过"
    }

    static func formatYearMonth(_ isoDay: String) -> String? {
        let parts = isoDay.split(separator: "-")
        guard parts.count >= 2,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              (1...12).contains(month) else {
            return nil
        }
        return "\(year) 年 \(month) 月"
    }
}

/// Pure, side-effect-free matching and daily selection engine for "久违重逢".
nonisolated enum AppleReunionEngine {
    static let strategyVersion = "apple-reunion-actr-2plus1-v1"
    /// 7-day exposure cooldown aligned with the PRD pilot spec so seen tracks rotate
    /// briskly across the week without prematurely exhausting medium-sized catalogs.
    static let exposureCooldownDays: Int = 7

    /// Normalizes text consistently with `Tools/AnalyticsServer/apple_history.py`:
    /// NFKC + smart quotes + Traditional-to-Simplified + whitespace collapse + lowercase.
    /// Intentionally preserves Live / Remix / Bonus / Acoustic / Taylor's Version markers.
    static func normalizeText(_ raw: String) -> String {
        let nfkc = raw.precomposedStringWithCompatibilityMapping
        let unifiedQuotes = nfkc
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "`", with: "'")
            .replacingOccurrences(of: "“", with: "\"")
            .replacingOccurrences(of: "”", with: "\"")
        let simplified = unifiedQuotes.applyingTransform(
            StringTransform("Traditional-Simplified"),
            reverse: false
        ) ?? unifiedQuotes
        return simplified
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
    }

    static func localDayKey(for date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 1970
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    static func parseISODayStart(_ isoDay: String?) -> Date? {
        guard let isoDay else { return nil }
        let parts = isoDay.split(separator: "-")
        guard parts.count == 3,
              let y = Int(parts[0]),
              let m = Int(parts[1]),
              let d = Int(parts[2]) else {
            return nil
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return cal.date(from: DateComponents(year: y, month: m, day: d, hour: 0, minute: 0, second: 0))
    }

    static func parseISODayEnd(_ isoDay: String?) -> Date? {
        guard let isoDay else { return nil }
        let parts = isoDay.split(separator: "-")
        guard parts.count == 3,
              let y = Int(parts[0]),
              let m = Int(parts[1]),
              let d = Int(parts[2]) else {
            return nil
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return cal.date(from: DateComponents(year: y, month: m, day: d, hour: 23, minute: 59, second: 59))
    }

    /// ACT-R power-law memory decay score across distinct qualifying listening dates:
    /// `sum_{d in D} 1 / sqrt(max(1, daysSince(d)))`.
    /// Multiple loops on the same day count as a single date, while returning on separate days
    /// accumulates memory strength weighted toward more recent listening days.
    static func memoryScore(
        for entry: AppleReunionEntry,
        referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> Double {
        let refDay = parseISODayStart(localDayKey(for: referenceDate, calendar: calendar)) ?? referenceDate
        if let dates = entry.qualifyingDates, !dates.isEmpty {
            var score = 0.0
            for iso in dates {
                guard let day = parseISODayStart(iso) else { continue }
                let elapsedDays = max(1, Int((refDay.timeIntervalSince(day) / 86_400.0).rounded()))
                score += 1.0 / Double(elapsedDays).squareRoot()
            }
            if score > 0 { return score }
        }
        let fallbackDays: Int
        if let lastDay = parseISODayStart(entry.lastQualifyingDate) {
            fallbackDays = max(1, Int((refDay.timeIntervalSince(lastDay) / 86_400.0).rounded()))
        } else {
            fallbackDays = 365
        }
        return Double(max(entry.qualifyingDays, 1)) / Double(fallbackDays).squareRoot()
    }

    /// Matches sanitized Apple reunion entries strictly to unique songs in the user's Navidrome catalog.
    /// Ambiguous multi-version library entries are never guessed silently.
    static func matchCandidates(
        entries: [AppleReunionEntry],
        catalogSongs: [SubsonicSong],
        localPlayedSongIDs: Set<String>,
        historyLastPlayedDates: [String: Date],
        importMaxDate: String?,
        excludedSongIDs: Set<String>,
        rejectedSongIDs: Set<String>
    ) -> [AppleReunionPick] {
        guard !entries.isEmpty, !catalogSongs.isEmpty else { return [] }

        var byKey: [String: [SubsonicSong]] = [:]
        byKey.reserveCapacity(catalogSongs.count)
        for song in catalogSongs {
            let key = normalizeText(song.artist) + "\u{1F}" + normalizeText(song.title)
            byKey[key, default: []].append(song)
        }

        // Songs played locally in NaviLyrics (either present in archived sessions OR played after
        // the Apple export's final date) are treated as already reunited and excluded.
        let importEndDate = parseISODayEnd(importMaxDate)
        var playedLocally = localPlayedSongIDs
        for (songID, lastPlayedAt) in historyLastPlayedDates {
            if let importEndDate {
                if lastPlayedAt > importEndDate {
                    playedLocally.insert(songID)
                }
            } else {
                playedLocally.insert(songID)
            }
        }

        var matched: [AppleReunionPick] = []
        var seenSongIDs = Set<String>()
        for entry in entries {
            guard entry.qualifyingDays >= 3 else { continue }
            let key = entry.normArtist + "\u{1F}" + entry.normTitle
            guard let candidates = byKey[key], candidates.count == 1, let song = candidates.first else {
                continue
            }
            guard !playedLocally.contains(song.id),
                  !excludedSongIDs.contains(song.id),
                  !rejectedSongIDs.contains(song.id),
                  seenSongIDs.insert(song.id).inserted else {
                continue
            }
            matched.append(AppleReunionPick(song: song, entry: entry))
        }

        matched.sort { lhs, rhs in
            if lhs.entry.qualifyingDays != rhs.entry.qualifyingDays {
                return lhs.entry.qualifyingDays > rhs.entry.qualifyingDays
            }
            if lhs.entry.lastQualifyingDate != rhs.entry.lastQualifyingDate {
                return lhs.entry.lastQualifyingDate > rhs.entry.lastQualifyingDate
            }
            if lhs.entry.normArtist != rhs.entry.normArtist {
                return lhs.entry.normArtist < rhs.entry.normArtist
            }
            return lhs.entry.normTitle < rhs.entry.normTitle
        }
        return matched
    }

    /// Picks up to `limit` (default 3) daily tracks using the 71-month backtested 2+1 strategy:
    /// - Slots 1 & 2: highest ACT-R memory-decay score (distinct primary artists)
    /// - Slot 3: most recently played track that cleared the 90-day cooldown (another artist,
    ///   surfacing mid-frequency favorites buried below all-time play-count charts)
    /// Preserves today's locked picks while enforcing a 7-day exposure cooldown across days
    /// and excluding any track already playing in the player from freshly entering the shelf.
    static func selectDailyPicks(
        candidates: [AppleReunionPick],
        lockedSongIDsForToday: [String],
        lockedSlotKindsBySongID: [String: AppleReunionPick.SlotKind] = [:],
        exposedDatesBySongID: [String: Date],
        currentlyPlayingSongID: String? = nil,
        limit: Int = 3,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [AppleReunionPick] {
        guard limit > 0, !candidates.isEmpty else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0) })
        let cooldownCutoff = now.addingTimeInterval(-Double(exposureCooldownDays) * 86_400)

        var chosen: [AppleReunionPick] = []
        var chosenIDs = Set<String>()
        var usedArtists = Set<String>()

        func tryAdd(_ pick: AppleReunionPick, slotKind: AppleReunionPick.SlotKind) -> Bool {
            guard chosen.count < limit, !chosenIDs.contains(pick.id) else { return false }
            let artistKey = RadioContext.primaryArtistKey(pick.song.artist)
            if !artistKey.isEmpty, usedArtists.contains(artistKey) { return false }
            chosen.append(AppleReunionPick(song: pick.song, entry: pick.entry, slotKind: slotKind))
            chosenIDs.insert(pick.id)
            if !artistKey.isEmpty { usedArtists.insert(artistKey) }
            return true
        }

        // 1. Preserve still-eligible locked picks for today so the shelf never jumps mid-day
        // (including if the user just tapped one of today's picks to play it).
        for (idx, id) in lockedSongIDsForToday.enumerated() {
            if let pick = byID[id] {
                let kind = lockedSlotKindsBySongID[id]
                    ?? (limit >= 3 && idx == limit - 1 ? .recentlyCooledDown : .memoryDecay)
                _ = tryAdd(pick, slotKind: kind)
            }
        }
        guard chosen.count < limit else { return chosen }

        // 2. Gather fresh candidates not currently playing and not exposed in the last 7 days.
        let fresh = candidates.filter { pick in
            guard !chosenIDs.contains(pick.id) else { return false }
            if let currentlyPlayingSongID, pick.id == currentlyPlayingSongID {
                return false
            }
            if let lastExposed = exposedDatesBySongID[pick.id], lastExposed > cooldownCutoff {
                return false
            }
            return true
        }
        guard !fresh.isEmpty else { return chosen }

        let scoresByID = Dictionary(uniqueKeysWithValues: fresh.map {
            ($0.id, memoryScore(for: $0.entry, referenceDate: now, calendar: calendar))
        })

        // Confidence-tiered ranking: prefer single-Apple-ID (high confidence) tracks first,
        // keeping multi-Apple-ID tracks in the pool as supplements so zero gems are lost.
        let memoryRanked = fresh.sorted { lhs, rhs in
            if lhs.entry.isHighConfidenceMatch != rhs.entry.isHighConfidenceMatch {
                return lhs.entry.isHighConfidenceMatch
            }
            let sL = scoresByID[lhs.id] ?? 0
            let sR = scoresByID[rhs.id] ?? 0
            if abs(sL - sR) > 1e-9 { return sL > sR }
            if lhs.entry.lastQualifyingDate != rhs.entry.lastQualifyingDate {
                return lhs.entry.lastQualifyingDate > rhs.entry.lastQualifyingDate
            }
            if lhs.entry.normArtist != rhs.entry.normArtist {
                return lhs.entry.normArtist < rhs.entry.normArtist
            }
            return lhs.entry.normTitle < rhs.entry.normTitle
        }

        let recentCooldownRanked = fresh.sorted { lhs, rhs in
            if lhs.entry.isHighConfidenceMatch != rhs.entry.isHighConfidenceMatch {
                return lhs.entry.isHighConfidenceMatch
            }
            if lhs.entry.lastQualifyingDate != rhs.entry.lastQualifyingDate {
                return lhs.entry.lastQualifyingDate > rhs.entry.lastQualifyingDate
            }
            let sL = scoresByID[lhs.id] ?? 0
            let sR = scoresByID[rhs.id] ?? 0
            if abs(sL - sR) > 1e-9 { return sL > sR }
            if lhs.entry.normArtist != rhs.entry.normArtist {
                return lhs.entry.normArtist < rhs.entry.normArtist
            }
            return lhs.entry.normTitle < rhs.entry.normTitle
        }

        let needsRecentSlot = limit >= 3 && !chosen.contains(where: { $0.slotKind == .recentlyCooledDown })
        let memoryTargetCount = needsRecentSlot ? (limit - 1) : limit

        for pick in memoryRanked where chosen.count < memoryTargetCount {
            _ = tryAdd(pick, slotKind: .memoryDecay)
        }

        if needsRecentSlot && chosen.count < limit {
            for pick in recentCooldownRanked where chosen.count < limit {
                _ = tryAdd(pick, slotKind: .recentlyCooledDown)
            }
        }

        // Fallback if recent-slot pass couldn't fill (e.g., tiny artist pool): finish from memoryRanked.
        for pick in memoryRanked where chosen.count < limit {
            _ = tryAdd(pick, slotKind: .memoryDecay)
        }

        return chosen
    }
}

/// Strictly isolated per-account store for optional Apple Music "久违重逢" history.
/// Never writes into `ListeningHistoryStore`, `PlaybackBehaviorStore`, `PersonalDataVaultStore`,
/// or `AnalyticsEventStore`, and supports one-tap disable or full deletion.
@MainActor
@Observable
final class AppleReunionStore {
    static let shared = AppleReunionStore()

    private struct LocalAccountState: Codable {
        var payload: AppleReunionPayload?
        var rejectedSongIDs: [String]
        var exposedDatesBySongID: [String: Date]
        var dailyShelfDateKey: String?
        var dailyShelfSongIDs: [String]
        var dailyShelfSlotKinds: [String: String]?
    }

    private(set) var activeAccount: String = ""
    private(set) var payload: AppleReunionPayload?
    private(set) var rejectedSongIDs: Set<String> = []
    private(set) var exposedDatesBySongID: [String: Date] = [:]
    private(set) var dailyShelfDateKey: String = ""
    private(set) var dailyShelfSongIDs: [String] = []
    private(set) var dailyShelfSlotKinds: [String: AppleReunionPick.SlotKind] = [:]
    private(set) var isSyncing = false
    private(set) var lastStatusMessage: String?
    private(set) var lastErrorMessage: String?
    private(set) var lastSyncedAt: Date?
    private(set) var stateRevision: Int = 0

    private let rootDirectory: URL
    private let transport: any AnalyticsHTTPTransport
    private let defaults: UserDefaults
    private var syncTask: Task<Bool, Never>?
    private var lastAutoSyncCheckAt: Date?

    var hasImportedData: Bool {
        !(payload?.entries ?? []).isEmpty
    }

    var entryCount: Int {
        payload?.entries?.count ?? 0
    }

    init(
        rootDirectory: URL? = nil,
        transport: any AnalyticsHTTPTransport = URLSessionAnalyticsTransport(),
        defaults: UserDefaults = .standard
    ) {
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            self.rootDirectory = PersistentStoragePaths.durableDirectory(
                subpath: "AppleReunion",
                excludeFromBackup: false
            )
        }
        self.transport = transport
        self.defaults = defaults
    }

    func activate(account: String) {
        guard activeAccount != account else { return }
        syncTask?.cancel()
        syncTask = nil
        isSyncing = false
        activeAccount = account
        lastErrorMessage = nil
        lastStatusMessage = nil
        lastAutoSyncCheckAt = nil

        guard !account.isEmpty else {
            resetInMemoryState()
            return
        }
        loadLocalState(for: account)
        lastSyncedAt = defaults.object(forKey: syncedAtKey(for: account)) as? Date
    }

    func deactivate() {
        syncTask?.cancel()
        syncTask = nil
        isSyncing = false
        activeAccount = ""
        resetInMemoryState()
    }

    func clear(for account: String? = nil) {
        let target = account ?? activeAccount
        guard !target.isEmpty else { return }
        if target == activeAccount {
            syncTask?.cancel()
            syncTask = nil
            isSyncing = false
            resetInMemoryState()
            lastStatusMessage = "已清除本机导入的 Apple 历史与匹配状态。"
            stateRevision &+= 1
        }
        try? FileManager.default.removeItem(at: accountFileURL(for: target))
        defaults.removeObject(forKey: syncedAtKey(for: target))
    }

    func markWrongMatch(songID: String) {
        guard !activeAccount.isEmpty, !songID.isEmpty else { return }
        rejectedSongIDs.insert(songID)
        dailyShelfSongIDs.removeAll { $0 == songID }
        dailyShelfSlotKinds.removeValue(forKey: songID)
        persistLocalState(for: activeAccount)
        stateRevision &+= 1
    }

    func recordExposure(songID: String, at date: Date = Date()) {
        guard !activeAccount.isEmpty, !songID.isEmpty else { return }
        let todayKey = AppleReunionEngine.localDayKey(for: date)
        if let existing = exposedDatesBySongID[songID],
           AppleReunionEngine.localDayKey(for: existing) == todayKey {
            return
        }
        exposedDatesBySongID[songID] = date
        pruneOldExposures(before: date.addingTimeInterval(-30 * 86_400))
        persistLocalState(for: activeAccount)
    }

    /// Computes today's up-to-3 daily reunion picks and locks them for the rest of the calendar day.
    func resolveDailyPicks(
        catalogSongs: [SubsonicSong],
        localPlayedSongIDs: Set<String>,
        historyItems: [ListeningHistoryItem],
        excludedSongIDs: Set<String>,
        currentlyPlayingSongID: String? = nil,
        limit: Int = 3,
        now: Date = Date()
    ) -> [AppleReunionPick] {
        guard !activeAccount.isEmpty,
              let entries = payload?.entries,
              !entries.isEmpty else {
            return []
        }

        let historyDates = Dictionary(
            historyItems.map { ($0.id, $0.lastPlayedAt) },
            uniquingKeysWith: max
        )
        let candidates = AppleReunionEngine.matchCandidates(
            entries: entries,
            catalogSongs: catalogSongs,
            localPlayedSongIDs: localPlayedSongIDs,
            historyLastPlayedDates: historyDates,
            importMaxDate: payload?.dateRange?.max,
            excludedSongIDs: excludedSongIDs,
            rejectedSongIDs: rejectedSongIDs
        )
        let todayKey = AppleReunionEngine.localDayKey(for: now)
        let lockedForToday = (dailyShelfDateKey == todayKey) ? dailyShelfSongIDs : []
        let lockedKinds = (dailyShelfDateKey == todayKey) ? dailyShelfSlotKinds : [:]

        let picks = AppleReunionEngine.selectDailyPicks(
            candidates: candidates,
            lockedSongIDsForToday: lockedForToday,
            lockedSlotKindsBySongID: lockedKinds,
            exposedDatesBySongID: exposedDatesBySongID,
            currentlyPlayingSongID: currentlyPlayingSongID,
            limit: limit,
            now: now
        )
        let newIDs = picks.map(\.id)
        let newKinds = Dictionary(uniqueKeysWithValues: picks.map { ($0.id, $0.slotKind) })
        if !newIDs.isEmpty && (dailyShelfDateKey != todayKey || dailyShelfSongIDs != newIDs || dailyShelfSlotKinds != newKinds) {
            dailyShelfDateKey = todayKey
            dailyShelfSongIDs = newIDs
            dailyShelfSlotKinds = newKinds
            persistLocalState(for: activeAccount)
        }
        return picks
    }

    func matchedCandidateCount(
        catalogSongs: [SubsonicSong],
        localPlayedSongIDs: Set<String>,
        historyItems: [ListeningHistoryItem],
        excludedSongIDs: Set<String>
    ) -> Int {
        guard let entries = payload?.entries, !entries.isEmpty else { return 0 }
        let historyDates = Dictionary(
            historyItems.map { ($0.id, $0.lastPlayedAt) },
            uniquingKeysWith: max
        )
        return AppleReunionEngine.matchCandidates(
            entries: entries,
            catalogSongs: catalogSongs,
            localPlayedSongIDs: localPlayedSongIDs,
            historyLastPlayedDates: historyDates,
            importMaxDate: payload?.dateRange?.max,
            excludedSongIDs: excludedSongIDs,
            rejectedSongIDs: rejectedSongIDs
        ).count
    }

    @discardableResult
    func syncIfEligible(
        settings: AppSettings,
        activeServerURL: String?,
        account: String,
        isDemoMode: Bool,
        force: Bool = false
    ) async -> Bool {
        guard !isDemoMode, !account.isEmpty else { return false }
        if activeAccount != account { activate(account: account) }
        if !force {
            guard settings.appleReunionEnabled else { return false }
            if let last = lastAutoSyncCheckAt, Date().timeIntervalSince(last) < 600 {
                return hasImportedData
            }
        }
        guard !NASRouteManager.shared.companionCandidates(
            settings: settings,
            activeNavidromeURL: activeServerURL
        ).isEmpty else {
            if force {
                lastErrorMessage = "未找到可用的 NAS 伴侣服务地址，请先在「账号与连接通道」确认连接。"
            }
            return false
        }
        lastAutoSyncCheckAt = Date()
        do {
            let (_, http, reachableCandidate) = try await NASRouteManager.shared.executeCompanionRequest(
                path: "api/v1/reunion/manifest",
                method: "GET",
                settings: settings,
                activeNavidromeURL: activeServerURL,
                transport: transport
            )
            guard (200...299).contains(http.statusCode) else {
                if force {
                    lastErrorMessage = http.statusCode == 401
                        ? "NAS 校验令牌不匹配（HTTP 401）"
                        : "同步旧歌名单失败（HTTP \(http.statusCode)）"
                }
                return false
            }
            return await sync(
                baseURL: reachableCandidate.url,
                token: settings.analyticsToken,
                account: account
            )
        } catch {
            if force {
                lastErrorMessage = "连接 NAS 同步旧歌名单失败：\(error.localizedDescription)"
            }
            return false
        }
    }

    @discardableResult
    func sync(
        baseURL: URL,
        token: String,
        account: String
    ) async -> Bool {
        guard !account.isEmpty else { return false }
        if activeAccount != account { activate(account: account) }
        if let existing = syncTask {
            return await existing.value
        }

        isSyncing = true
        lastErrorMessage = nil
        lastStatusMessage = "正在从 NAS 获取旧歌重逢名单…"

        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            defer {
                if self.activeAccount == account {
                    self.isSyncing = false
                    self.syncTask = nil
                }
            }
            do {
                let manifestData = try await fetchData(
                    url: baseURL.appendingPathComponent("api/v1/reunion/manifest"),
                    token: token
                )
                try Task.checkCancellation()
                guard self.activeAccount == account else { return false }

                let manifest = try JSONDecoder().decode(AppleReunionPayload.self, from: manifestData)
                guard manifest.status == "ok", let snapshotID = manifest.snapshotID, !snapshotID.isEmpty else {
                    self.lastStatusMessage = "NAS 尚未导入 Apple Music 播放历史，请先在数据看板上传。"
                    return false
                }

                if let current = self.payload,
                   current.snapshotID == snapshotID,
                   !(current.entries ?? []).isEmpty {
                    let now = Date()
                    self.lastSyncedAt = now
                    self.defaults.set(now, forKey: self.syncedAtKey(for: account))
                    self.lastStatusMessage = "旧歌名单已是最新（\(current.entries?.count ?? 0) 首摘要）"
                    return true
                }

                let entriesData = try await fetchData(
                    url: baseURL.appendingPathComponent("api/v1/reunion/entries"),
                    token: token
                )
                try Task.checkCancellation()
                guard self.activeAccount == account else { return false }

                let fullPayload = try JSONDecoder().decode(AppleReunionPayload.self, from: entriesData)
                guard fullPayload.status == "ok", let entries = fullPayload.entries, !entries.isEmpty else {
                    self.lastStatusMessage = "NAS 中的旧歌名单为空。"
                    return false
                }

                self.payload = fullPayload
                self.dailyShelfDateKey = ""
                self.dailyShelfSongIDs = []
                self.dailyShelfSlotKinds = [:]
                self.persistLocalState(for: account)
                let now = Date()
                self.lastSyncedAt = now
                self.defaults.set(now, forKey: self.syncedAtKey(for: account))
                self.lastStatusMessage = "已同步 \(entries.count) 首跨日旧歌摘要"
                self.stateRevision &+= 1
                return true
            } catch is CancellationError {
                return false
            } catch {
                guard self.activeAccount == account else { return false }
                self.lastErrorMessage = error.localizedDescription
                self.lastStatusMessage = self.hasImportedData
                    ? "本次同步失败，继续使用上次缓存。"
                    : "同步失败，请稍后重试。"
                return false
            }
        }
        syncTask = task
        return await task.value
    }

    // MARK: - Helpers & Disk Persistence

    private func resetInMemoryState() {
        payload = nil
        rejectedSongIDs = []
        exposedDatesBySongID = [:]
        dailyShelfDateKey = ""
        dailyShelfSongIDs = []
        dailyShelfSlotKinds = [:]
        lastSyncedAt = nil
        lastErrorMessage = nil
        lastStatusMessage = nil
    }

    private func pruneOldExposures(before cutoff: Date) {
        exposedDatesBySongID = exposedDatesBySongID.filter { $0.value >= cutoff }
    }

    private func fetchData(url: URL, token: String) async throws -> Data {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            req.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await transport.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw NSError(
                domain: "AppleReunionStore",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "NAS 令牌验证失败（HTTP \(http.statusCode)）。"]
            )
        }
        guard (200...299).contains(http.statusCode) else {
            throw NSError(
                domain: "AppleReunionStore",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "NAS 返回异常状态（HTTP \(http.statusCode)）。"]
            )
        }
        return data
    }

    private func loadLocalState(for account: String) {
        let url = accountFileURL(for: account)
        guard let data = try? Data(contentsOf: url) else {
            resetInMemoryState()
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode(LocalAccountState.self, from: data) else {
            resetInMemoryState()
            return
        }
        payload = decoded.payload
        rejectedSongIDs = Set(decoded.rejectedSongIDs)
        exposedDatesBySongID = decoded.exposedDatesBySongID
        dailyShelfDateKey = decoded.dailyShelfDateKey ?? ""
        dailyShelfSongIDs = decoded.dailyShelfSongIDs
        dailyShelfSlotKinds = (decoded.dailyShelfSlotKinds ?? [:]).compactMapValues(AppleReunionPick.SlotKind.init(rawValue:))
    }

    private func persistLocalState(for account: String) {
        let state = LocalAccountState(
            payload: payload,
            rejectedSongIDs: Array(rejectedSongIDs).sorted(),
            exposedDatesBySongID: exposedDatesBySongID,
            dailyShelfDateKey: dailyShelfDateKey.isEmpty ? nil : dailyShelfDateKey,
            dailyShelfSongIDs: dailyShelfSongIDs,
            dailyShelfSlotKinds: dailyShelfSlotKinds.mapValues(\.rawValue)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(state) else { return }
        try? FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        try? data.write(to: accountFileURL(for: account), options: .atomic)
    }

    private func accountFileURL(for account: String) -> URL {
        let digest = SHA256.hash(data: Data(account.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return rootDirectory.appendingPathComponent("\(digest).json")
    }

    private func syncedAtKey(for account: String) -> String {
        let digest = SHA256.hash(data: Data(account.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return "reunion.lastSyncedAt.v1." + digest
    }
}
