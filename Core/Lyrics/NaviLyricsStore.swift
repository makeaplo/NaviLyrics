import Foundation
import Observation

// MARK: - 歌词加载器（对接 Subsonic 数据源 → MeloX LyricLine 模型，支持后台解析与下一首预热缓存）

@MainActor
@Observable
final class NaviLyricsStore {
    nonisolated static let maximumLyricLineCount = 2_000
    nonisolated static let maximumSyllableCountPerLine = 1_000
    nonisolated static let maximumRawLyricCharacterCount = 2_000_000
    static var onLyricsLoaded: ((_ songID: String, _ lines: [LyricLine]) -> Void)?

    private struct CacheKey: Hashable {
        let connectionID: UUID
        let songID: String
    }

    private enum CachedOutcome {
        case lyrics(
            lines: [LyricLine],
            origin: LyricsOrigin,
            exportableLRC: String,
            fromLocalCache: Bool
        )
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
    private(set) var isFetchingOnlineLyrics = false
    private(set) var isTranslatingWithAI = false
    private(set) var errorMessage: String?
    private(set) var onlineFetchNotice: String?
    private(set) var lyricsOrigin: LyricsOrigin?
    private(set) var loadedFromLocalCache = false
    private(set) var exportableLRC: String?
    private(set) var isUserSelectedOverride = false

    let client: SubsonicClient
    var allowsExternalFallback: Bool
    private let externalProvider: (any ExternalLyricsProvider)?
    private let diskCache: LyricsDiskCache?
    private let userOverrideStore: UserLyricsOverrideStore?
    private let aiService: any AIMusicService
    private var activeLoadID = UUID()
    private var activeOnlineFetchID: UUID?
    private var activeTranslationID: UUID?
    private var currentLoadedSongID: String?
    private var prefetchKey: CacheKey?
    private var prefetchTask: Task<Void, Never>?

    init(
        client: SubsonicClient,
        allowsExternalFallback: Bool = true,
        externalProvider: (any ExternalLyricsProvider)? = LRCLIBLyricsProvider(),
        diskCache: LyricsDiskCache? = .shared,
        userOverrideStore: UserLyricsOverrideStore? = .shared,
        aiService: any AIMusicService = DeepSeekService()
    ) {
        self.client = client
        self.allowsExternalFallback = allowsExternalFallback
        self.externalProvider = externalProvider
        self.diskCache = client.isDemoMode ? nil : diskCache
        self.userOverrideStore = client.isDemoMode ? nil : userOverrideStore
        self.aiService = aiService
    }

    static func accountCacheKey(for client: SubsonicClient) -> String {
        client.accountIdentity
    }

    /// Pre-upgrade lowercased key retained solely for one-time read migration
    /// so existing on-device caches remain usable without losing case-sensitive isolation.
    static func legacyAccountCacheKey(for client: SubsonicClient) -> String {
        let host = client.baseURL.absoluteString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let user = client.username
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return "\(host)|\(user)"
    }

    static func clearSharedCache() {
        LyricsPrefetchCache.shared.removeAll()
    }

    static func clearDiskCache(for client: SubsonicClient) {
        LyricsPrefetchCache.shared.removeAll()
        LyricsDiskCache.shared.clearAccount(accountKey: accountCacheKey(for: client))
    }

    func cachedLyrics(for songID: String) -> [LyricLine]? {
        let key = CacheKey(connectionID: client.connectionID, songID: songID)
        guard case let .lyrics(lines, _, _, _) = LyricsPrefetchCache.shared.cached(for: key) else {
            return nil
        }
        return lines
    }

