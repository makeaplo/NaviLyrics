import Foundation

/// Indicates where a song's lyrics originally came from before local caching.
nonisolated enum LyricsOrigin: String, Codable, Sendable, Equatable {
    case navidrome
    case lrclib
    case lrclibSelected

    var displayLabel: String {
        switch self {
        case .navidrome: "Navidrome 服务器"
        case .lrclib: "LRCLIB 在线歌词"
        case .lrclibSelected: "LRCLIB · 已选定"
        }
    }

    var isUserProtectedSelection: Bool {
        self == .lrclibSelected
    }
}

nonisolated struct ExternalLyricsResult: Sendable, Equatable {
    let rawLRC: String
    let isSynced: Bool
    let origin: LyricsOrigin
}

/// A single selectable candidate returned by online lyrics search (e.g. LRCLIB)
/// for user comparison and manual version picking.
nonisolated struct ExternalLyricsCandidate: Identifiable, Sendable, Equatable {
    let id: String
    let trackName: String
    let artistName: String
    let albumName: String
    let duration: TimeInterval?
    let isSynced: Bool
    let rawLRC: String
    let previewLines: [String]
}

nonisolated protocol ExternalLyricsProvider: Sendable {
    func fetchLyrics(for song: NowPlayingSong) async throws -> ExternalLyricsResult?
    func searchCandidates(for song: NowPlayingSong) async throws -> [ExternalLyricsCandidate]
}

extension ExternalLyricsProvider {
    nonisolated func searchCandidates(for song: NowPlayingSong) async throws -> [ExternalLyricsCandidate] {
        guard let single = try await fetchLyrics(for: song) else { return [] }
        return [
            ExternalLyricsCandidate(
                id: "single-\(song.id)",
                trackName: song.title,
                artistName: song.artist,
                albumName: song.album,
                duration: song.duration > 0 ? song.duration : nil,
                isSynced: single.isSynced,
                rawLRC: single.rawLRC,
                previewLines: LRCLIBLyricsProvider.extractPreviewLines(from: single.rawLRC)
            )
        ]
    }
}

