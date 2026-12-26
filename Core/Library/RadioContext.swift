import Foundation

/// Zero-latency local acoustic steering presets for Heartbeat Mode (M4).
/// Adjusts AudioMuse vector + tempo/energy + novelty weighting without any network round-trip.
nonisolated enum HeartbeatSteerMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case flow
    case chill
    case energy
    case fresh

    var id: String { rawValue }

    var title: String {
        switch self {
        case .flow: "顺着当前"
        case .chill: "深夜舒缓"
        case .energy: "能量律动"
        case .fresh: "多点新面孔"
        }
    }

    var subtitle: String {
        switch self {
        case .flow: "顺着这首听"
        case .chill: "轻柔慢节奏"
        case .energy: "轻快有律动"
        case .fresh: "换点新鲜感"
        }
    }

    var systemImage: String {
        switch self {
        case .flow: "sparkles"
        case .chill: "moon.stars.fill"
        case .energy: "bolt.fill"
        case .fresh: "safari.fill"
        }
    }
}

/// Coarse script/language family used as a soft cohesion signal during continuous listening.
nonisolated enum TrackLanguageFamily: Equatable, Hashable, Sendable {
    case chinese
    case japanese
    case korean
    case latin
    case unknown
}

/// Immutable candidate scoring knobs used to run zero-impact Tesla-style shadow experiments
/// alongside production `local-v3` without ever mutating playback queues.
nonisolated struct RadioShadowPolicy: Equatable, Hashable, Sendable {
    let experimentID: String
    let displayName: String
    /// Number of recent session tracks inspected for cross-round artist fatigue (0 = disabled).
    let artistCooldownWindow: Int
    /// Minimum prior appearances inside `artistCooldownWindow` before gentle penalty applies.
    let artistCooldownThreshold: Int
    /// Points subtracted per appearance at or above `artistCooldownThreshold`.
    let artistCooldownStepPenalty: Double
    /// Additional gentle nudge if a cooling artist is considered for a 2nd slot in the same round.
    let artistCooldownSecondSlotPenalty: Double
    /// Hard cap on cross-round penalty so beloved artists are never banned.
    let artistCooldownMaxPenalty: Double

    /// Production baseline — zero cooldown penalty, bit-for-bit identical to shipping `local-v3`.
    static let production = RadioShadowPolicy(
        experimentID: "production",
        displayName: "现网正式版 (local-v3)",
        artistCooldownWindow: 0,
        artistCooldownThreshold: Int.max,
        artistCooldownStepPenalty: 0,
        artistCooldownSecondSlotPenalty: 0,
        artistCooldownMaxPenalty: 0
    )

    /// Experiment #1: Gentle cross-round artist cooldown during multi-hour sessions.
    static let artistCooldownV1 = RadioShadowPolicy(
        experimentID: "artist_cooldown_v1",
        displayName: "长听跨轮歌手降温 v1",
        artistCooldownWindow: 24,
        artistCooldownThreshold: 2,
        artistCooldownStepPenalty: 6.0,
        artistCooldownSecondSlotPenalty: 10.0,
        artistCooldownMaxPenalty: 18.0
    )

    var isEnabled: Bool {
        artistCooldownWindow > 0 && (artistCooldownStepPenalty > 0 || artistCooldownSecondSlotPenalty > 0)
    }

    func penalty(priorSessionCount: Int, currentRoundCount: Int) -> Double {
        guard isEnabled, priorSessionCount >= artistCooldownThreshold else { return 0 }
        let excess = priorSessionCount - artistCooldownThreshold + 1
        var total = min(artistCooldownMaxPenalty, Double(excess) * artistCooldownStepPenalty)
        if currentRoundCount >= 1 {
            total += artistCooldownSecondSlotPenalty
        }
        return total
    }
}

