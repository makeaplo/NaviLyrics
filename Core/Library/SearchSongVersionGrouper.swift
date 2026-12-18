import Foundation

/// Groups multiple versions of the same song by the same artist in search results
/// (e.g., original / Taylor's Version / 10 Minute Version / Movie edit / Live)
/// so listeners can distinguish versions before tapping.
nonisolated enum SearchSongVersionGrouper {
    struct VersionEntry: Identifiable, Equatable, Sendable {
        let song: SubsonicSong
        let originalIndex: Int
        let versionLabel: String
        let detailSubtitle: String

        var id: String { "\(song.id)-\(originalIndex)" }
    }

    enum DisplayItem: Identifiable, Equatable, Sendable {
        case single(song: SubsonicSong, originalIndex: Int)
        case group(id: String, baseTitle: String, artist: String, entries: [VersionEntry])

        var id: String {
            switch self {
            case let .single(song, index):
                return "single-\(song.id)-\(index)"
            case let .group(id, _, _, _):
                return "group-\(id)"
            }
        }
    }

    private struct ParsedTitle: Sendable {
        let baseTitle: String
        let qualifiers: [String]
    }

    private struct GroupKey: Hashable, Sendable {
        let normalizedTitle: String
        let normalizedArtist: String
    }

    static func group(_ songs: [SubsonicSong]) -> [DisplayItem] {
        guard !songs.isEmpty else { return [] }

        var buckets: [GroupKey: [(index: Int, song: SubsonicSong, parsed: ParsedTitle)]] = [:]
        var orderedKeys: [GroupKey] = []

        for (index, song) in songs.enumerated() {
            let parsed = parseTitleInternal(song.title)
            let key = GroupKey(
                normalizedTitle: normalizeForComparison(parsed.baseTitle),
                normalizedArtist: normalizeForComparison(song.artist)
            )
            if buckets[key] == nil {
                orderedKeys.append(key)
            }
            buckets[key, default: []].append((index, song, parsed))
        }

        var items: [DisplayItem] = []
        items.reserveCapacity(orderedKeys.count)

        for key in orderedKeys {
            guard let members = buckets[key], !members.isEmpty else { continue }
            if members.count == 1, let only = members.first {
                items.append(.single(song: only.song, originalIndex: only.index))
                continue
            }

            let displayBaseTitle = members
                .first { $0.parsed.qualifiers.isEmpty }?.parsed.baseTitle
                ?? members[0].parsed.baseTitle
            let displayArtist = members[0].song.artist
            let entries = buildVersionEntries(for: members)
            let groupID = "\(key.normalizedArtist)|\(key.normalizedTitle)|\(members[0].index)"
            items.append(
                .group(
                    id: groupID,
                    baseTitle: displayBaseTitle,
                    artist: displayArtist,
                    entries: entries
                )
            )
        }

        return items
    }

    // MARK: - Title Parsing

    static func parseTitle(_ rawTitle: String) -> (baseTitle: String, qualifiers: [String]) {
        let parsed = parseTitleInternal(rawTitle)
        return (parsed.baseTitle, parsed.qualifiers)
    }

    private static func parseTitleInternal(_ rawTitle: String) -> ParsedTitle {
        var remaining = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remaining.isEmpty else {
            return ParsedTitle(baseTitle: "", qualifiers: [])
        }

        var extractedReversed: [String] = []

        // 1. Peel trailing bracketed groups: (...), （...）, [...], 【...】
        let bracketPairs: [(open: Character, close: Character)] = [
            ("(", ")"),
            ("（", "）"),
            ("[", "]"),
            ("【", "】"),
        ]

        var keepPeeling = true
        while keepPeeling {
            keepPeeling = false
            let trimmed = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let lastChar = trimmed.last,
                  let pair = bracketPairs.first(where: { $0.close == lastChar }) else {
                break
            }

            // Find matching opening bracket from the end (respecting nesting).
            var depth = 0
            var openIndex: String.Index?
            var idx = trimmed.endIndex
            while idx > trimmed.startIndex {
                idx = trimmed.index(before: idx)
                let ch = trimmed[idx]
                if ch == pair.close {
                    depth += 1
                } else if ch == pair.open {
                    depth -= 1
                    if depth == 0 {
                        openIndex = idx
                        break
                    }
                }
            }

            guard let startIdx = openIndex else { break }
            let prefix = String(trimmed[..<startIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prefix.isEmpty else { break }

            let innerStart = trimmed.index(after: startIdx)
            let innerEnd = trimmed.index(before: trimmed.endIndex)
            let inner = innerStart < innerEnd
                ? String(trimmed[innerStart..<innerEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
                : ""

            if !inner.isEmpty {
                extractedReversed.append(inner)
            }
            remaining = prefix
            keepPeeling = true
        }

        // 2. Peel common trailing hyphenated version tags (e.g. " - Live", " - Acoustic", " - Movie Edit")
        if let hyphenResult = peelTrailingHyphenQualifier(from: remaining) {
            extractedReversed.append(hyphenResult.qualifier)
            remaining = hyphenResult.prefix
        }

        return ParsedTitle(
            baseTitle: remaining,
            qualifiers: extractedReversed.reversed()
        )
    }

    private static let knownHyphenQualifierKeywords: [String] = [
        "live", "acoustic", "remix", "remaster", "remastered", "demo",
        "edit", "version", "mix", "instrumental", "karaoke", "vault",
        "unplugged", "orchestral", "piano", "concert", "deluxe", "bonus",
        "现场", "伴奏", "纯音乐", "重制", "电影", "剧场", "钢琴", "木吉他", "不插电", "版",
    ]

    private static func peelTrailingHyphenQualifier(from text: String) -> (prefix: String, qualifier: String)? {
        guard let range = text.range(of: " - ", options: .backwards) else {
            return nil
        }
        let prefix = String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty, !suffix.isEmpty else { return nil }
        let lowered = suffix.lowercased()
        let matchesVersionKeyword = knownHyphenQualifierKeywords.contains { lowered.contains($0) }
        guard matchesVersionKeyword else { return nil }
        return (prefix, suffix)
    }

    // MARK: - Label & Subtitle Generation

    private static func buildVersionEntries(
        for members: [(index: Int, song: SubsonicSong, parsed: ParsedTitle)]
    ) -> [VersionEntry] {
        // Count how often each normalized qualifier appears across the group
        var qualifierCounts: [String: Int] = [:]
        for member in members {
            let uniqueInSong = Set(member.parsed.qualifiers.map { normalizeForComparison($0) })
            for q in uniqueInSong {
                qualifierCounts[q, default: 0] += 1
            }
        }

        let plainCount = members.filter { $0.parsed.qualifiers.isEmpty }.count
        let years = members.compactMap { $0.song.year }.filter { $0 > 0 }
        let hasDistinctYears = Set(years).count > 1

        var entries: [VersionEntry] = []
        entries.reserveCapacity(members.count)

        for member in members {
            let song = member.song
            let qualifiers = member.parsed.qualifiers
            let albumNorm = normalizeForComparison(song.album)

            let versionLabel: String
            var leftoverQualifiers: [String] = []

            if !qualifiers.isEmpty {
                // Pick the most distinctive qualifier first (e.g. "10 Minute Version" over shared "Taylor's Version")
                if let distinctiveIdx = qualifiers.firstIndex(where: {
                    (qualifierCounts[normalizeForComparison($0)] ?? 0) == 1
                }) {
                    versionLabel = qualifiers[distinctiveIdx]
                    for (idx, q) in qualifiers.enumerated() where idx != distinctiveIdx {
                        if !albumNorm.contains(normalizeForComparison(q)) {
                            leftoverQualifiers.append(q)
                        }
                    }
                } else {
                    versionLabel = qualifiers[0]
                    for q in qualifiers.dropFirst() {
                        if !albumNorm.contains(normalizeForComparison(q)) {
                            leftoverQualifiers.append(q)
                        }
                    }
                }
            } else {
                // Plain track with no title suffix
                if let year = song.year, year > 0, (hasDistinctYears || plainCount == 1) {
                    versionLabel = "\(year) 年版"
                } else if plainCount > 1, !song.album.isEmpty {
                    versionLabel = song.album
                } else {
                    versionLabel = "原版"
                }
            }

            var detailParts: [String] = []
            if let year = song.year, year > 0 {
                detailParts.append(String(year))
            }
            if !song.album.isEmpty {
                detailParts.append(song.album)
            }
            for extra in leftoverQualifiers {
                if !detailParts.contains(where: { normalizeForComparison($0) == normalizeForComparison(extra) }) {
                    detailParts.append(extra)
                }
            }

            let detailSubtitle = detailParts.isEmpty
                ? (song.artist.isEmpty ? "曲库版本" : song.artist)
                : detailParts.joined(separator: " · ")

            entries.append(
                VersionEntry(
                    song: song,
                    originalIndex: member.index,
                    versionLabel: versionLabel,
                    detailSubtitle: detailSubtitle
                )
            )
        }

        // Disambiguate if two entries still end up with the exact same versionLabel
        let labelCounts = Dictionary(grouping: entries, by: { normalizeForComparison($0.versionLabel) })
            .mapValues(\.count)
        return entries.map { entry in
            guard (labelCounts[normalizeForComparison(entry.versionLabel)] ?? 0) > 1 else {
                return entry
            }
            if !entry.song.album.isEmpty,
               normalizeForComparison(entry.song.album) != normalizeForComparison(entry.versionLabel) {
                return VersionEntry(
                    song: entry.song,
                    originalIndex: entry.originalIndex,
                    versionLabel: "\(entry.versionLabel) · \(entry.song.album)",
                    detailSubtitle: entry.detailSubtitle
                )
            }
            if let suffix = entry.song.suffix, !suffix.isEmpty {
                return VersionEntry(
                    song: entry.song,
                    originalIndex: entry.originalIndex,
                    versionLabel: "\(entry.versionLabel) (\(suffix.uppercased()))",
                    detailSubtitle: entry.detailSubtitle
                )
            }
            return entry
        }
    }

    private static func normalizeForComparison(_ value: String) -> String {
        value
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