/// Fetches synced/plain lyrics from the public, keyless LRCLIB API (https://lrclib.net)
/// when the user's Navidrome server has no lyrics for a track.
nonisolated struct LRCLIBLyricsProvider: ExternalLyricsProvider {
    private static let getEndpoint = URL(string: "https://lrclib.net/api/get")!
    private static let searchEndpoint = URL(string: "https://lrclib.net/api/search")!
    private static let userAgent = "NaviLyrics/1.0 (https://github.com/makeapp/NaviLyrics)"
    private static let maximumDurationMismatchSeconds: TimeInterval = 12.0
    private static let requestTimeout: TimeInterval = 12.0

    typealias DataFetcher = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let fetcher: DataFetcher

    init(fetcher: @escaping DataFetcher = LRCLIBLyricsProvider.defaultFetcher) {
        self.fetcher = fetcher
    }

    private static let defaultFetcher: DataFetcher = { request in
        try await URLSession.shared.data(for: request)
    }

    func fetchLyrics(for song: NowPlayingSong) async throws -> ExternalLyricsResult? {
        guard song.streamURL.scheme != "navi-demo" else { return nil }
        let rawTitle = song.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTitle.isEmpty else { return nil }
        let rawArtist = song.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let album = song.album.trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = song.duration.isFinite && song.duration > 0 ? song.duration : nil

        // 1. Exact endpoint match using original metadata.
        if let exact = try await fetchExact(
            title: rawTitle,
            artist: rawArtist,
            album: album,
            duration: duration
        ) {
            return exact
        }

        try Task.checkCancellation()

        let cleanedTitle = Self.cleanedSearchTitle(rawTitle)
        let primaryArtist = Self.primaryArtistName(rawArtist)

        // 2. Structured search with cleaned title + primary artist.
        if let structured = try await fetchViaSearch(
            queryItems: Self.structuredQueryItems(title: cleanedTitle, artist: primaryArtist),
            matchTitle: cleanedTitle,
            matchArtist: primaryArtist,
            duration: duration
        ) {
            return structured
        }

        try Task.checkCancellation()

        // 3. Free-text `q` search combining cleaned title and primary artist
        //    (catches multi-artist tags, album/version differences, and Traditional/Simplified variants).
        if !primaryArtist.isEmpty {
            let combinedQuery = "\(cleanedTitle) \(primaryArtist)"
            if let combined = try await fetchViaSearch(
                queryItems: [URLQueryItem(name: "q", value: combinedQuery)],
                matchTitle: cleanedTitle,
                matchArtist: primaryArtist,
                duration: duration
            ) {
                return combined
            }
            try Task.checkCancellation()
        }

        // 4. Title-only `q` search guarded by Traditional/Simplified title + artist + duration scoring
        //    (handles e.g. English artist tag "Jay Chou" vs LRCLIB "周杰倫").
        return try await fetchViaSearch(
            queryItems: [URLQueryItem(name: "q", value: cleanedTitle)],
            matchTitle: cleanedTitle,
            matchArtist: primaryArtist,
            duration: duration,
            requiresStrictTitleMatch: true
        )
    }

    func searchCandidates(for song: NowPlayingSong) async throws -> [ExternalLyricsCandidate] {
        guard song.streamURL.scheme != "navi-demo" else { return [] }
        let rawTitle = song.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTitle.isEmpty else { return [] }
        let rawArtist = song.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = song.duration.isFinite && song.duration > 0 ? song.duration : nil

        let cleanedTitle = Self.cleanedSearchTitle(rawTitle)
        let primaryArtist = Self.primaryArtistName(rawArtist)

        var collected: [LRCLIBTrackRecord] = []
        var firstError: Error?

        // Query 1: Structured track_name + artist_name
        do {
            let structured = try await fetchSearchRecords(
                queryItems: Self.structuredQueryItems(title: cleanedTitle, artist: primaryArtist)
            )
            collected.append(contentsOf: structured)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            firstError = error
        }

        try Task.checkCancellation()

        // Query 2: Free-text combined query when structured returned fewer than 4 options
        if collected.count < 4, !primaryArtist.isEmpty {
            do {
                let combined = try await fetchSearchRecords(
                    queryItems: [URLQueryItem(name: "q", value: "\(cleanedTitle) \(primaryArtist)")]
                )
                collected.append(contentsOf: combined)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if firstError == nil { firstError = error }
            }
            try Task.checkCancellation()
        }

        // Query 3: Title-only fallback if still sparse (e.g. English vs Chinese artist tags)
        if collected.count < 3 {
            do {
                let titleOnly = try await fetchSearchRecords(
                    queryItems: [URLQueryItem(name: "q", value: cleanedTitle)]
                )
                collected.append(contentsOf: titleOnly)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if firstError == nil { firstError = error }
            }
        }

        if collected.isEmpty, let firstError {
            throw firstError
        }

        return Self.rankCandidates(
            from: collected,
            title: cleanedTitle,
            artist: primaryArtist,
            duration: duration,
            limit: 12
        )
    }

    private func fetchSearchRecords(queryItems: [URLQueryItem]) async throws -> [LRCLIBTrackRecord] {
        var components = URLComponents(
            url: Self.searchEndpoint,
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = queryItems
        guard let url = components?.url else { return [] }
        guard let (data, statusCode) = try await performGET(url: url),
              statusCode == 200 else {
            return []
        }
        return try JSONDecoder().decode([LRCLIBTrackRecord].self, from: data)
    }

    static func rankCandidates(
        from records: [LRCLIBTrackRecord],
        title: String,
        artist: String,
        duration: TimeInterval?,
        limit: Int = 12
    ) -> [ExternalLyricsCandidate] {
        let normalizedTitle = normalizedCompareKey(cleanedSearchTitle(title))
        let normalizedArtist = normalizedCompareKey(primaryArtistName(artist))

        var seenKeys: Set<String> = []
        var scored: [(candidate: ExternalLyricsCandidate, score: Double)] = []

        for (index, record) in records.enumerated() {
            guard record.instrumental != true else { continue }
            let synced = record.syncedLyrics?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let plain = record.plainLyrics?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let isSynced = !synced.isEmpty
            let rawLRC = isSynced ? synced : plain
            guard !rawLRC.isEmpty else { continue }

            let dedupKey: String = if let id = record.id {
                "id:\(id)"
            } else {
                "meta:\(record.trackName ?? "")|\(record.artistName ?? "")|\(record.albumName ?? "")|\(rawLRC.prefix(64))"
            }
            guard seenKeys.insert(dedupKey).inserted else { continue }

            var score = isSynced ? 100.0 : 20.0
            if let duration, let candidateDuration = record.duration, candidateDuration > 0 {
                let delta = abs(candidateDuration - duration)
                score += max(-20.0, 30.0 - delta * 1.5)
            }

            let candidateTitle = normalizedCompareKey(cleanedSearchTitle(record.trackName ?? ""))
            if !normalizedTitle.isEmpty {
                if candidateTitle == normalizedTitle {
                    score += 45
                } else if !candidateTitle.isEmpty,
                          (candidateTitle.contains(normalizedTitle) || normalizedTitle.contains(candidateTitle)) {
                    score += 20
                }
            }

            if !normalizedArtist.isEmpty {
                let candidateArtist = normalizedCompareKey(record.artistName ?? "")
                if candidateArtist == normalizedArtist {
                    score += 35
                } else if !candidateArtist.isEmpty,
                          (candidateArtist.contains(normalizedArtist) || normalizedArtist.contains(candidateArtist)) {
                    score += 15
                }
            }

            let candidate = ExternalLyricsCandidate(
                id: record.id.map { "lrclib-\($0)" } ?? "lrclib-idx-\(index)",
                trackName: (record.trackName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? title,
                artistName: (record.artistName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? artist,
                albumName: (record.albumName?.trimmingCharacters(in: .whitespacesAndNewlines)) ?? "",
                duration: record.duration.flatMap { $0 > 0 ? $0 : nil },
                isSynced: isSynced,
                rawLRC: rawLRC,
                previewLines: extractPreviewLines(from: rawLRC)
            )
            scored.append((candidate, score))
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.candidate.id < rhs.candidate.id
            }
            .prefix(limit)
            .map(\.candidate)
    }

    static func extractPreviewLines(from rawLRC: String, maxLines: Int = 3) -> [String] {
        let timestampRegex = try? NSRegularExpression(pattern: #"^(\[\d{1,3}:\d{2}(?:[.:]\d{1,3})?\]\s*)+"#)
        let inlineTagRegex = try? NSRegularExpression(pattern: #"<\d{1,3}:\d{2}(?:[.:]\d{1,3})?>"#)
        var results: [String] = []

        for rawLine in rawLRC.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            // Skip LRC metadata tags like [ar:...], [ti:...], [al:...], [by:...]
            if trimmed.hasPrefix("["),
               let colon = trimmed.firstIndex(of: ":"),
               let close = trimmed.firstIndex(of: "]"),
               colon < close {
                let prefix = String(trimmed[trimmed.index(after: trimmed.startIndex)..<colon])
                if prefix.allSatisfy(\.isLetter) {
                    continue
                }
            }
            var display = trimmed
            if let timestampRegex {
                let range = NSRange(display.startIndex..., in: display)
                display = timestampRegex.stringByReplacingMatches(in: display, range: range, withTemplate: "")
            }
            if let inlineTagRegex {
                let range = NSRange(display.startIndex..., in: display)
                display = inlineTagRegex.stringByReplacingMatches(in: display, range: range, withTemplate: "")
            }
            display = display.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !display.isEmpty else { continue }
            results.append(display)
            if results.count >= maxLines {
                break
            }
        }
        return results
    }

    private func fetchExact(
        title: String,
        artist: String,
        album: String,
        duration: TimeInterval?
    ) async throws -> ExternalLyricsResult? {
        guard !artist.isEmpty else { return nil }

        var components = URLComponents(
            url: Self.getEndpoint,
            resolvingAgainstBaseURL: false
        )
        var queryItems = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist),
        ]
        if !album.isEmpty {
            queryItems.append(URLQueryItem(name: "album_name", value: album))
        }
        if let duration {
            queryItems.append(
                URLQueryItem(name: "duration", value: String(Int(duration.rounded())))
            )
        }
        components?.queryItems = queryItems
        guard let url = components?.url else { return nil }

        guard let (data, statusCode) = try await performGET(url: url),
              statusCode == 200 else {
            return nil
        }

        let response = try JSONDecoder().decode(LRCLIBTrackRecord.self, from: data)
        return Self.makeResult(from: response)
    }

    private func fetchViaSearch(
        queryItems: [URLQueryItem],
        matchTitle: String,
        matchArtist: String,
        duration: TimeInterval?,
        requiresStrictTitleMatch: Bool = false
    ) async throws -> ExternalLyricsResult? {
        var components = URLComponents(
            url: Self.searchEndpoint,
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = queryItems
        guard let url = components?.url else { return nil }

        guard let (data, statusCode) = try await performGET(url: url),
              statusCode == 200 else {
            return nil
        }

        let records = try JSONDecoder().decode([LRCLIBTrackRecord].self, from: data)
        guard let best = Self.selectBestRecord(
            from: records,
            title: matchTitle,
            artist: matchArtist,
            duration: duration,
            requiresStrictTitleMatch: requiresStrictTitleMatch
        ) else {
            return nil
        }
        return Self.makeResult(from: best)
    }

    private static func structuredQueryItems(
        title: String,
        artist: String
    ) -> [URLQueryItem] {
        var items = [URLQueryItem(name: "track_name", value: title)]
        if !artist.isEmpty {
            items.append(URLQueryItem(name: "artist_name", value: artist))
        }
        return items
    }

    private func performGET(url: URL) async throws -> (Data, Int)? {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.requestTimeout
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await fetcher(request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { return nil }
            return (data, http.statusCode)
        } catch {
            if error.isRequestCancellation {
                throw CancellationError()
            }
            throw error
        }
    }

    private static func makeResult(
        from record: LRCLIBTrackRecord
    ) -> ExternalLyricsResult? {
        guard record.instrumental != true else { return nil }
        if let synced = record.syncedLyrics?.trimmingCharacters(in: .whitespacesAndNewlines),
           !synced.isEmpty {
            return ExternalLyricsResult(
                rawLRC: synced,
                isSynced: true,
                origin: .lrclib
            )
        }
        if let plain = record.plainLyrics?.trimmingCharacters(in: .whitespacesAndNewlines),
           !plain.isEmpty {
            return ExternalLyricsResult(
                rawLRC: plain,
                isSynced: false,
                origin: .lrclib
            )
        }
        return nil
    }

    static func selectBestRecord(
        from records: [LRCLIBTrackRecord],
        title: String,
        artist: String,
        duration: TimeInterval?,
        requiresStrictTitleMatch: Bool = false
    ) -> LRCLIBTrackRecord? {
        let normalizedTitle = normalizedCompareKey(cleanedSearchTitle(title))
        let normalizedArtist = normalizedCompareKey(primaryArtistName(artist))

        var bestRecord: LRCLIBTrackRecord?
        var bestScore = -Double.infinity

        for record in records {
            guard record.instrumental != true else { continue }
            let hasSynced = !(record.syncedLyrics?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty ?? true)
            let hasPlain = !(record.plainLyrics?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty ?? true)
            guard hasSynced || hasPlain else { continue }

            var score = hasSynced ? 100.0 : 10.0

            if let duration, let candidateDuration = record.duration, candidateDuration > 0 {
                let delta = abs(candidateDuration - duration)
                let limit = requiresStrictTitleMatch ? 8.0 : maximumDurationMismatchSeconds
                guard delta <= limit else { continue }
                score += max(0, 24.0 - delta * 2.0)
            }

            let candidateTitle = normalizedCompareKey(cleanedSearchTitle(record.trackName ?? ""))
            if !normalizedTitle.isEmpty {
                if candidateTitle == normalizedTitle {
                    score += 45
                } else if !requiresStrictTitleMatch,
                          !candidateTitle.isEmpty,
                          (candidateTitle.contains(normalizedTitle) || normalizedTitle.contains(candidateTitle)) {
                    score += 18
                } else {
                    continue
                }
            }

            if !normalizedArtist.isEmpty {
                let candidateArtist = normalizedCompareKey(record.artistName ?? "")
                if candidateArtist == normalizedArtist {
                    score += 35
                } else if !candidateArtist.isEmpty,
                          (candidateArtist.contains(normalizedArtist) || normalizedArtist.contains(candidateArtist)) {
                    score += 15
                }
            }

            if score > bestScore {
                bestScore = score
                bestRecord = record
            }
        }
        return bestRecord
    }

    static func cleanedSearchTitle(_ raw: String) -> String {
        var result = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip bracketed annotations such as "(Live)", "（伴奏）", "[Remastered]", "【无损】".
        let bracketPatterns = [
            #"\s*[\(\（\[【][^\)\）\]】]*[\)\）\]】]\s*"#,
            #"\s+(?:feat\.?|ft\.?)\s+.*$"#,
            #"\s+-\s+.*$"#,
        ]
        for pattern in bracketPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(result.startIndex..., in: result)
                let stripped = regex.stringByReplacingMatches(
                    in: result,
                    options: [],
                    range: range,
                    withTemplate: " "
                ).trimmingCharacters(in: .whitespacesAndNewlines)
                if !stripped.isEmpty {
                    result = stripped
                }
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func primaryArtistName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let separators = [" / ", "/", "、", ";", "；", ",", "，", " & ", " feat. ", " ft. "]
        for separator in separators {
            if let range = trimmed.range(of: separator, options: .caseInsensitive) {
                let first = String(trimmed[..<range.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !first.isEmpty {
                    return first
                }
            }
        }
        return trimmed
    }

    static func normalizedCompareKey(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let simplified = trimmed.applyingTransform(
            StringTransform("Traditional-Simplified"),
            reverse: false
        ) ?? trimmed
        return simplified
            .folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: .current)
            .components(separatedBy: CharacterSet.whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

nonisolated struct LRCLIBTrackRecord: Decodable, Sendable {
    let id: Int?
    let trackName: String?
    let artistName: String?
    let albumName: String?
    let duration: Double?
    let instrumental: Bool?
    let plainLyrics: String?
    let syncedLyrics: String?
}

/// Formats parsed lyric lines into standard `.lrc` content for local caching and file export.
nonisolated enum LRCFormatter {
    static func format(
        lines: [LyricLine],
        title: String = "",
        artist: String = "",
        album: String = ""
    ) -> String {
        var rows: [String] = []
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTitle.isEmpty { rows.append("[ti:\(cleanTitle)]") }
        if !cleanArtist.isEmpty { rows.append("[ar:\(cleanArtist)]") }
        if !cleanAlbum.isEmpty { rows.append("[al:\(cleanAlbum)]") }

        for line in lines {
            let timestamp = formatTimestamp(line.time)
            let cleanText = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanText.isEmpty {
                rows.append("\(timestamp)\(cleanText)")
            }
            if let translation = line.translation?.trimmingCharacters(in: .whitespacesAndNewlines),
               !translation.isEmpty {
                rows.append("\(timestamp)\(translation)")
            }
        }
        return rows.joined(separator: "\n")
    }

    static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let safe = seconds.isFinite ? max(seconds, 0) : 0
        let totalCentiseconds = Int((safe * 100).rounded())
        let minutes = totalCentiseconds / 6000
        let remainder = totalCentiseconds % 6000
        let secs = remainder / 100
        let centis = remainder % 100
        return String(format: "[%02d:%02d.%02d]", minutes, secs, centis)
    }

    static func suggestedFileName(for songTitle: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        let cleaned = songTitle
            .components(separatedBy: forbidden)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = cleaned.isEmpty ? "lyrics" : String(cleaned.prefix(80))
        return "\(base).lrc"
    }
}
