import Foundation

/// A snapshot per request. The ranker never touches the network or mutates the queue.
nonisolated struct RadioContext: Sendable {
    let seed: NowPlayingSong?
    let recent: [NowPlayingSong]
    let avoidIDs: Set<String>
    let tags: [String: RadioTag]
    let salt: UInt64
    static let version = "local-v2"

    init(seed: NowPlayingSong?, recent: [NowPlayingSong], avoidIDs: Set<String>,
         tags: [String: RadioTag] = [:], salt: UInt64 = .random(in: .min ... .max)) {
        self.seed = seed
        self.recent = Array(recent.suffix(5))
        self.avoidIDs = avoidIDs
        self.tags = tags
        self.salt = salt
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

    func intentBonus(for song: SubsonicSong) -> Double {
        var hash = salt
        for byte in song.id.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        // Small, stable per-request variation, never a final shuffle.
        var bonus = Double((hash ^ (hash >> 32)) % 1000) / 100
        if !song.artist.isEmpty && recent.contains(where: { Self.artistsOverlap($0.artist, song.artist) }) { bonus += 8 }
        if let style = song.genre?.lowercased(), !style.isEmpty,
           recent.contains(where: { $0.genre?.lowercased() == style }) { bonus += 7 }
        if let seed {
            bonus += transition(from: seed.id, artist: seed.artist, genre: seed.genre, bpm: seed.bpm, to: song) * 0.5
        }
        return bonus
    }

    private func transition(from id: String, artist: String, genre: String?, bpm: Int?, to song: SubsonicSong) -> Double {
        var bonus = 0.0
        if let genre, !genre.isEmpty, song.genre?.lowercased() == genre.lowercased() { bonus += 14 }
        if let bpm, let next = song.bpm, (30...260).contains(bpm), (30...260).contains(next) {
            let difference = abs(bpm - next)
            bonus += difference <= 12 ? 12 : (difference <= 25 ? 5 : -4)
        }
        if let first = tags[id], let second = tags[song.id] {
            if first.mood != "unknown", first.mood == second.mood { bonus += 9 }
            if first.energy != "unknown", first.energy == second.energy { bonus += 4 }
        }
        if Self.artistsOverlap(artist, song.artist) { bonus -= 65 }
        return bonus
    }

    func sequence(_ ranked: [ScoredSong], behavior: [String: PlaybackBehaviorSummary],
                  favoriteIDs: Set<String>, now: Date, limit: Int) -> [PersonalizedRecommendation] {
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
                    score += transition(from: last.id, artist: last.artist, genre: last.genre, bpm: last.bpm, to: song)
                } else if let seed {
                    score += transition(from: seed.id, artist: seed.artist, genre: seed.genre, bpm: seed.bpm, to: song)
                }
                let artistKey = Self.primaryArtistKey(song.artist)
                if !artistKey.isEmpty, counts[artistKey, default: 0] >= 2 { score -= 200 }
                let isKnown = favoriteIDs.contains(song.id) || behavior[song.id]?.hasPositiveSignal == true
                switch result.count % 5 {
                case 0: if isKnown { score += 24 }
                case 2: if !isKnown { score += 100 }
                case 4:
                    if let lastPlay = behavior[song.id]?.lastPlayedAt,
                       now.timeIntervalSince(lastPlay) > 21 * 86_400 { score += 55 }
                default: break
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
