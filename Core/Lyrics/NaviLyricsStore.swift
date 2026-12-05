import Foundation
import Observation

// MARK: - 歌词加载器（对接 Subsonic 数据源 → MeloX LyricLine 模型，支持后台解析与下一首预热缓存）

@MainActor
@Observable
final class NaviLyricsStore {
    nonisolated static let maximumLyricLineCount = 2_000
    nonisolated static let maximumSyllableCountPerLine = 1_000
    nonisolated static let maximumRawLyricCharacterCount = 2_000_000

    private struct CacheKey: Hashable {
        let connectionID: UUID
        let songID: String
    }

    private enum CachedOutcome {
        case lyrics([LyricLine])
        case empty(String)
    }

    @MainActor
    private final class LyricsPrefetchCache {
        static let shared = LyricsPrefetchCache()
        private let capacity = 24
        private var entries: [CacheKey: CachedOutcome] = [:]
        private var accessOrder: [CacheKey] = []
        private var inFlight: [CacheKey: Task<CachedOutcome, Error>] = [:]

        func cached(for key: CacheKey) -> CachedOutcome? {
            guard let outcome = entries[key] else { return nil }
            touch(key)
            return outcome
        }

        func inFlightTask(for key: CacheKey) -> Task<CachedOutcome, Error>? {
            inFlight[key]
        }

        func setInFlight(_ task: Task<CachedOutcome, Error>?, for key: CacheKey) {
            inFlight[key] = task
        }

        func store(_ outcome: CachedOutcome, for key: CacheKey) {
            entries[key] = outcome
            touch(key)
            while accessOrder.count > capacity {
                let evicted = accessOrder.removeFirst()
                entries.removeValue(forKey: evicted)
            }
        }

        func remove(for key: CacheKey) {
            entries.removeValue(forKey: key)
            accessOrder.removeAll { $0 == key }
            inFlight[key]?.cancel()
            inFlight.removeValue(forKey: key)
        }

        func removeAll() {
            entries.removeAll()
            accessOrder.removeAll()
            for task in inFlight.values {
                task.cancel()
            }
            inFlight.removeAll()
        }

        private func touch(_ key: CacheKey) {
            accessOrder.removeAll { $0 == key }
            accessOrder.append(key)
        }
    }

    private(set) var lyrics: [LyricLine] = []
    private(set) var isLoading = false
    private(set) var errorMessage: String?

    let client: SubsonicClient
    private var activeLoadID = UUID()
    private var prefetchKey: CacheKey?
    private var prefetchTask: Task<Void, Never>?

    init(client: SubsonicClient) {
        self.client = client
    }

    static func clearSharedCache() {
        LyricsPrefetchCache.shared.removeAll()
    }

    func cachedLyrics(for songID: String) -> [LyricLine]? {
        let key = CacheKey(connectionID: client.connectionID, songID: songID)
        guard case let .lyrics(lines) = LyricsPrefetchCache.shared.cached(for: key) else {
            return nil
        }
        return lines
    }

    func load(for song: NowPlayingSong, forceReload: Bool = false) async {
        let loadID = UUID()
        activeLoadID = loadID
        let key = CacheKey(connectionID: client.connectionID, songID: song.id)

        if forceReload {
            LyricsPrefetchCache.shared.remove(for: key)
        } else if let cached = LyricsPrefetchCache.shared.cached(for: key) {
            apply(cached)
            isLoading = false
            return
        }

        isLoading = true
        lyrics = []
        errorMessage = nil
        defer {
            if activeLoadID == loadID {
                isLoading = false
            }
        }

        do {
            let outcome = try await fetchAndParse(song: song, key: key)
            try Task.checkCancellation()
            guard activeLoadID == loadID else { return }
            apply(outcome)
        } catch is CancellationError {
            return
        } catch {
            guard activeLoadID == loadID else { return }
            errorMessage = "歌词获取失败：\(error.localizedDescription)"
        }
    }