    func load(for song: NowPlayingSong, forceReload: Bool = false) async {
        let loadID = UUID()
        activeLoadID = loadID
        activeOnlineFetchID = nil
        isFetchingOnlineLyrics = false

        let isSameSongReload = forceReload
            && currentLoadedSongID == song.id
            && !lyrics.isEmpty
        if !isSameSongReload {
            activeTranslationID = nil
            isTranslatingWithAI = false
        }

        let key = CacheKey(connectionID: client.connectionID, songID: song.id)

        if !forceReload,
           let cached = LyricsPrefetchCache.shared.cached(for: key) {
            apply(cached, songID: song.id)
            isLoading = false
            return
        }

        let preserveExistingCacheOnEmpty = forceReload
        if !isSameSongReload {
            isLoading = true
            lyrics = []
            errorMessage = nil
            onlineFetchNotice = nil
            lyricsOrigin = nil
            loadedFromLocalCache = false
            exportableLRC = nil
            currentLoadedSongID = nil
        } else {
            onlineFetchNotice = nil
        }
        defer {
            if activeLoadID == loadID {
                isLoading = false
            }
        }

        do {
            let outcome = try await fetchAndParse(
                song: song,
                key: key,
                bypassDiskCache: forceReload,
                preserveExistingCacheOnEmpty: preserveExistingCacheOnEmpty
            )
            try Task.checkCancellation()
            guard activeLoadID == loadID else { return }
            switch outcome {
            case .lyrics:
                if isSameSongReload {
                    activeTranslationID = nil
                    isTranslatingWithAI = false
                }
                apply(outcome, songID: song.id)
            case let .empty(message):
                if isSameSongReload {
                    onlineFetchNotice = "重新加载歌词未匹配到新内容，已保留当前歌词。"
                } else {
                    apply(.empty(message), songID: song.id)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard activeLoadID == loadID else { return }
            if isSameSongReload {
                onlineFetchNotice = "重新加载歌词失败：\(error.localizedDescription)，已保留当前歌词。"
            } else {
                errorMessage = "歌词获取失败：\(error.localizedDescription)"
            }
        }
    }

    func dismissOnlineFetchNotice() {
        onlineFetchNotice = nil
    }

    func presentNotice(_ message: String) {
        onlineFetchNotice = message
    }

    /// Translates the currently displayed lyrics line-by-line into context-aware
    /// Simplified Chinese using DeepSeek, preserving word-by-word syllables and
    /// writing the result back to local memory & disk cache.
    func translateLyricsWithAI(
        for song: NowPlayingSong,
        configuration: AIConfiguration,
        isAutomatic: Bool = false
    ) async {
        guard !lyrics.isEmpty, !isTranslatingWithAI else { return }

        let initialLoadID = activeLoadID
        let translationID = UUID()
        activeTranslationID = translationID
        let sourceLines = lyrics
        let sourceOrigin = lyricsOrigin ?? .navidrome
        isTranslatingWithAI = true
        if !isAutomatic {
            onlineFetchNotice = nil
        }
        defer {
            if activeTranslationID == translationID {
                activeTranslationID = nil
                isTranslatingWithAI = false
            }
        }

        do {
            let translations = try await aiService.translateLyrics(
                song: song,
                lines: sourceLines,
                configuration: configuration
            )
            try Task.checkCancellation()
            guard activeLoadID == initialLoadID,
                  activeTranslationID == translationID else {
                return
            }

            var appliedCount = 0
            let updatedLines = sourceLines.enumerated().map { index, line -> LyricLine in
                if let translated = translations[index]?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !translated.isEmpty {
                    appliedCount += 1
                    return line.attachingTranslation(translated)
                }
                return line
            }
            guard appliedCount > 0 else {
                if !isAutomatic {
                    onlineFetchNotice = "AI 未返回新的简体中文译文，已保留当前歌词。"
                }
                return
            }

            let formattedLRC = LRCFormatter.format(
                lines: updatedLines,
                title: song.title,
                artist: song.artist,
                album: song.album
            )
            let key = CacheKey(connectionID: client.connectionID, songID: song.id)
            let outcome = CachedOutcome.lyrics(
                lines: updatedLines,
                origin: sourceOrigin,
                exportableLRC: formattedLRC,
                fromLocalCache: loadedFromLocalCache
            )
            LyricsPrefetchCache.shared.store(outcome, for: key)

            let accountKey = Self.accountCacheKey(for: client)
            AITranslationRecordStore.shared.recordTranslation(
                accountKey: accountKey,
                songID: song.id,
                title: song.title,
                artist: song.artist,
                album: song.album,
                lineCount: appliedCount,
                model: configuration.model
            )

            if let userOverrideStore, isUserSelectedOverride {
                let existingOverride = await Self.loadUserOverrideRecord(
                    store: userOverrideStore,
                    accountKey: accountKey,
                    songID: song.id
                )
                let persistedTracks = Self.makePersistedTracksWithTranslations(
                    from: updatedLines,
                    existingTracks: existingOverride?.structuredTracks,
                    song: song
                )
                await Self.saveUserOverrideRecord(
                    UserLyricsOverrideRecord(
                        songID: song.id,
                        origin: .lrclibSelected,
                        rawLRC: formattedLRC,
                        structuredTracks: persistedTracks,
                        selectedTitle: existingOverride?.selectedTitle,
                        selectedAlbum: existingOverride?.selectedAlbum,
                        savedAt: Date()
                    ),
                    store: userOverrideStore,
                    accountKey: accountKey
                )
            } else if let diskCache {
                let legacyAccountKey = Self.legacyAccountCacheKey(for: client)
                let existingRecord = await Self.loadDiskRecord(
                    diskCache: diskCache,
                    accountKey: accountKey,
                    legacyAccountKey: legacyAccountKey,
                    songID: song.id
                )
                let persistedTracks = Self.makePersistedTracksWithTranslations(
                    from: updatedLines,
                    existingTracks: existingRecord?.structuredTracks,
                    song: song
                )
                await Self.saveDiskRecord(
                    CachedLyricsRecord(
                        songID: song.id,
                        origin: sourceOrigin,
                        rawLRC: formattedLRC,
                        structuredTracks: persistedTracks,
                        savedAt: Date()
                    ),
                    diskCache: diskCache,
                    accountKey: accountKey
                )
            }

            guard activeLoadID == initialLoadID,
                  activeTranslationID == translationID else {
                return
            }
            apply(outcome, songID: song.id)
        } catch is CancellationError {
            return
        } catch {
            guard activeLoadID == initialLoadID,
                  activeTranslationID == translationID else {
                return
            }
            if !isAutomatic {
                onlineFetchNotice = "AI 歌词翻译失败：\(error.localizedDescription)"
            }
        }
    }

    nonisolated static func makePersistedTracksWithTranslations(
        from lines: [LyricLine],
        existingTracks: [SubsonicStructuredLyrics]?,
        song: NowPlayingSong
    ) -> [SubsonicStructuredLyrics] {
        let translationLines = lines.compactMap { line -> SubsonicStructuredLyricLine? in
            guard let translation = line.translation?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !translation.isEmpty else {
                return nil
            }
            return SubsonicStructuredLyricLine(
                start: Int((max(line.time, 0) * 1_000).rounded()),
                value: translation
            )
        }
        let translationTrack = SubsonicStructuredLyrics(
            displayArtist: song.artist,
            displayTitle: song.title,
            lang: "zho",
            kind: "translation",
            synced: true,
            line: translationLines,
            cueLine: nil
        )

        if var tracks = existingTracks, !tracks.isEmpty {
            tracks.removeAll { $0.kind?.lowercased() == "translation" }
            if !translationLines.isEmpty {
                tracks.append(translationTrack)
            }
            return tracks
        }

        let mainTrack: SubsonicStructuredLyrics
        if lines.contains(where: \.isSyllableSynced) {
            let cueLines = lines.map { line -> SubsonicStructuredCueLine in
                let startMS = Int((max(line.time, 0) * 1_000).rounded())
                let endMS: Int? = line.duration.map {
                    Int((max(line.time + $0, line.time) * 1_000).rounded())
                }
                let cues = line.syllables.map { syllable in
                    SubsonicStructuredCue(
                        start: Int((max(syllable.startTime, 0) * 1_000).rounded()),
                        end: Int((max(syllable.endTime, syllable.startTime) * 1_000).rounded()),
                        value: syllable.text
                    )
                }
                return SubsonicStructuredCueLine(
                    start: startMS,
                    end: endMS,
                    value: line.text,
                    cue: cues.isEmpty ? nil : cues
                )
            }
            mainTrack = SubsonicStructuredLyrics(
                displayArtist: song.artist,
                displayTitle: song.title,
                lang: nil,
                kind: "main",
                synced: true,
                line: nil,
                cueLine: cueLines
            )
        } else {
            let mainLines = lines.map { line in
                SubsonicStructuredLyricLine(
                    start: Int((max(line.time, 0) * 1_000).rounded()),
                    value: line.text
                )
            }
            mainTrack = SubsonicStructuredLyrics(
                displayArtist: song.artist,
                displayTitle: song.title,
                lang: nil,
                kind: "main",
                synced: true,
                line: mainLines,
                cueLine: nil
            )
        }

        return translationLines.isEmpty ? [mainTrack] : [mainTrack, translationTrack]
    }

    /// Explicitly fetches lyrics from the online provider (LRCLIB), even when local cache
    /// or Navidrome already provides lyrics. On success, replaces current lyrics and writes
    /// back to local disk cache; on miss/failure, preserves any currently displayed lyrics.
    func loadFromOnlineLyrics(for song: NowPlayingSong) async {
        guard !client.isDemoMode, let externalProvider else {
            onlineFetchNotice = "当前模式不支持在线获取歌词。"
            return
        }

        let loadID = UUID()
        let fetchID = UUID()
        activeLoadID = loadID
        activeOnlineFetchID = fetchID
        isFetchingOnlineLyrics = true
        onlineFetchNotice = nil
        defer {
            if activeOnlineFetchID == fetchID {
                activeOnlineFetchID = nil
                isFetchingOnlineLyrics = false
            }
        }

        do {
            guard let external = try await externalProvider.fetchLyrics(for: song) else {
                try Task.checkCancellation()
                guard activeLoadID == loadID,
                      activeOnlineFetchID == fetchID else { return }
                if lyrics.isEmpty {
                    errorMessage = "LRCLIB 未匹配到该歌曲的歌词"
                } else {
                    onlineFetchNotice = "LRCLIB 未匹配到该歌曲的歌词，已保留当前歌词。"
                }
                return
            }
            try Task.checkCancellation()
            let parsed = try await Self.buildLyrics(
                from: .text(external.rawLRC),
                songDuration: song.duration
            )
            try Task.checkCancellation()
            guard activeLoadID == loadID,
                  activeOnlineFetchID == fetchID else { return }
            guard !parsed.isEmpty else {
                if lyrics.isEmpty {
                    errorMessage = "在线歌词解析失败"
                } else {
                    onlineFetchNotice = "在线歌词解析失败，已保留当前歌词。"
                }
                return
            }

            let key = CacheKey(connectionID: client.connectionID, songID: song.id)
            let outcome = CachedOutcome.lyrics(
                lines: parsed,
                origin: external.origin,
                exportableLRC: external.rawLRC,
                fromLocalCache: false
            )
            LyricsPrefetchCache.shared.store(outcome, for: key)
            if let diskCache {
                let accountKey = Self.accountCacheKey(for: client)
                await Self.saveDiskRecord(
                    CachedLyricsRecord(
                        songID: song.id,
                        origin: external.origin,
                        rawLRC: external.rawLRC,
                        structuredTracks: nil,
                        savedAt: Date()
                    ),
                    diskCache: diskCache,
                    accountKey: accountKey
                )
            }
            guard activeLoadID == loadID,
                  activeOnlineFetchID == fetchID else { return }
            activeTranslationID = nil
            isTranslatingWithAI = false
            apply(outcome, songID: song.id)
        } catch is CancellationError {
            return
        } catch {
            guard activeLoadID == loadID,
                  activeOnlineFetchID == fetchID else { return }
            if lyrics.isEmpty {
                errorMessage = "在线歌词库（LRCLIB）连接失败：\(error.localizedDescription)"
            } else {
                onlineFetchNotice = "在线歌词获取失败：\(error.localizedDescription)，已保留当前歌词。"
            }
        }
    }

    /// Searches LRCLIB for multiple candidate versions of a song so the user can
    /// compare album/duration/preview lines and pick the exact matching version.
    func searchOnlineCandidates(for song: NowPlayingSong) async throws -> [ExternalLyricsCandidate] {
        guard !client.isDemoMode, let externalProvider else {
            return []
        }
        return try await externalProvider.searchCandidates(for: song)
    }

    /// Applies a candidate manually chosen by the user and persists it into the
    /// cache-immune `UserLyricsOverrideStore` under `Application Support`.
    @discardableResult
    func applySelectedCandidate(
        _ candidate: ExternalLyricsCandidate,
        for song: NowPlayingSong
    ) async -> Bool {
        let loadID = UUID()
        activeLoadID = loadID
        activeOnlineFetchID = nil
        isFetchingOnlineLyrics = false
        onlineFetchNotice = nil

        do {
            let parsed = try await Self.buildLyrics(
                from: .text(candidate.rawLRC),
                songDuration: song.duration
            )
            try Task.checkCancellation()
            guard activeLoadID == loadID else { return false }
            guard !parsed.isEmpty else {
                onlineFetchNotice = "所选歌词版本内容无法解析，已保留当前歌词。"
                return false
            }

            let key = CacheKey(connectionID: client.connectionID, songID: song.id)
            let outcome = CachedOutcome.lyrics(
                lines: parsed,
                origin: .lrclibSelected,
                exportableLRC: candidate.rawLRC,
                fromLocalCache: false
            )
            LyricsPrefetchCache.shared.store(outcome, for: key)

            if let userOverrideStore {
                let accountKey = Self.accountCacheKey(for: client)
                await Self.saveUserOverrideRecord(
                    UserLyricsOverrideRecord(
                        songID: song.id,
                        origin: .lrclibSelected,
                        rawLRC: candidate.rawLRC,
                        structuredTracks: nil,
                        selectedTitle: candidate.trackName,
                        selectedAlbum: candidate.albumName.isEmpty ? nil : candidate.albumName,
                        savedAt: Date()
                    ),
                    store: userOverrideStore,
                    accountKey: accountKey
                )
            }
            guard activeLoadID == loadID else { return false }
            activeTranslationID = nil
            isTranslatingWithAI = false
            apply(outcome, songID: song.id)
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard activeLoadID == loadID else { return false }
            onlineFetchNotice = "应用所选歌词失败：\(error.localizedDescription)"
            return false
        }
    }

    /// Removes any user-selected LRCLIB override for this song and reloads lyrics
    /// directly from the Navidrome server (falling back safely on error).
    func restoreServerLyrics(for song: NowPlayingSong) async {
        let loadID = UUID()
        activeLoadID = loadID
        activeOnlineFetchID = nil
        isFetchingOnlineLyrics = false
        onlineFetchNotice = nil

        let key = CacheKey(connectionID: client.connectionID, songID: song.id)
        let hadExistingLyrics = !lyrics.isEmpty && currentLoadedSongID == song.id

        do {
            let outcome = try await fetchAndParse(
                song: song,
                key: key,
                bypassDiskCache: true,
                bypassUserOverride: true,
                preserveExistingCacheOnEmpty: true
            )
            try Task.checkCancellation()
            guard activeLoadID == loadID else { return }

            switch outcome {
            case .lyrics:
                if let userOverrideStore {
                    let accountKey = Self.accountCacheKey(for: client)
                    await Self.removeUserOverrideRecord(
                        store: userOverrideStore,
                        accountKey: accountKey,
                        songID: song.id
                    )
                }
                activeTranslationID = nil
                isTranslatingWithAI = false
                apply(outcome, songID: song.id)
            case let .empty(message):
                if let userOverrideStore {
                    let accountKey = Self.accountCacheKey(for: client)
                    await Self.removeUserOverrideRecord(
                        store: userOverrideStore,
                        accountKey: accountKey,
                        songID: song.id
                    )
                }
                if let diskCache {
                    let accountKey = Self.accountCacheKey(for: client)
                    await Self.removeDiskRecord(
                        diskCache: diskCache,
                        accountKey: accountKey,
                        songID: song.id
                    )
                }
                LyricsPrefetchCache.shared.remove(for: key)
                activeTranslationID = nil
                isTranslatingWithAI = false
                apply(.empty(message), songID: song.id)
            }
        } catch is CancellationError {
            return
        } catch {
            guard activeLoadID == loadID else { return }
            if hadExistingLyrics {
                onlineFetchNotice = "恢复服务器原歌词失败：\(error.localizedDescription)，已保留当前歌词。"
            } else {
                errorMessage = "恢复服务器原歌词失败：\(error.localizedDescription)"
            }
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
            _ = try? await self.fetchAndParse(
                song: song,
                key: key,
                bypassDiskCache: false
            )
        }
    }

    private func apply(_ outcome: CachedOutcome, songID: String) {
        currentLoadedSongID = songID
        switch outcome {
        case let .lyrics(loadedLyrics, origin, lrc, fromLocalCache):
            lyrics = loadedLyrics
            lyricsOrigin = origin
            isUserSelectedOverride = origin.isUserProtectedSelection
            exportableLRC = lrc
            loadedFromLocalCache = fromLocalCache
            errorMessage = nil
            Self.onLyricsLoaded?(songID, loadedLyrics)
            PlaybackDiagnosticsLog.shared.record(
                category: "Lyrics",
                event: "loaded",
                fields: [
                    "songID": songID,
                    "origin": origin.rawValue,
                    "fromCache": "\(fromLocalCache)",
                    "lines": "\(loadedLyrics.count)",
                    "syllableSynced": "\(loadedLyrics.contains(where: \.isSyllableSynced))",
                    "firstTime": loadedLyrics.first.map { PlaybackDiagnosticsLog.fmtSeconds($0.time) } ?? "nil",
                    "lastTime": loadedLyrics.last.map { PlaybackDiagnosticsLog.fmtSeconds($0.time) } ?? "nil",
                ]
            )
        case let .empty(message):
            lyrics = []
            lyricsOrigin = nil
            isUserSelectedOverride = false
            exportableLRC = nil
            loadedFromLocalCache = false
            errorMessage = message
            Self.onLyricsLoaded?(songID, [])
            PlaybackDiagnosticsLog.shared.record(
                category: "Lyrics",
                event: "empty",
                fields: [
                    "songID": songID,
                    "reason": message,
                ]
            )
        }
    }

    private func fetchAndParse(
        song: NowPlayingSong,
        key: CacheKey,
        bypassDiskCache: Bool,
        bypassUserOverride: Bool = false,
        preserveExistingCacheOnEmpty: Bool = false
    ) async throws -> CachedOutcome {
        if !bypassDiskCache && !bypassUserOverride {
            if let cached = LyricsPrefetchCache.shared.cached(for: key) {
                return cached
            }
            if let existingTask = LyricsPrefetchCache.shared.inFlightTask(for: key) {
                return try await existingTask.value
            }
        }

        let client = client
        let diskCache = diskCache
        let userOverrideStore = userOverrideStore
        let accountKey = Self.accountCacheKey(for: client)
        let legacyAccountKey = Self.legacyAccountCacheKey(for: client)
        let externalProvider = allowsExternalFallback && !client.isDemoMode
            ? externalProvider
            : nil

        let task = Task<CachedOutcome, Error> {
            // 0. 最高优先级：用户手动选定的 LRCLIB 歌词（保存在独立用户目录，清缓存不丢失）
            if !bypassUserOverride,
               let userOverrideStore,
               let overrideRecord = await Self.loadUserOverrideRecord(
                   store: userOverrideStore,
                   accountKey: accountKey,
                   songID: song.id
               ) {
                try Task.checkCancellation()
                let sourceResult: SubsonicLyricsResult = {
                    if let tracks = overrideRecord.structuredTracks, !tracks.isEmpty {
                        return .structured(tracks)
                    }
                    return .text(overrideRecord.rawLRC)
                }()
                let parsed = try await Self.buildLyrics(
                    from: sourceResult,
                    songDuration: song.duration
                )
                if !parsed.isEmpty {
                    let exportText = overrideRecord.rawLRC.isEmpty
                        ? LRCFormatter.format(
                            lines: parsed,
                            title: song.title,
                            artist: song.artist,
                            album: song.album
                        )
                        : overrideRecord.rawLRC
                    return .lyrics(
                        lines: parsed,
                        origin: .lrclibSelected,
                        exportableLRC: exportText,
                        fromLocalCache: true
                    )
                }
            }

            // 1. 优先读取本机持久化歌词缓存（含此前已回写的 Navidrome / LRCLIB 歌词）
            if !bypassDiskCache,
               let diskCache,
               let diskRecord = await Self.loadDiskRecord(
                   diskCache: diskCache,
                   accountKey: accountKey,
                   legacyAccountKey: legacyAccountKey,
                   songID: song.id
               ) {
                try Task.checkCancellation()
                let sourceResult: SubsonicLyricsResult = {
                    if let tracks = diskRecord.structuredTracks, !tracks.isEmpty {
                        return .structured(tracks)
                    }
                    return .text(diskRecord.rawLRC)
                }()
                let parsed = try await Self.buildLyrics(
                    from: sourceResult,
                    songDuration: song.duration
                )
                if !parsed.isEmpty {
                    let exportText = diskRecord.rawLRC.isEmpty
                        ? LRCFormatter.format(
                            lines: parsed,
                            title: song.title,
                            artist: song.artist,
                            album: song.album
                        )
                        : diskRecord.rawLRC
                    return .lyrics(
                        lines: parsed,
                        origin: diskRecord.origin,
                        exportableLRC: exportText,
                        fromLocalCache: true
                    )
                }
            }

            // 2. 查询用户自己的 Navidrome 服务器
            if let result = try await client.lyrics(
                songID: song.id,
                artist: song.artist,
                title: song.title
            ) {
                try Task.checkCancellation()
                let parsed = try await Self.buildLyrics(
                    from: result,
                    songDuration: song.duration
                )
                try Task.checkCancellation()
                if !parsed.isEmpty {
                    let structuredTracks: [SubsonicStructuredLyrics]? = {
                        if case let .structured(tracks) = result { return tracks }
                        return nil
                    }()
                    let rawLRC: String = {
                        if case let .text(raw) = result { return raw }
                        return LRCFormatter.format(
                            lines: parsed,
                            title: song.title,
                            artist: song.artist,
                            album: song.album
                        )
                    }()
                    if let diskCache {
                        await Self.saveDiskRecord(
                            CachedLyricsRecord(
                                songID: song.id,
                                origin: .navidrome,
                                rawLRC: rawLRC,
                                structuredTracks: structuredTracks,
                                savedAt: Date()
                            ),
                            diskCache: diskCache,
                            accountKey: accountKey
                        )
                    }
                    return .lyrics(
                        lines: parsed,
                        origin: .navidrome,
                        exportableLRC: rawLRC,
                        fromLocalCache: false
                    )
                }
            }

            // 3. Navidrome 无歌词时，自动回退查询公开的 LRCLIB 在线歌词库，并将结果回写到本地缓存
            if let externalProvider {
                try Task.checkCancellation()
                do {
                    if let external = try await externalProvider.fetchLyrics(for: song) {
                        try Task.checkCancellation()
                        let parsed = try await Self.buildLyrics(
                            from: .text(external.rawLRC),
                            songDuration: song.duration
                        )
                        try Task.checkCancellation()
                        if !parsed.isEmpty {
                            if let diskCache {
                                await Self.saveDiskRecord(
                                    CachedLyricsRecord(
                                        songID: song.id,
                                        origin: external.origin,
                                        rawLRC: external.rawLRC,
                                        structuredTracks: nil,
                                        savedAt: Date()
                                    ),
                                    diskCache: diskCache,
                                    accountKey: accountKey
                                )
                            }
                            return .lyrics(
                                lines: parsed,
                                origin: external.origin,
                                exportableLRC: external.rawLRC,
                                fromLocalCache: false
                            )
                        }
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    return .empty("服务器暂无歌词，在线歌词库（LRCLIB）连接失败：\(error.localizedDescription)")
                }
                return .empty("当前歌曲暂无歌词（服务器与 LRCLIB 均未匹配到）")
            }

            return .empty("当前歌曲暂无歌词")
        }
        if !bypassDiskCache {
            LyricsPrefetchCache.shared.setInFlight(task, for: key)
        }

        do {
            let outcome = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                Task { @MainActor in
                    // Keep shared prefetch alive if another consumer may await it;
                    // only cancel if this key has no active prefetch.
                }
            }
            if !bypassDiskCache {
                LyricsPrefetchCache.shared.setInFlight(nil, for: key)
            }
            switch outcome {
            case .lyrics:
                LyricsPrefetchCache.shared.store(outcome, for: key)
            case .empty:
                if !preserveExistingCacheOnEmpty {
                    LyricsPrefetchCache.shared.store(outcome, for: key)
                }
            }
            return outcome
        } catch {
            if !bypassDiskCache {
                LyricsPrefetchCache.shared.setInFlight(nil, for: key)
            }
            throw error
        }
    }

    @concurrent
    private nonisolated static func loadDiskRecord(
        diskCache: LyricsDiskCache,
        accountKey: String,
        legacyAccountKey: String? = nil,
        songID: String
    ) async -> CachedLyricsRecord? {
        diskCache.load(
            accountKey: accountKey,
            legacyAccountKey: legacyAccountKey,
            songID: songID
        )
    }

    @concurrent
    private nonisolated static func saveDiskRecord(
        _ record: CachedLyricsRecord,
        diskCache: LyricsDiskCache,
        accountKey: String
    ) async {
        diskCache.save(record, accountKey: accountKey)
    }

    @concurrent
    private nonisolated static func removeDiskRecord(
        diskCache: LyricsDiskCache,
        accountKey: String,
        songID: String
    ) async {
        diskCache.remove(accountKey: accountKey, songID: songID)
    }

    @concurrent
    private nonisolated static func loadUserOverrideRecord(
        store: UserLyricsOverrideStore,
        accountKey: String,
        songID: String
    ) async -> UserLyricsOverrideRecord? {
        store.load(accountKey: accountKey, songID: songID)
    }

    @concurrent
    private nonisolated static func saveUserOverrideRecord(
        _ record: UserLyricsOverrideRecord,
        store: UserLyricsOverrideStore,
        accountKey: String
    ) async {
        store.save(record, accountKey: accountKey)
    }

    @concurrent
    private nonisolated static func removeUserOverrideRecord(
        store: UserLyricsOverrideStore,
        accountKey: String,
        songID: String
    ) async {
        store.remove(accountKey: accountKey, songID: songID)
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
            let yrcLyrics = LyricParser.parseYRC(
                safeRaw,
                maxLines: Self.maximumLyricLineCount
            )
            if !yrcLyrics.isEmpty {
                loadedLyrics = yrcLyrics
            } else {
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
            }
        case let .structured(tracks):
            loadedLyrics = makeStructuredLyrics(
                from: tracks,
                songDuration: songDuration
            )
        }
        try Task.checkCancellation()
        let normalized = extractBilingualTranslations(in: loadedLyrics)
        return Array(normalized.prefix(Self.maximumLyricLineCount))
    }

    /// Detects common inline and dual-line bilingual LRC layouts (e.g. English/Japanese/Korean
    /// original paired with Chinese translation) when no separate translation track was provided,
    /// splitting the translation into `LyricLine.translation` so it renders in a smaller secondary font.
    nonisolated static func extractBilingualTranslations(
        in lines: [LyricLine]
    ) -> [LyricLine] {
        guard !lines.isEmpty, !lines.contains(where: \.hasTranslation) else {
            return lines
        }

        // 1. Check for same-timestamp bilingual line pairs (classic dual-line LRC).
        var pairMatchCount = 0
        var scanIndex = 0
        while scanIndex + 1 < lines.count {
            let first = lines[scanIndex]
            let second = lines[scanIndex + 1]
            if isBilingualPair(first: first, second: second) {
                pairMatchCount += 1
                scanIndex += 2
            } else {
                scanIndex += 1
            }
        }

        let afterPairMerge: [LyricLine]
        let requiredPairs = lines.count <= 2 ? 1 : 2
        if pairMatchCount >= requiredPairs {
            var merged: [LyricLine] = []
            merged.reserveCapacity(lines.count - pairMatchCount)
            var index = 0
            while index < lines.count {
                if index + 1 < lines.count,
                   isBilingualPair(first: lines[index], second: lines[index + 1]) {
                    let primary = lines[index]
                    let secondary = lines[index + 1]
                    let combinedDuration: TimeInterval? = {
                        switch (primary.duration, secondary.duration) {
                        case let (a?, b?): max(a, b)
                        case let (a?, nil): a
                        case let (nil, b?): b
                        case (nil, nil): nil
                        }
                    }()
                    merged.append(
                        LyricLine(
                            id: primary.id,
                            time: primary.time,
                            duration: combinedDuration,
                            text: primary.text,
                            syllables: primary.syllables,
                            romanization: primary.romanization,
                            romanizationSyllables: primary.romanizationSyllables,
                            translation: secondary.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        )
                    )
                    index += 2
                } else {
                    merged.append(lines[index])
                    index += 1
                }
            }
            afterPairMerge = merged
        } else {
            afterPairMerge = lines
        }

        // 2. Split single-line inline bilingual entries (delimiters, parentheses, or full Latin + Chinese).
        return afterPairMerge.map { line in
            guard !line.hasTranslation, !line.isSyllableSynced,
                  let split = splitInlineBilingual(line.text) else {
                return line
            }
            return LyricLine(
                id: line.id,
                time: line.time,
                duration: line.duration,
                text: split.original,
                syllables: line.syllables,
                romanization: line.romanization,
                romanizationSyllables: line.romanizationSyllables,
                translation: split.translation
            )
        }
    }

    private nonisolated static func isBilingualPair(
        first: LyricLine,
        second: LyricLine
    ) -> Bool {
        guard !first.isSyllableSynced,
              !second.isSyllableSynced,
              abs(second.time - first.time) <= 0.05 else {
            return false
        }
        let primaryText = first.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let secondaryText = second.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !primaryText.isEmpty,
              !secondaryText.isEmpty,
              primaryText != secondaryText else {
            return false
        }
        return isForeignPrimaryText(primaryText) && isChineseTranslationText(secondaryText)
    }

    private nonisolated static func splitInlineBilingual(
        _ raw: String
    ) -> (original: String, translation: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Pattern A: Explicit bilingual delimiters (` / `, ` | `, ` ｜ `, ` ／ `, newline, or wide gap).
        let explicitDelimiters = ["\n", " / ", " ｜ ", " | ", " ／ ", "   "]
        for delimiter in explicitDelimiters {
            let parts = trimmed
                .components(separatedBy: delimiter)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if parts.count == 2,
               isForeignPrimaryText(parts[0]),
               isChineseTranslationText(parts[1]) {
                return (parts[0], parts[1])
            }
        }

        // Pattern B: Trailing parenthesized Chinese translation, e.g. "Hello world (你好世界)".
        let bracketPairs: [(Character, Character)] = [("(", ")"), ("（", "）")]
        for (open, close) in bracketPairs where trimmed.last == close {
            if let openIndex = trimmed.lastIndex(of: open), openIndex > trimmed.startIndex {
                let left = String(trimmed[..<openIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
                let innerStart = trimmed.index(after: openIndex)
                let innerEnd = trimmed.index(before: trimmed.endIndex)
                let right = String(trimmed[innerStart..<innerEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
                if left.count >= 6,
                   isForeignPrimaryText(left),
                   isChineseTranslationText(right) {
                    return (left, right)
                }
            }
        }

        // Pattern C: Full English sentence (>= 3 Latin words, 0 Han) directly followed by Chinese translation (>= 3 Han, 0 Latin).
        if let firstHanScalarIndex = trimmed.unicodeScalars.firstIndex(where: isHanScalar) {
            let splitIndex = String.Index(firstHanScalarIndex, within: trimmed) ?? trimmed.endIndex
            if splitIndex > trimmed.startIndex {
                let left = String(trimmed[..<splitIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
                let right = String(trimmed[splitIndex...]).trimmingCharacters(in: .whitespacesAndNewlines)
                let latinWords = left.split(whereSeparator: \.isWhitespace)
                    .filter { $0.unicodeScalars.contains(where: isLatinLetter) }
                let hanCount = right.unicodeScalars.filter(isHanScalar).count
                let rightHasLatin = right.unicodeScalars.contains(where: isLatinLetter)
                if latinWords.count >= 3,
                   !left.unicodeScalars.contains(where: isHanScalar),
                   hanCount >= 3,
                   !rightHasLatin,
                   isForeignPrimaryText(left),
                   isChineseTranslationText(right) {
                    return (left, right)
                }
            }
        }

        return nil
    }

    private nonisolated static func isForeignPrimaryText(_ text: String) -> Bool {
        var totalLetters = 0
        var latinLetters = 0
        var kanaOrHangul = 0
        var hanCount = 0

        for scalar in text.unicodeScalars {
            if isLatinLetter(scalar) {
                latinLetters += 1
                totalLetters += 1
            } else if isKanaOrHangulScalar(scalar) {
                kanaOrHangul += 1
                totalLetters += 1
            } else if isHanScalar(scalar) {
                hanCount += 1
                totalLetters += 1
            }
        }
        guard totalLetters >= 2 else { return false }
        // Pure Latin lyrics (no Han), or Japanese/Korean lyrics (contains Kana/Hangul).
        if kanaOrHangul >= 2 {
            return true
        }
        return hanCount == 0 && Double(latinLetters) / Double(totalLetters) >= 0.7
    }

    private nonisolated static func isChineseTranslationText(_ text: String) -> Bool {
        var totalLetters = 0
        var hanCount = 0
        var kanaOrHangul = 0

        for scalar in text.unicodeScalars {
            if isHanScalar(scalar) {
                hanCount += 1
                totalLetters += 1
            } else if isKanaOrHangulScalar(scalar) {
                kanaOrHangul += 1
                totalLetters += 1
            } else if isLatinLetter(scalar) {
                totalLetters += 1
            }
        }
        guard hanCount >= 2, kanaOrHangul == 0, totalLetters > 0 else { return false }
        return Double(hanCount) / Double(totalLetters) >= 0.55
    }

    private nonisolated static func isLatinLetter(_ scalar: UnicodeScalar) -> Bool {
        (scalar.value >= 0x0041 && scalar.value <= 0x005A)
            || (scalar.value >= 0x0061 && scalar.value <= 0x007A)
            || (scalar.value >= 0x00C0 && scalar.value <= 0x024F)
    }

    private nonisolated static func isHanScalar(_ scalar: UnicodeScalar) -> Bool {
        (scalar.value >= 0x4E00 && scalar.value <= 0x9FFF)
            || (scalar.value >= 0x3400 && scalar.value <= 0x4DBF)
    }

    private nonisolated static func isKanaOrHangulScalar(_ scalar: UnicodeScalar) -> Bool {
        (scalar.value >= 0x3040 && scalar.value <= 0x30FF)
            || (scalar.value >= 0xAC00 && scalar.value <= 0xD7AF)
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
            return safeTimedLines.enumerated().compactMap { index, item in
                let start = TimeInterval(item.0) / 1_000
                let end = index + 1 < safeTimedLines.count
                    ? TimeInterval(safeTimedLines[index + 1].0) / 1_000
                    : max(songDuration, start + 2)
                let parsed = LyricParser.parseEnhancedLine(
                    startTime: start,
                    rawText: item.1,
                    fallbackEndTime: end
                )
                return parsed.text.isEmpty ? nil : parsed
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