/// A snapshot per request. The ranker never touches the network or mutates the queue.
nonisolated struct RadioContext: Sendable {
    let seed: NowPlayingSong?
    let recent: [NowPlayingSong]
    /// Deeper rolling window of recent session tracks (up to 24) used exclusively by shadow/candidate policies.
    let sessionHistory: [NowPlayingSong]
    let avoidIDs: Set<String>
    let tags: [String: RadioTag]
    let museSnapshot: MuseFeatureSnapshot?
    let steerMode: HeartbeatSteerMode
    let shadowPolicy: RadioShadowPolicy
    let salt: UInt64
    static let version = "local-v2"
    static let acousticVersion = "local-v3"

    init(seed: NowPlayingSong?, recent: [NowPlayingSong], avoidIDs: Set<String>,
         tags: [String: RadioTag] = [:], museSnapshot: MuseFeatureSnapshot? = nil,
         steerMode: HeartbeatSteerMode = .flow,
         shadowPolicy: RadioShadowPolicy = .production,
         salt: UInt64 = .random(in: .min ... .max)) {
        self.seed = seed
        self.recent = Array(recent.suffix(5))
        self.sessionHistory = Array(recent.suffix(24))
        self.avoidIDs = avoidIDs
        self.tags = tags
        self.museSnapshot = museSnapshot
        self.steerMode = steerMode
        self.shadowPolicy = shadowPolicy
        self.salt = salt
    }

    /// Evaluates how well a track fits the `深夜舒缓` steering preset (0...1).
    static func chillFit(
        bpm: Double?,
        energyPct: Double?,
        moods: [String]?,
        vibes: MuseTrackVibes? = nil
    ) -> Double? {
        var sum = 0.0
        var weight = 0.0
        if let bpm, (30...260).contains(bpm) {
            let s: Double
            if bpm <= 92 {
                s = 1.0
            } else if bpm <= 130 {
                s = max(0.1, 1.0 - (bpm - 92.0) / 42.0)
            } else {
                s = 0.05
            }
            sum += s * 1.1
            weight += 1.1
        }
        if let energyPct {
            let clamped = min(max(energyPct, 0), 1)
            let s = clamped <= 0.36 ? 1.0 : max(0.05, 1.0 - (clamped - 0.36) / 0.64)
            sum += s * 1.3
            weight += 1.3
        }
        if let vibes {
            var vibeSum = 0.0
            var vibeWeight = 0.0
            if let r = vibes.relaxed {
                let s = min(max((r - 0.25) / 0.55, 0), 1)
                vibeSum += s * 1.0
                vibeWeight += 1.0
            }
            if let a = vibes.aggressive {
                let s = min(max((0.75 - a) / 0.55, 0), 1)
                vibeSum += s * 0.7
                vibeWeight += 0.7
            }
            if let p = vibes.party {
                let s = min(max((0.75 - p) / 0.55, 0), 1)
                vibeSum += s * 0.6
                vibeWeight += 0.6
            }
            if vibeWeight > 0 {
                sum += (vibeSum / vibeWeight) * 1.4
                weight += 1.4
            }
        }
        if let moods, !moods.isEmpty {
            let lowered = moods.map { $0.lowercased() }
            let calmTerms = ["calm", "relax", "sad", "acoustic", "ambient", "chill", "mellow", "soft", "melancholic", "ballad", "quiet"]
            let loudTerms = ["aggressive", "party", "energetic", "dance", "metal", "electronic"]
            if lowered.contains(where: { m in calmTerms.contains(where: { m.contains($0) }) }) {
                sum += 0.55
                weight += 0.55
            } else if lowered.contains(where: { m in loudTerms.contains(where: { m.contains($0) }) }) {
                weight += 0.55
            }
        }
        guard weight > 0 else { return nil }
        return min(max(sum / weight, 0), 1)
    }

    /// Evaluates how well a track fits the `能量律动` steering preset (0...1).
    static func energyFit(
        bpm: Double?,
        energyPct: Double?,
        moods: [String]?,
        vibes: MuseTrackVibes? = nil
    ) -> Double? {
        var sum = 0.0
        var weight = 0.0
        if let bpm, (30...260).contains(bpm) {
            let s: Double
            if bpm >= 118 {
                s = 1.0
            } else if bpm >= 84 {
                s = 0.25 + 0.75 * ((bpm - 84.0) / 34.0)
            } else {
                s = 0.1
            }
            sum += s * 1.1
            weight += 1.1
        }
        if let energyPct {
            let clamped = min(max(energyPct, 0), 1)
            let s = clamped >= 0.65 ? 1.0 : max(0.08, clamped / 0.65)
            sum += s * 1.3
            weight += 1.3
        }
        if let vibes {
            var vibeSum = 0.0
            var vibeWeight = 0.0
            if let d = vibes.danceable {
                let s = min(max((d - 0.25) / 0.55, 0), 1)
                vibeSum += s * 1.0
                vibeWeight += 1.0
            }
            if let p = vibes.party {
                let s = min(max((p - 0.25) / 0.55, 0), 1)
                vibeSum += s * 0.85
                vibeWeight += 0.85
            }
            if let h = vibes.happy {
                let s = min(max((h - 0.25) / 0.55, 0), 1)
                vibeSum += s * 0.55
                vibeWeight += 0.55
            }
            if vibeWeight > 0 {
                sum += (vibeSum / vibeWeight) * 1.4
                weight += 1.4
            }
        }
        if let moods, !moods.isEmpty {
            let lowered = moods.map { $0.lowercased() }
            let hypeTerms = ["energetic", "happy", "party", "dance", "upbeat", "aggressive", "electronic", "rock", "groovy", "funk"]
            let slowTerms = ["sad", "calm", "ambient", "sleep", "melancholic"]
            if lowered.contains(where: { m in hypeTerms.contains(where: { m.contains($0) }) }) {
                sum += 0.55
                weight += 0.55
            } else if lowered.contains(where: { m in slowTerms.contains(where: { m.contains($0) }) }) {
                weight += 0.55
            }
        }
        guard weight > 0 else { return nil }
        return min(max(sum / weight, 0), 1)
    }

    /// Prevents abrupt emotional whiplash (e.g. sad -> party) across consecutive Heartbeat tracks.
    static func vibeCohesionBonus(
        last: MuseTrackVibes?,
        seed: MuseTrackVibes?,
        candidate: MuseTrackVibes?,
        steerMode: HeartbeatSteerMode
    ) -> Double {
        guard let candidate else { return 0 }
        let lastSim = last.flatMap { MuseTrackVibes.similarity($0, candidate) }
        let seedSim = seed.flatMap { MuseTrackVibes.similarity($0, candidate) }
        let blended: Double
        switch (lastSim, seedSim) {
        case let (l?, s?): blended = 0.65 * l + 0.35 * s
        case let (l?, nil): blended = l
        case let (nil, s?): blended = s
        case (nil, nil): return 0
        }
        let swing: Double = steerMode == .flow ? 14.0 : 9.0
        return (blended - 0.55) * swing
    }

    /// Subtle circle-of-fifths key bonus so Crossfade transitions sound harmonically smooth.
    static func harmonicKeyBonus(lastKey: String?, candidateKey: String?) -> Double {
        guard let dist = MuseFeatureSnapshot.harmonicDistance(from: lastKey, to: candidateKey) else {
            return 0
        }
        switch dist {
        case 0: return 3.5
        case 1: return 2.2
        case 2: return 0.8
        default: return 0
        }
    }

    static func steerBonus(
        mode: HeartbeatSteerMode,
        feature: MuseTrackFeature?,
        calibratedVibes: MuseTrackVibes? = nil,
        songBPM: Int?,
        summary: PlaybackBehaviorSummary?,
        isFavorite: Bool,
        now: Date
    ) -> Double {
        let effectiveBPM = feature?.bpm ?? songBPM.map(Double.init)
        let effectiveVibes = calibratedVibes ?? feature?.vibes
        switch mode {
        case .flow:
            return 0
        case .chill:
            guard let fit = chillFit(bpm: effectiveBPM, energyPct: feature?.energyPct, moods: feature?.mood, vibes: effectiveVibes) else {
                return 0
            }
            return (fit - 0.45) * 62.0
        case .energy:
            guard let fit = energyFit(bpm: effectiveBPM, energyPct: feature?.energyPct, moods: feature?.mood, vibes: effectiveVibes) else {
                return 0
            }
            return (fit - 0.45) * 62.0
        case .fresh:
            let plays = summary?.playCount ?? 0
            if plays == 0 && !isFavorite {
                return 38.0
            }
            if plays <= 1 && !isFavorite {
                return 20.0
            }
            if let lastPlayed = summary?.lastPlayedAt,
               now.timeIntervalSince(lastPlayed) >= 30 * 86_400 {
                return 22.0
            }
            if plays >= 5 {
                return -16.0
            }
            return 0
        }
    }

    /// Generates a concise, natural listener-friendly reason tag for an upcoming Heartbeat track.
    static func acousticReasonBadge(
        for song: SubsonicSong,
        feature: MuseTrackFeature?,
        calibratedVibes: MuseTrackVibes? = nil,
        similarity: Double?,
        steerMode: HeartbeatSteerMode,
        summary: PlaybackBehaviorSummary?,
        isFavorite: Bool,
        fallbackReason: RecommendationReason,
        now: Date,
        seedFeature: MuseTrackFeature? = nil
    ) -> String {
        let bpmInt = (feature?.bpm ?? song.bpm.map(Double.init)).flatMap {
            (30...260).contains($0) ? Int($0.rounded()) : nil
        }
        let plays = summary?.playCount ?? 0
        let effectiveVibes = calibratedVibes ?? feature?.vibes

        switch steerMode {
        case .chill:
            if let r = effectiveVibes?.relaxed, r >= 0.78 {
                return "安静放松"
            }
            if let bpmInt, bpmInt <= 96 {
                return "轻柔舒缓"
            }
            if let e = feature?.energyPct, e <= 0.42 {
                return "深夜放松"
            }
            return "柔和过渡"
        case .energy:
            if let d = effectiveVibes?.danceable, d >= 0.78 {
                return "律动感强"
            }
            if let bpmInt, bpmInt >= 112 {
                return "轻快有律动"
            }
            if let e = feature?.energyPct, e >= 0.60 {
                return "节奏感强"
            }
            return "律动衔接"
        case .fresh:
            if plays == 0 && !isFavorite {
                return "还没听过"
            }
            if let lastPlayed = summary?.lastPlayedAt,
               now.timeIntervalSince(lastPlayed) >= 21 * 86_400 {
                return "很久没听"
            }
            return "少听精选"
        case .flow:
            if let sim = similarity, sim >= 0.50 {
                if let dist = MuseFeatureSnapshot.harmonicDistance(from: seedFeature?.key, to: feature?.key), dist <= 1 {
                    return "和声顺滑"
                }
                return "听感很接近"
            }
            if bpmInt != nil {
                return "节奏合拍"
            }
            return fallbackReason.shortTag
        }
    }

    var effectiveVersion: String {
        museSnapshot != nil ? Self.acousticVersion : Self.version
    }

    static func compositeV3Score(
        preference: Double,
        similarity: Double,
        recent: Double,
        tempoEnergy: Double,
        freshness: Double,
        timeOfDay: Double
    ) -> Double {
        (0.30 * preference
         + 0.25 * similarity
         + 0.15 * recent
         + 0.15 * tempoEnergy
         + 0.10 * freshness
         + 0.05 * timeOfDay) * 100.0
    }

    static func percentileRanks(_ values: [Double?]) -> [Double] {
        let valid = values.compactMap { $0 }.sorted()
        guard valid.count > 1 else {
            return Array(repeating: 0.5, count: values.count)
        }
        var firstIndex: [Double: Int] = [:]
        var lastIndex: [Double: Int] = [:]
        for (i, v) in valid.enumerated() {
            if firstIndex[v] == nil { firstIndex[v] = i }
            lastIndex[v] = i
        }
        let denom = Double(valid.count - 1)
        return values.map { val in
            guard let val, let lo = firstIndex[val], let hi = lastIndex[val] else { return 0.5 }
            return (Double(lo + hi) * 0.5) / denom
        }
    }

    /// Combines relative rank separation (for dense clusters) with min-max magnitude
    /// (so sparse acoustic twins keep a meaningful lead over unrelated tracks).
    static func normalizedSimilarity(_ values: [Double?]) -> [Double] {
        let valid = values.compactMap { $0 }
        guard valid.count > 1, let minV = valid.min(), let maxV = valid.max(), maxV - minV > 1e-6 else {
            return Array(repeating: 0.5, count: values.count)
        }
        let ranks = percentileRanks(values)
        let span = maxV - minV
        return zip(values, ranks).map { val, rank in
            guard let val else { return 0.5 }
            let scaled = (val - minV) / span
            return 0.5 * rank + 0.5 * scaled
        }
    }

    static func artistTokens(_ artist: String) -> Set<String> {
        Set(orderedArtistTokens(artist))
    }

    static func primaryArtistKey(_ artist: String) -> String {
        orderedArtistTokens(artist).first ?? artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func artistsOverlap(_ lhs: String, _ rhs: String) -> Bool {
        let left = artistTokens(lhs)
        let right = artistTokens(rhs)
        guard !left.isEmpty, !right.isEmpty else { return false }
        return !left.isDisjoint(with: right)
    }

    private static func orderedArtistTokens(_ artist: String) -> [String] {
        var normalized = artist.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return [] }
        for separator in [" feat. ", " ft. ", " featuring ", " with ", " x ", " × ",
                          "(feat.", "（feat.", "(ft.", "（ft.", "∕", "/", "、", "，", ",", "&", ";", "；"] {
            normalized = normalized.replacingOccurrences(of: separator, with: "\u{1f}")
        }
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "()（）[]"))
        var result: [String] = []
        var seen = Set<String>()
        for piece in normalized.components(separatedBy: "\u{1f}") {
            let token = piece.trimmingCharacters(in: trimSet)
            if !token.isEmpty, seen.insert(token).inserted {
                result.append(token)
            }
        }
        return result
    }

    static func recordingKey(_ song: SubsonicSong) -> String {
        recordingKey(artist: song.artist, title: song.title, id: song.id)
    }

    private static func recordingKey(artist: String, title: String, id: String) -> String {
        guard !artist.isEmpty, !title.isEmpty else { return id }
        var name = title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let suffixes = [
            "(live)", "（live）", "(remastered)", " - live", "（现场版）", "(现场版)",
            "(taylor's version)", "(deluxe)", "(deluxe edition)", "(acoustic)",
            "(explicit)", "(from the vault)"
        ]
        var stripped = true
        while stripped {
            stripped = false
            for suffix in suffixes where name.hasSuffix(suffix) {
                name.removeLast(suffix.count)
                name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                stripped = true
            }
        }
        return primaryArtistKey(artist) + "\u{1f}" + name
    }

    static func languageFamily(title: String, artist: String) -> TrackLanguageFamily {
        let titleLang = scriptFamily(of: title)
        let artistLang = scriptFamily(of: artist)
        switch titleLang {
        case .japanese, .korean, .chinese:
            return titleLang
        case .latin, .unknown:
            switch artistLang {
            case .japanese, .korean, .chinese:
                return artistLang
            case .latin:
                return .latin
            case .unknown:
                return titleLang
            }
        }
    }

    private static func scriptFamily(of text: String) -> TrackLanguageFamily {
        var hasKana = false
        var hasHangul = false
        var hasHan = false
        var hasLatin = false
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x309F).contains(v) || (0x30A0...0x30FF).contains(v)
                || (0x31F0...0x31FF).contains(v) || (0xFF66...0xFF9D).contains(v) {
                hasKana = true
            } else if (0xAC00...0xD7AF).contains(v) || (0x1100...0x11FF).contains(v)
                || (0x3130...0x318F).contains(v) {
                hasHangul = true
            } else if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v)
                || (0xF900...0xFAFF).contains(v) || (0x20000...0x2A6DF).contains(v) {
                hasHan = true
            } else if (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v)
                || (0x00C0...0x024F).contains(v) {
                hasLatin = true
            }
        }
        if hasKana { return .japanese }
        if hasHangul { return .korean }
        if hasHan { return .chinese }
        if hasLatin { return .latin }
        return .unknown
    }

    static func languageCohesionScore(
        reference: TrackLanguageFamily,
        candidate: TrackLanguageFamily
    ) -> Double {
        guard reference != .unknown, candidate != .unknown else { return 0.5 }
        return reference == candidate ? 1.0 : 0.0
    }

    /// Soft language-continuity adjustment (never a hard block, preserving ~20% cross-language discovery).
    static func languageCohesionBonus(
        last: TrackLanguageFamily?,
        seed: TrackLanguageFamily?,
        candidate: TrackLanguageFamily,
        steerMode: HeartbeatSteerMode
    ) -> Double {
        let lastScore = last.map { languageCohesionScore(reference: $0, candidate: candidate) }
        let seedScore = seed.map { languageCohesionScore(reference: $0, candidate: candidate) }
        let blended: Double
        switch (lastScore, seedScore) {
        case let (l?, s?): blended = 0.65 * l + 0.35 * s
        case let (l?, nil): blended = l
        case let (nil, s?): blended = s
        case (nil, nil): return 0.0
        }
        let maxSwing: Double
        switch steerMode {
        case .flow: maxSwing = 10.0
        case .chill, .energy: maxSwing = 7.0
        case .fresh: maxSwing = 5.0
        }
        return (blended - 0.5) * maxSwing
    }

    func intentBonus(for song: SubsonicSong) -> Double {
        var hash = salt
        for byte in song.id.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        // Small, stable per-request variation, never a final shuffle.
        var bonus = Double((hash ^ (hash >> 32)) % 1000) / 100
        if !song.artist.isEmpty && recent.contains(where: { Self.artistsOverlap($0.artist, song.artist) }) { bonus += 8 }
        if let style = song.genre?.lowercased(), !style.isEmpty,
           recent.contains(where: { $0.genre?.lowercased() == style }) { bonus += 7 }
        if let seed {
            bonus += transition(
                from: seed.id,
                title: seed.title,
                artist: seed.artist,
                genre: seed.genre,
                bpm: seed.bpm,
                to: song
            ) * 0.5
        }
        return bonus
    }

    private func transition(
        from id: String,
        title: String,
        artist: String,
        genre: String?,
        bpm: Int?,
        to song: SubsonicSong
    ) -> Double {
        var bonus = 0.0
        if let genre, !genre.isEmpty, song.genre?.lowercased() == genre.lowercased() { bonus += 14 }
        if let bpm, let next = song.bpm, (30...260).contains(bpm), (30...260).contains(next) {
            let difference = abs(bpm - next)
            bonus += difference <= 20 ? 8 : (difference <= 40 ? 4 : -2)
        }
        let refLang = Self.languageFamily(title: title, artist: artist)
        let candLang = Self.languageFamily(title: song.title, artist: song.artist)
        bonus += (Self.languageCohesionScore(reference: refLang, candidate: candLang) - 0.5) * 8.0
        if let first = tags[id], let second = tags[song.id] {
            if first.mood != "unknown", first.mood == second.mood { bonus += 9 }
            if first.energy != "unknown", first.energy == second.energy { bonus += 4 }
        }
        if Self.artistsOverlap(artist, song.artist) { bonus -= 65 }
        return bonus
    }

    func sequence(_ ranked: [ScoredSong], behavior: [String: PlaybackBehaviorSummary],
                  favoriteIDs: Set<String>, timeOfDayProfile: TimeOfDayAffinityProfile? = nil,
                  now: Date, limit: Int) -> [PersonalizedRecommendation] {
        let recentIDs = avoidIDs.union(recent.map(\.id))
        let seedKey = seed.map { Self.recordingKey(artist: $0.artist, title: $0.title, id: $0.id) }
        var seen = Set<String>()
        var fresh = [ScoredSong](), reserve = [ScoredSong]()
        for item in ranked {
            let song = item.song
            let key = Self.recordingKey(song)
            guard key != seedKey else { continue }
            let history = behavior[song.id]
            let tired = history?.isCoolingDown(at: now) == true
            if recentIDs.contains(song.id) || tired || now.timeIntervalSince(history?.lastPlayedAt ?? .distantPast) < 6 * 3600 {
                reserve.append(item)
            } else if seen.insert(key).inserted {
                fresh.append(item)
            }
        }
        // Never resurrect a user-muted track. Only relax recent history for exhausted libraries.
        if fresh.isEmpty {
            fresh = reserve.filter { seen.insert(Self.recordingKey($0.song)).inserted }
        }
        guard !fresh.isEmpty else { return [] }

        if let muse = museSnapshot,
           fresh.contains(where: { muse.trustedFeature(for: $0.song) != nil }) {
            return sequenceV3(
                fresh: fresh,
                muse: muse,
                behavior: behavior,
                favoriteIDs: favoriteIDs,
                timeOfDayProfile: timeOfDayProfile,
                now: now,
                limit: limit
            )
        }

        // Bound sequential scoring for large libraries while keeping discovery candidates.
        var pool = Array(fresh.prefix(180))
        pool += fresh.dropFirst(180).lazy.filter { behavior[$0.song.id]?.hasPositiveSignal != true && !favoriteIDs.contains($0.song.id) }.prefix(40)
        var result = [PersonalizedRecommendation]()
        var counts = [String: Int]()
        while result.count < limit && !pool.isEmpty {
            let last = result.last?.song
            var best = 0
            var bestScore = -Double.infinity
            for (i, item) in pool.enumerated() {
                let song = item.song
                var score = item.score
                if let last {
                    score += transition(from: last.id, title: last.title, artist: last.artist, genre: last.genre, bpm: last.bpm, to: song)
                } else if let seed {
                    score += transition(from: seed.id, title: seed.title, artist: seed.artist, genre: seed.genre, bpm: seed.bpm, to: song)
                }
                let artistKey = Self.primaryArtistKey(song.artist)
                if !artistKey.isEmpty, counts[artistKey, default: 0] >= 2 { score -= 200 }
                score += Self.steerBonus(
                    mode: steerMode,
                    feature: nil,
                    songBPM: song.bpm,
                    summary: behavior[song.id],
                    isFavorite: favoriteIDs.contains(song.id),
                    now: now
                )
                let isKnown = favoriteIDs.contains(song.id) || behavior[song.id]?.hasPositiveSignal == true
                if steerMode == .fresh {
                    if !isKnown { score += 52 }
                } else {
                    switch result.count % 5 {
                    case 0: if isKnown { score += 24 }
                    case 2: if !isKnown { score += 100 }
                    case 4:
                        if let summary = behavior[song.id],
                           PersonalizedRecommendationEngine.isProvenRevisitClassic(
                               summary,
                               isFavorite: favoriteIDs.contains(song.id)
                           ),
                           let lastPlay = summary.lastPlayedAt,
                           now.timeIntervalSince(lastPlay) > 21 * 86_400 { score += 55 }
                    default: break
                    }
                }
                if score > bestScore { best = i; bestScore = score }
            }
            let selected = pool.remove(at: best)
            let selectedKey = Self.primaryArtistKey(selected.song.artist)
            if !selectedKey.isEmpty { counts[selectedKey, default: 0] += 1 }
            result.append(PersonalizedRecommendation(song: selected.song, reason: selected.reason, score: bestScore))
        }
        return result
    }

    private func tieBreaker(for songID: String) -> Double {
        var hash = salt
        for byte in songID.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        return Double((hash ^ (hash >> 32)) % 1000) / 1000.0
    }

    private func sequenceV3(
        fresh: [ScoredSong],
        muse: MuseFeatureSnapshot,
        behavior: [String: PlaybackBehaviorSummary],
        favoriteIDs: Set<String>,
        timeOfDayProfile: TimeOfDayAffinityProfile?,
        now: Date,
        limit: Int
    ) -> [PersonalizedRecommendation] {
        // Dual recall: preference top 180 + up to 40 discovery + up to 40 whole-library acoustic neighbors.
        var pool = Array(fresh.prefix(180))
        pool += fresh.dropFirst(180).lazy.filter {
            behavior[$0.song.id]?.hasPositiveSignal != true && !favoriteIDs.contains($0.song.id)
        }.prefix(40)

        var poolIDs = Set(pool.map(\.song.id))
        let recallAnchor: MuseTrackFeature? = seed.flatMap { muse.trustedFeature(for: $0) }
            ?? fresh.lazy.compactMap { muse.trustedFeature(for: $0.song) }.first
        if let recallAnchor {
            let freshByID = Dictionary(uniqueKeysWithValues: fresh.map { ($0.song.id, $0) })
            let acousticIDs = muse.topSimilarSongIDs(
                to: recallAnchor,
                among: fresh.map(\.song),
                excludedIDs: poolIDs,
                limit: 40
            )
            for id in acousticIDs {
                if let item = freshByID[id], poolIDs.insert(id).inserted {
                    pool.append(item)
                }
            }
        }

        // Whole-library acoustic steering recall so Chill / Energy / Fresh can surface
        // strong matches from the entire NAS catalog, not just the top-180 preference slice.
        if steerMode != .flow {
            let extraScored: [(item: ScoredSong, boost: Double)] = fresh.compactMap { item in
                guard !poolIDs.contains(item.song.id) else { return nil }
                let f = muse.trustedFeature(for: item.song)
                let boost = Self.steerBonus(
                    mode: steerMode,
                    feature: f,
                    calibratedVibes: f.flatMap { muse.calibratedVibes(for: $0) },
                    songBPM: item.song.bpm,
                    summary: behavior[item.song.id],
                    isFavorite: favoriteIDs.contains(item.song.id),
                    now: now
                )
                guard boost > 8 else { return nil }
                return (item, boost)
            }
            .sorted { lhs, rhs in
                if lhs.boost != rhs.boost { return lhs.boost > rhs.boost }
                return lhs.item.song.id < rhs.item.song.id
            }
            for entry in extraScored.prefix(80) where poolIDs.insert(entry.item.song.id).inserted {
                pool.append(entry.item)
            }
        }

        // Static per-candidate normalized signals (use pure preferenceScore so random intentBonus hash never inflates into 30pt noise).
        let prefRanks = Self.percentileRanks(pool.map { Optional($0.preferenceScore) })
        var prefByID = [String: Double](minimumCapacity: pool.count)
        var recentByID = [String: Double](minimumCapacity: pool.count)
        var freshnessByID = [String: Double](minimumCapacity: pool.count)
        var todByID = [String: Double](minimumCapacity: pool.count)
        var featureByID = [String: MuseTrackFeature](minimumCapacity: pool.count)

        for (idx, item) in pool.enumerated() {
            let song = item.song
            prefByID[song.id] = prefRanks[idx]
            if let f = muse.trustedFeature(for: song) {
                featureByID[song.id] = f
            }

            if recent.isEmpty {
                recentByID[song.id] = 0.5
            } else {
                let songGenre = song.genre?.lowercased()
                let matches = recent.filter { r in
                    let sameArtist = Self.artistsOverlap(r.artist, song.artist)
                    let sameGenre = songGenre != nil && !(songGenre!.isEmpty) && r.genre?.lowercased() == songGenre
                    return sameArtist || sameGenre
                }.count
                recentByID[song.id] = Double(matches) / Double(recent.count)
            }

            if let lastPlayed = behavior[song.id]?.lastPlayedAt {
                let days = max(0, now.timeIntervalSince(lastPlayed) / 86_400)
                freshnessByID[song.id] = min(1.0, days / 21.0)
            } else {
                freshnessByID[song.id] = 1.0
            }

            if let profile = timeOfDayProfile, !profile.isEmpty {
                let songAff = profile.songAffinities[song.id] ?? 0
                let artistLower = song.artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let artistAff = profile.artistAffinities[song.artist]
                    ?? profile.artistAffinities.first {
                        $0.key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == artistLower
                    }?.value ?? 0
                let combined = min(1.0, max(songAff, artistAff))
                todByID[song.id] = combined > 0 ? combined : 0.5
            } else {
                todByID[song.id] = 0.5
            }
        }

        let seedFeature = seed.flatMap { muse.trustedFeature(for: $0) }
        let seedBPM = seedFeature?.bpm ?? seed?.bpm.map(Double.init)
        let seedEnergyPct = seedFeature?.energyPct
        let seedLanguage = seed.map { Self.languageFamily(title: $0.title, artist: $0.artist) }
        var languageByID = [String: TrackLanguageFamily](minimumCapacity: pool.count)
        for item in pool {
            languageByID[item.song.id] = Self.languageFamily(title: item.song.title, artist: item.song.artist)
        }

        func pairTempoEnergy(
            refBPM: Double?,
            refEnergy: Double?,
            candBPM: Double?,
            candEnergy: Double?
        ) -> Double? {
            let bpmScore: Double? = {
                guard let b1 = refBPM, let b2 = candBPM,
                      (30...260).contains(b1), (30...260).contains(b2) else { return nil }
                let diff = abs(b1 - b2)
                return diff <= 15 ? 1.0 : max(0.35, 1.0 - (diff - 15.0) / 85.0)
            }()
            let energyScore: Double? = {
                guard let e1 = refEnergy, let e2 = candEnergy else { return nil }
                return max(0, min(1, 1.0 - abs(e1 - e2)))
            }()
            switch (bpmScore, energyScore) {
            case let (b?, e?): return 0.30 * b + 0.70 * e
            case let (b?, nil): return b
            case let (nil, e?): return e
            case (nil, nil): return nil
            }
        }

        var sessionArtistCounts = [String: Int]()
        if shadowPolicy.isEnabled {
            var seenIDs = Set<String>()
            for track in sessionHistory.suffix(shadowPolicy.artistCooldownWindow) {
                seenIDs.insert(track.id)
                let key = Self.primaryArtistKey(track.artist)
                if !key.isEmpty {
                    sessionArtistCounts[key, default: 0] += 1
                }
            }
            if let seed, !seenIDs.contains(seed.id) {
                let key = Self.primaryArtistKey(seed.artist)
                if !key.isEmpty {
                    sessionArtistCounts[key, default: 0] += 1
                }
            }
        }

        var result = [PersonalizedRecommendation]()
        var counts = [String: Int]()

        while result.count < limit && !pool.isEmpty {
            let bridgeArtist: String
            let lastFeature: MuseTrackFeature?
            let lastBPM: Double?
            let lastEnergyPct: Double?
            let lastLanguage: TrackLanguageFamily?
            if let last = result.last?.song {
                bridgeArtist = last.artist
                lastFeature = featureByID[last.id]
                lastBPM = lastFeature?.bpm ?? last.bpm.map(Double.init)
                lastEnergyPct = lastFeature?.energyPct
                lastLanguage = languageByID[last.id] ?? Self.languageFamily(title: last.title, artist: last.artist)
            } else if let seed {
                bridgeArtist = seed.artist
                lastFeature = nil
                lastBPM = nil
                lastEnergyPct = nil
                lastLanguage = nil
            } else {
                bridgeArtist = ""
                lastFeature = nil
                lastBPM = nil
                lastEnergyPct = nil
                lastLanguage = nil
            }

            // Smooth consecutive transition (65% previous track) while anchoring to seed (35%) to prevent chain drift.
            let rawSims: [Double?] = pool.map { item in
                guard let cf = featureByID[item.song.id] else { return nil }
                switch (lastFeature, seedFeature) {
                case let (lf?, sf?):
                    guard let sLast = muse.cosineSimilarity(from: lf, to: cf),
                          let sSeed = muse.cosineSimilarity(from: sf, to: cf) else { return nil }
                    return 0.65 * sLast + 0.35 * sSeed
                case let (lf?, nil):
                    return muse.cosineSimilarity(from: lf, to: cf)
                case let (nil, sf?):
                    return muse.cosineSimilarity(from: sf, to: cf)
                case (nil, nil):
                    return nil
                }
            }
            let simScores = Self.normalizedSimilarity(rawSims)

            var best = 0
            var bestScore = -Double.infinity
            for (i, item) in pool.enumerated() {
                let song = item.song
                let cf = featureByID[song.id]
                let candBPM = cf?.bpm ?? song.bpm.map(Double.init)
                let candEnergy = cf?.energyPct

                let teLast = result.isEmpty ? nil : pairTempoEnergy(
                    refBPM: lastBPM,
                    refEnergy: lastEnergyPct,
                    candBPM: candBPM,
                    candEnergy: candEnergy
                )
                let teSeed = pairTempoEnergy(
                    refBPM: seedBPM,
                    refEnergy: seedEnergyPct,
                    candBPM: candBPM,
                    candEnergy: candEnergy
                )
                let tempoEnergy: Double = {
                    switch (teLast, teSeed) {
                    case let (l?, s?): return 0.65 * l + 0.35 * s
                    case let (l?, nil): return l
                    case let (nil, s?): return s
                    case (nil, nil): return 0.5
                    }
                }()

                var score = Self.compositeV3Score(
                    preference: prefByID[song.id] ?? 0.5,
                    similarity: simScores[i],
                    recent: recentByID[song.id] ?? 0.5,
                    tempoEnergy: tempoEnergy,
                    freshness: freshnessByID[song.id] ?? 1.0,
                    timeOfDay: todByID[song.id] ?? 0.5
                ) + tieBreaker(for: song.id)

                score += Self.steerBonus(
                    mode: steerMode,
                    feature: cf,
                    calibratedVibes: cf.flatMap { muse.calibratedVibes(for: $0) },
                    songBPM: song.bpm,
                    summary: behavior[song.id],
                    isFavorite: favoriteIDs.contains(song.id),
                    now: now
                )

                score += Self.languageCohesionBonus(
                    last: lastLanguage,
                    seed: seedLanguage,
                    candidate: languageByID[song.id] ?? Self.languageFamily(title: song.title, artist: song.artist),
                    steerMode: steerMode
                )

                score += Self.vibeCohesionBonus(
                    last: lastFeature.flatMap { muse.calibratedVibes(for: $0) },
                    seed: seedFeature.flatMap { muse.calibratedVibes(for: $0) },
                    candidate: cf.flatMap { muse.calibratedVibes(for: $0) },
                    steerMode: steerMode
                )

                score += Self.harmonicKeyBonus(
                    lastKey: lastFeature?.key ?? seedFeature?.key,
                    candidateKey: cf?.key
                )

                if !bridgeArtist.isEmpty, Self.artistsOverlap(bridgeArtist, song.artist) {
                    score -= 45
                }
                let artistKey = Self.primaryArtistKey(song.artist)
                let roundArtistCount = counts[artistKey, default: 0]
                if !artistKey.isEmpty, roundArtistCount >= 2 {
                    score -= 120
                }
                if shadowPolicy.isEnabled, !artistKey.isEmpty {
                    let priorCount = sessionArtistCounts[artistKey, default: 0]
                    score -= shadowPolicy.penalty(
                        priorSessionCount: priorCount,
                        currentRoundCount: roundArtistCount
                    )
                }

                let isKnown = favoriteIDs.contains(song.id) || behavior[song.id]?.hasPositiveSignal == true
                if steerMode == .fresh {
                    if !isKnown { score += 24 }
                } else {
                    switch result.count % 5 {
                    case 0:
                        // When starting fresh without a bridge seed, lead with a familiar track.
                        if isKnown && (result.count > 0 || seed == nil) { score += 12 }
                    case 2: if !isKnown { score += 28 }
                    case 4:
                        if let summary = behavior[song.id],
                           PersonalizedRecommendationEngine.isProvenRevisitClassic(
                               summary,
                               isFavorite: favoriteIDs.contains(song.id)
                           ),
                           let lastPlay = summary.lastPlayedAt,
                           now.timeIntervalSince(lastPlay) > 21 * 86_400 { score += 18 }
                    default: break
                    }
                }

                if score > bestScore { best = i; bestScore = score }
            }

            let selected = pool.remove(at: best)
            let selectedKey = Self.primaryArtistKey(selected.song.artist)
            if !selectedKey.isEmpty { counts[selectedKey, default: 0] += 1 }
            result.append(PersonalizedRecommendation(song: selected.song, reason: selected.reason, score: bestScore))
        }
        return result
    }
}