    /// 预热下一首歌词并在后台完成解析，切歌时可直接命中缓存零等待展示。
    func prefetch(for song: NowPlayingSong?) {
        guard let song else {
            prefetchTask?.cancel()
            prefetchTask = nil
            prefetchKey = nil
            return
        }
        let key = CacheKey(connectionID: client.connectionID, songID: song.id)
        if LyricsPrefetchCache.shared.cached(for: key) != nil {
            if prefetchKey != key {
                prefetchTask?.cancel()
                prefetchTask = nil
                prefetchKey = nil
            }
            return
        }
        if prefetchKey == key, prefetchTask != nil {
            return
        }
        prefetchTask?.cancel()
        prefetchKey = key
        prefetchTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.prefetchKey == key {
                    self.prefetchTask = nil
                    self.prefetchKey = nil
                }
            }
            _ = try? await self.fetchAndParse(song: song, key: key)
        }
    }

    private func apply(_ outcome: CachedOutcome) {
        switch outcome {
        case let .lyrics(loadedLyrics):
            lyrics = loadedLyrics
            errorMessage = nil
        case let .empty(message):
            lyrics = []
            errorMessage = message
        }
    }

    private func fetchAndParse(
        song: NowPlayingSong,
        key: CacheKey
    ) async throws -> CachedOutcome {
        if let cached = LyricsPrefetchCache.shared.cached(for: key) {
            return cached
        }
        if let existingTask = LyricsPrefetchCache.shared.inFlightTask(for: key) {
            return try await existingTask.value
        }

        let client = client
        let task = Task<CachedOutcome, Error> {
            guard let result = try await client.lyrics(
                songID: song.id,
                artist: song.artist,
                title: song.title
            ) else {
                return .empty("当前歌曲暂无歌词")
            }
            try Task.checkCancellation()
            let parsed = try await Self.buildLyrics(
                from: result,
                songDuration: song.duration
            )
            try Task.checkCancellation()
            if parsed.isEmpty {
                return .empty("歌词解析失败")
            }
            return .lyrics(parsed)
        }
        LyricsPrefetchCache.shared.setInFlight(task, for: key)

        do {
            let outcome = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                Task { @MainActor in
                    // Keep shared prefetch alive if another consumer may await it;
                    // only cancel if this key has no active prefetch.
                }
            }
            LyricsPrefetchCache.shared.setInFlight(nil, for: key)
            LyricsPrefetchCache.shared.store(outcome, for: key)
            return outcome
        } catch {
            LyricsPrefetchCache.shared.setInFlight(nil, for: key)
            throw error
        }
    }

    @concurrent
    nonisolated static func buildLyrics(
        from result: SubsonicLyricsResult,
        songDuration: TimeInterval
    ) async throws -> [LyricLine] {
        try Task.checkCancellation()
        let loadedLyrics: [LyricLine]
        switch result {
        case let .text(raw):
            let safeRaw = String(
                raw.prefix(Self.maximumRawLyricCharacterCount)
            )
            let parsedLyrics = LyricParser.parseLRC(
                safeRaw,
                maxLines: Self.maximumLyricLineCount
            )
            if parsedLyrics.isEmpty {
                loadedLyrics = makeUntimedLyrics(
                    from: safeRaw,
                    songDuration: songDuration
                )
            } else {
                loadedLyrics = parsedLyrics
            }
        case let .structured(tracks):
            loadedLyrics = makeStructuredLyrics(
                from: tracks,
                songDuration: songDuration
            )
        }
        try Task.checkCancellation()
        return Array(loadedLyrics.prefix(Self.maximumLyricLineCount))
    }

    private nonisolated static func makeStructuredLyrics(
        from tracks: [SubsonicStructuredLyrics],
        songDuration: TimeInterval
    ) -> [LyricLine] {
        guard let mainTrack = tracks.first(where: {
            let kind = $0.kind?.lowercased()
            return kind == nil || kind == "main"
        }) ?? tracks.first else {
            return []
        }

        var lines = lyricLines(
            from: mainTrack,
            songDuration: songDuration
        )
        guard !lines.isEmpty else { return [] }

        if let translation = tracks.first(where: {
            $0.kind?.lowercased() == "translation"
        }) {
            lines = attach(
                lyricLines(from: translation, songDuration: songDuration),
                to: lines,
                asRomanization: false
            )
        }

        if let romanization = tracks.first(where: {
            let kind = $0.kind?.lowercased()
            return kind == "pronunciation" || kind == "romanization"
        }) {
            lines = attach(
                lyricLines(from: romanization, songDuration: songDuration),
                to: lines,
                asRomanization: true
            )
        }
        return lines
    }

    private nonisolated static func lyricLines(
        from track: SubsonicStructuredLyrics,
        songDuration: TimeInterval
    ) -> [LyricLine] {
        if let cueLines = track.cueLine, !cueLines.isEmpty {
            let sorted = Array(
                cueLines
                    .sorted { $0.start < $1.start }
                    .prefix(Self.maximumLyricLineCount)
            )
            return sorted.enumerated().map { index, cueLine in
                let startTime = TimeInterval(cueLine.start) / 1_000
                let nextStart = index + 1 < sorted.count
                    ? TimeInterval(sorted[index + 1].start) / 1_000
                    : nil
                let explicitEnd = cueLine.end.map { TimeInterval($0) / 1_000 }
                let endTime = explicitEnd ?? nextStart
                    ?? max(songDuration, startTime + 2)
                let syllables = (cueLine.cue ?? [])
                    .prefix(Self.maximumSyllableCountPerLine)
                    .compactMap {
                    cue -> LyricSyllable? in
                    let start = TimeInterval(cue.start) / 1_000
                    let end = TimeInterval(cue.end) / 1_000
                    guard end >= start, !cue.value.isEmpty else { return nil }
                    return LyricSyllable(
                        text: cue.value,
                        startTime: start,
                        endTime: end
                    )
                }
                let text = cueLine.value.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                let resolvedText = text.isEmpty
                    ? syllables.map(\.text).joined()
                    : text
                return LyricLine(
                    time: startTime,
                    duration: max(endTime - startTime, 0.05),
                    text: resolvedText,
                    syllables: syllables
                )
            }
        }

        let timedLines = (track.line ?? [])
            .compactMap { line -> (Int, String)? in
                guard let start = line.start,
                      !line.value.trimmingCharacters(
                        in: .whitespacesAndNewlines
                      ).isEmpty else {
                    return nil
                }
                return (start, line.value)
            }
            .sorted { $0.0 < $1.0 }
            .prefix(Self.maximumLyricLineCount)
        let safeTimedLines = Array(timedLines)
        if !safeTimedLines.isEmpty {
            return safeTimedLines.enumerated().map { index, item in
                let start = TimeInterval(item.0) / 1_000
                let end = index + 1 < safeTimedLines.count
                    ? TimeInterval(safeTimedLines[index + 1].0) / 1_000
                    : max(songDuration, start + 2)
                return LyricLine(
                    time: start,
                    duration: max(end - start, 0.05),
                    text: item.1
                )
            }
        }

        let text = (track.line ?? []).map(\.value).joined(separator: "\n")
        return makeUntimedLyrics(from: text, songDuration: songDuration)
    }

    private nonisolated static func attach(
        _ secondaryLines: [LyricLine],
        to primaryLines: [LyricLine],
        asRomanization: Bool
    ) -> [LyricLine] {
        guard !secondaryLines.isEmpty else { return primaryLines }
        let sortedSecondaryLines = secondaryLines.sorted {
            $0.time < $1.time
        }
        var secondaryIndex = 0
        return primaryLines.map { line in
            while secondaryIndex + 1 < sortedSecondaryLines.count,
                  abs(sortedSecondaryLines[secondaryIndex + 1].time - line.time)
                    < abs(sortedSecondaryLines[secondaryIndex].time - line.time) {
                secondaryIndex += 1
            }
            let secondary = sortedSecondaryLines[secondaryIndex]
            guard abs(secondary.time - line.time) <= 0.8 else {
                return line
            }
            if asRomanization {
                return line.attachingRomanization(
                    secondary.text,
                    romanizationSyllables: secondary.syllables
                )
            }
            return line.attachingTranslation(secondary.text)
        }
    }

    private nonisolated static func makeUntimedLyrics(
        from raw: String,
        songDuration: TimeInterval
    ) -> [LyricLine] {
        var safeRows: [String] = []
        for slice in raw.split(whereSeparator: \Character.isNewline) {
            if safeRows.count >= Self.maximumLyricLineCount { break }
            let trimmed = String(slice).trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                safeRows.append(trimmed)
            }
        }
        guard !safeRows.isEmpty else { return [] }

        // 无时间歌词先均匀铺到歌曲时间轴上，保证可以阅读；不会生成逐字高亮。
        let safeSongDuration = songDuration.isFinite
            ? max(songDuration, 0)
            : 0
        let availableDuration = max(
            safeSongDuration,
            Double(safeRows.count) * 3
        )
        let lineDuration = availableDuration / Double(safeRows.count)
        return safeRows.enumerated().map { index, text in
            LyricLine(
                time: Double(index) * lineDuration,
                duration: lineDuration,
                text: text
            )
        }
    }

    isolated deinit {
        prefetchTask?.cancel()
    }
}