/// Pure comparison & metric builder for Tesla-style background shadow recommendation runs.
nonisolated enum RadioShadowEvaluator {
    static func buildRecord(
        policy: RadioShadowPolicy,
        prodEngine: String,
        steerMode: HeartbeatSteerMode,
        trigger: String,
        seed: NowPlayingSong?,
        sessionWindowSize: Int,
        candidateCount: Int,
        prodSongs: [SubsonicSong],
        shadowSongs: [SubsonicSong],
        prodReasons: [String: String],
        shadowReasons: [String: String],
        museSnapshot: MuseFeatureSnapshot?,
        elapsedMs: Double,
        now: Date = Date()
    ) -> ShadowEvaluationRecord {
        let seedFeature = seed.flatMap { museSnapshot?.trustedFeature(for: $0) }
        let prodSummaries = summarize(
            songs: prodSongs,
            reasons: prodReasons,
            seedFeature: seedFeature,
            museSnapshot: museSnapshot
        )
        let shadowSummaries = summarize(
            songs: shadowSongs,
            reasons: shadowReasons,
            seedFeature: seedFeature,
            museSnapshot: museSnapshot
        )
        let prodIDs = Set(prodSongs.map(\.id))
        let overlap = shadowSongs.filter { prodIDs.contains($0.id) }.count
        let replaced = max(0, prodSongs.count - overlap)

        return ShadowEvaluationRecord(
            id: UUID().uuidString,
            createdAt: now,
            experimentID: policy.experimentID,
            experimentName: policy.displayName,
            prodEngine: prodEngine,
            shadowEngine: "\(prodEngine)-shadow:\(policy.experimentID)",
            steerMode: steerMode.rawValue,
            trigger: trigger,
            seedSongID: seed?.id,
            seedTitle: seed?.title,
            seedArtist: seed?.artist,
            sessionWindowSize: sessionWindowSize,
            candidateCount: candidateCount,
            overlapCount: overlap,
            replacedCount: replaced,
            prodMetrics: computeMetrics(songs: prodSongs, summaries: prodSummaries, museSnapshot: museSnapshot),
            shadowMetrics: computeMetrics(songs: shadowSongs, summaries: shadowSummaries, museSnapshot: museSnapshot),
            prodTracks: prodSummaries,
            shadowTracks: shadowSummaries,
            elapsedMs: (elapsedMs * 10).rounded() / 10
        )
    }

    private static func summarize(
        songs: [SubsonicSong],
        reasons: [String: String],
        seedFeature: MuseTrackFeature?,
        museSnapshot: MuseFeatureSnapshot?
    ) -> [ShadowTrackSummary] {
        var prevFeature = seedFeature
        return songs.map { song in
            let feat = museSnapshot?.trustedFeature(for: song)
            let bpmValue = feat?.bpm.map { Int($0.rounded()) } ?? song.bpm
            let sim: Double? = {
                guard let feat, let museSnapshot else { return nil }
                if let ref = seedFeature ?? prevFeature {
                    return museSnapshot.cosineSimilarity(from: ref, to: feat).map {
                        ($0 * 1000).rounded() / 1000
                    }
                }
                return nil
            }()
            if let feat { prevFeature = feat }
            return ShadowTrackSummary(
                songID: song.id,
                title: song.title,
                artist: song.artist,
                album: song.album,
                bpm: bpmValue,
                acousticSimilarity: sim,
                reason: reasons[song.id]
            )
        }
    }

    private static func computeMetrics(
        songs: [SubsonicSong],
        summaries: [ShadowTrackSummary],
        museSnapshot: MuseFeatureSnapshot?
    ) -> ShadowRoundMetrics {
        var artistCounts = [String: Int]()
        var displayNameByKey = [String: String]()
        for song in songs {
            let key = RadioContext.primaryArtistKey(song.artist)
            let normalizedKey = key.isEmpty ? "unknown" : key
            artistCounts[normalizedKey, default: 0] += 1
            if displayNameByKey[normalizedKey] == nil {
                displayNameByKey[normalizedKey] = song.artist.isEmpty ? "未知歌手" : song.artist
            }
        }
        let topEntry = artistCounts.max { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            return lhs.key > rhs.key
        }
        let topCount = topEntry?.value ?? 0
        let topShare = songs.isEmpty ? 0 : (Double(topCount) / Double(songs.count) * 1000).rounded() / 1000

        var pairSims = [Double]()
        var bpmJumps = [Double]()
        var adjacentSameArtist = 0
        for idx in 1..<songs.count {
            let prev = songs[idx - 1]
            let curr = songs[idx]
            if RadioContext.artistsOverlap(prev.artist, curr.artist) {
                adjacentSameArtist += 1
            }
            if let museSnapshot,
               let f1 = museSnapshot.trustedFeature(for: prev),
               let f2 = museSnapshot.trustedFeature(for: curr),
               let sim = museSnapshot.cosineSimilarity(from: f1, to: f2) {
                pairSims.append(sim)
            }
            if let b1 = summaries[idx - 1].bpm, let b2 = summaries[idx].bpm,
               (30...260).contains(b1), (30...260).contains(b2) {
                bpmJumps.append(Double(abs(b2 - b1)))
            }
        }

        let avgSim: Double? = {
            let directSims = summaries.compactMap(\.acousticSimilarity)
            let pool = pairSims.isEmpty ? directSims : pairSims
            guard !pool.isEmpty else { return nil }
            let mean = pool.reduce(0, +) / Double(pool.count)
            return (mean * 1000).rounded() / 1000
        }()
        let avgBPMJump: Double? = {
            guard !bpmJumps.isEmpty else { return nil }
            let mean = bpmJumps.reduce(0, +) / Double(bpmJumps.count)
            return (mean * 10).rounded() / 10
        }()

        return ShadowRoundMetrics(
            trackCount: songs.count,
            uniqueArtistCount: artistCounts.count,
            topArtistName: topEntry.flatMap { displayNameByKey[$0.key] },
            topArtistCount: topCount,
            topArtistShare: topShare,
            avgAcousticSimilarity: avgSim,
            avgBPMJump: avgBPMJump,
            adjacentSameArtistCount: adjacentSameArtist
        )
    }
}
