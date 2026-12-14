import Foundation
import Observation

nonisolated enum AIBatchLayer: String, CaseIterable, Identifiable, Codable, Sendable {
    case artists
    case albums
    case songs
    case lyrics

    var id: String { rawValue }

    var title: String {
        switch self {
        case .artists: "歌手档案"
        case .albums: "专辑导赏"
        case .songs: "歌曲赏析"
        case .lyrics: "外语歌词翻译"
        }
    }

    var shortTitle: String {
        switch self {
        case .artists: "歌手"
        case .albums: "专辑"
        case .songs: "歌曲"
        case .lyrics: "歌词"
        }
    }

    var subtitle: String {
        switch self {
        case .artists: "艺人简介、风格脉络与代表作"
        case .albums: "创作背景、编曲特点与听感导赏"
        case .songs: "单曲客观档案、主观赏析与标签"
        case .lyrics: "仅翻译外语无译文歌词，中文歌自动跳过"
        }
    }

    var systemImage: String {
        switch self {
        case .artists: "person.fill"
        case .albums: "square.stack"
        case .songs: "music.note"
        case .lyrics: "character.bubble"
        }
    }

    static var ordered: [AIBatchLayer] {
        [.artists, .albums, .songs, .lyrics]
    }
}

nonisolated struct AIBatchLayerCoverage: Equatable, Sendable {
    let layer: AIBatchLayer
    let completed: Int
    let skipped: Int
    let total: Int

    var remaining: Int {
        max(0, total - completed - skipped)
    }

    var doneOrSkipped: Int {
        min(total, completed + skipped)
    }

    var fraction: Double {
        guard total > 0 else { return 1 }
        return min(1, Double(doneOrSkipped) / Double(total))
    }
}

nonisolated enum AIBatchRunState: Equatable, Sendable {
    case idle
    case preparing(String)
    case running
    case paused
    case completed
    case stoppedWithError(String)

    var isBusy: Bool {
        switch self {
        case .preparing, .running: true
        case .idle, .paused, .completed, .stoppedWithError: false
        }
    }
}

nonisolated struct AIBatchLyricsPayload: Sendable {
    let lines: [LyricLine]
    let origin: LyricsOrigin
    let rawLRC: String
    let structuredTracks: [SubsonicStructuredLyrics]?
    let isUserOverride: Bool
}

nonisolated struct AIBatchDataset: Sendable {
    let accountKey: String
    let legacyAccountKey: String?
    let artists: [(artist: SubsonicArtist, albums: [SubsonicAlbum], songCount: Int)]
    let albums: [(album: SubsonicAlbum, trackTitles: [String])]
    let songs: [SubsonicSong]
    let lyricsLoader: @Sendable (SubsonicSong) async -> AIBatchLyricsPayload?
}

/// Resumable, rate-limit-friendly 4-layer batch AI enrichment coordinator:
/// Artists -> Albums -> Songs -> Foreign Lyrics Translation.
/// Lives at the app root so closing the Personal Center sheet never interrupts
/// an ongoing run, and every completed item is persisted atomically to disk.
@MainActor
@Observable
final class AIBatchEnrichmentCoordinator {
    var selectedLayers: Set<AIBatchLayer> = Set(AIBatchLayer.allCases)
    private(set) var state: AIBatchRunState = .idle
    private(set) var coverage: [AIBatchLayer: AIBatchLayerCoverage] = [:]
    private(set) var isRefreshingCoverage = false
    private(set) var currentLayer: AIBatchLayer?
    private(set) var currentItemTitle: String = ""
    private(set) var processedCount: Int = 0
    private(set) var totalPlannedCount: Int = 0
    private(set) var generatedCount: Int = 0
    private(set) var skippedCount: Int = 0
    private(set) var failedCount: Int = 0
    private(set) var lastNotice: String?

    @ObservationIgnored private let aiService: any AIMusicService
    @ObservationIgnored private let insightCache: AIMusicInsightCache
    @ObservationIgnored private let translationStore: AITranslationRecordStore
    @ObservationIgnored private let lyricsDiskCache: LyricsDiskCache
    @ObservationIgnored private let userOverrideStore: UserLyricsOverrideStore
    @ObservationIgnored private let interItemDelay: Duration
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var activeAccountKey: String = ""

    init(
        aiService: any AIMusicService = DeepSeekService(),
        insightCache: AIMusicInsightCache = .shared,
        translationStore: AITranslationRecordStore = .shared,
        lyricsDiskCache: LyricsDiskCache = .shared,
        userOverrideStore: UserLyricsOverrideStore = .shared,
        interItemDelay: Duration = .milliseconds(250)
    ) {
        self.aiService = aiService
        self.insightCache = insightCache
        self.translationStore = translationStore
        self.lyricsDiskCache = lyricsDiskCache
        self.userOverrideStore = userOverrideStore
        self.interItemDelay = interItemDelay
    }

    var isActive: Bool { state.isBusy }

    var progressFraction: Double {
        guard totalPlannedCount > 0 else { return state == .completed ? 1 : 0 }
        return min(1, Double(processedCount) / Double(totalPlannedCount))
    }

    var selectedRemainingEstimate: Int {
        AIBatchLayer.ordered
            .filter { selectedLayers.contains($0) }
            .reduce(0) { $0 + (coverage[$1]?.remaining ?? 0) }
    }

    var selectedCompletedCount: Int {
        AIBatchLayer.ordered
            .filter { selectedLayers.contains($0) }
            .reduce(0) { $0 + (coverage[$1]?.completed ?? 0) }
    }

    func resetForAccountSwitch() {
        activeTask?.cancel()
        activeTask = nil
        activeAccountKey = ""
        state = .idle
        coverage = [:]
        currentLayer = nil
        currentItemTitle = ""
        processedCount = 0
        totalPlannedCount = 0
        generatedCount = 0
        skippedCount = 0
        failedCount = 0
        lastNotice = nil
    }

    func toggleLayer(_ layer: AIBatchLayer) {
        guard !isActive else { return }
        if selectedLayers.contains(layer) {
            selectedLayers.remove(layer)
        } else {
            selectedLayers.insert(layer)
        }
    }

    /// Prioritizes Favorites first, then frequently played songs, then remaining library tracks.
    nonisolated static func prioritizeSongs(
        songs: [SubsonicSong],
        favorites: [SubsonicSong],
        history: [ListeningHistoryItem]
    ) -> [SubsonicSong] {
        let favIDs = Set(favorites.map(\.id))
        let historyByID = Dictionary(uniqueKeysWithValues: history.map { ($0.id, $0) })
        let unique = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }).values
        return unique.sorted { lhs, rhs in
            let lFav = favIDs.contains(lhs.id)
            let rFav = favIDs.contains(rhs.id)
            if lFav != rFav { return lFav }

            let lPlays = historyByID[lhs.id]?.playCount ?? 0
            let rPlays = historyByID[rhs.id]?.playCount ?? 0
            if lPlays != rPlays { return lPlays > rPlays }

            let lLast = historyByID[lhs.id]?.lastPlayedAt ?? .distantPast
            let rLast = historyByID[rhs.id]?.lastPlayedAt ?? .distantPast
            if lLast != rLast { return lLast > rLast }

            if lhs.album != rhs.album {
                return lhs.album.localizedStandardCompare(rhs.album) == .orderedAscending
            }
            if lhs.title != rhs.title {
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
            return lhs.id < rhs.id
        }
    }

    /// Computes exact per-layer coverage from the connected Navidrome library & local caches.
    func refreshCoverage(
        session: NavidromeSession,
        catalog: LibrarySongCatalogStore
    ) async {
        guard let client = session.client, !session.isDemoMode else {
            coverage = [:]
            return
        }
        isRefreshingCoverage = true
        defer { isRefreshingCoverage = false }

        let accountKey = NaviLyricsStore.accountCacheKey(for: client)
        let legacyAccountKey = NaviLyricsStore.legacyAccountCacheKey(for: client)
        activeAccountKey = accountKey

        let albums = session.albums
        let artists: [SubsonicArtist]
        if let fetched = try? await client.artists(), !fetched.isEmpty {
            artists = fetched
        } else {
            // Derive distinct artists from albums as resilient offline fallback.
            let names = Set(albums.map(\.artist).filter { !$0.isEmpty })
            artists = names.sorted().map { name in
                SubsonicArtist(
                    id: name.lowercased(),
                    name: name,
                    albumCount: albums.filter { $0.artist.caseInsensitiveCompare(name) == .orderedSame }.count
                )
            }
        }
        let cachedSongs = catalog.availableSongs(for: session.activeLibraryIdentifier)
        let songs: [SubsonicSong]
        if !cachedSongs.isEmpty {
            songs = cachedSongs
        } else if !albums.isEmpty {
            songs = (try? await catalog.songs(for: albums, using: client)) ?? []
        } else {
            songs = []
        }

        let insightCache = self.insightCache
        let translationStore = self.translationStore
        let computed = await Task.detached(priority: .utility) {
            Self.computeCoverage(
                accountKey: accountKey,
                legacyAccountKey: legacyAccountKey,
                artistIDs: artists.map(\.id),
                albumIDs: albums.map(\.id),
                songIDs: songs.map(\.id),
                insightCache: insightCache,
                translationStore: translationStore
            )
        }.value

        guard activeAccountKey == accountKey else { return }
        coverage = computed
    }

    nonisolated static func computeCoverage(
        accountKey: String,
        legacyAccountKey: String?,
        artistIDs: [String],
        albumIDs: [String],
        songIDs: [String],
        insightCache: AIMusicInsightCache,
        translationStore: AITranslationRecordStore
    ) -> [AIBatchLayer: AIBatchLayerCoverage] {
        let artistsDone = artistIDs.filter {
            insightCache.hasCached(accountKey: accountKey, legacyAccountKey: legacyAccountKey, targetKey: "artist-\($0)")
        }.count
        let albumsDone = albumIDs.filter {
            insightCache.hasCached(accountKey: accountKey, legacyAccountKey: legacyAccountKey, targetKey: "album-\($0)")
        }.count
        let songsDone = songIDs.filter {
            insightCache.hasCached(accountKey: accountKey, legacyAccountKey: legacyAccountKey, targetKey: "song-\($0)")
        }.count
        let translatedIDs = translationStore.translatedSongIDs(accountKey: accountKey)
        let skippedIDs = translationStore.skippedSongIDs(accountKey: accountKey)
        let songIDSet = Set(songIDs)
        let lyricsDone = songIDSet.intersection(translatedIDs).count
        let lyricsSkipped = songIDSet.subtracting(translatedIDs).intersection(skippedIDs).count

        return [
            .artists: AIBatchLayerCoverage(layer: .artists, completed: artistsDone, skipped: 0, total: artistIDs.count),
            .albums: AIBatchLayerCoverage(layer: .albums, completed: albumsDone, skipped: 0, total: albumIDs.count),
            .songs: AIBatchLayerCoverage(layer: .songs, completed: songsDone, skipped: 0, total: songIDs.count),
            .lyrics: AIBatchLayerCoverage(layer: .lyrics, completed: lyricsDone, skipped: lyricsSkipped, total: songIDSet.count),
        ]
    }

    /// Starts a live 4-layer batch run against the connected Navidrome server.
    func start(
        session: NavidromeSession,
        catalog: LibrarySongCatalogStore,
        favorites: FavoritesStore,
        history: ListeningHistoryStore,
        settings: AppSettings
    ) {
        guard !isActive else { return }
        guard let configuration = settings.aiConfiguration else {
            state = .stoppedWithError("尚未配置 DeepSeek API Key，请先在下方填写并测试连接。")
            return
        }
        guard let client = session.client, !session.isDemoMode else {
            state = .stoppedWithError("当前处于演示模式或未连接音乐库。")
            return
        }
        let layers = AIBatchLayer.ordered.filter { selectedLayers.contains($0) }
        guard !layers.isEmpty else {
            state = .stoppedWithError("请至少勾选 1 个 AI 补全维度。")
            return
        }

        let accountKey = NaviLyricsStore.accountCacheKey(for: client)
        let legacyAccountKey = NaviLyricsStore.legacyAccountCacheKey(for: client)
        let libraryIdentifier = session.activeLibraryIdentifier
        let allowOnlineLyrics = settings.onlineLyricsFallbackEnabled
        activeAccountKey = accountKey
        lastNotice = nil
        state = .preparing("正在盘点曲库与本地缓存…")

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let dataset = await self.buildLiveDataset(
                client: client,
                session: session,
                catalog: catalog,
                favorites: favorites,
                history: history,
                accountKey: accountKey,
                legacyAccountKey: legacyAccountKey,
                libraryIdentifier: libraryIdentifier,
                allowOnlineLyrics: allowOnlineLyrics
            )
            guard !Task.isCancelled else { return }
            await self.runBatch(dataset: dataset, layers: layers, configuration: configuration)
        }
    }

    /// Direct entry point for deterministic unit testing with injected datasets.
    func run(
        dataset: AIBatchDataset,
        layers: [AIBatchLayer]? = nil,
        configuration: AIConfiguration
    ) async {
        activeTask?.cancel()
        activeTask = nil
        let targetLayers = (layers ?? AIBatchLayer.ordered.filter { selectedLayers.contains($0) })
        activeAccountKey = dataset.accountKey
        await runBatch(dataset: dataset, layers: targetLayers, configuration: configuration)
    }

    func pause() {
        guard isActive else { return }
        activeTask?.cancel()
        activeTask = nil
        state = .paused
        lastNotice = "已暂停 · 已完成的 \(generatedCount) 条已保存在本机，下次可继续补全。"
    }

    func stop() {
        activeTask?.cancel()
        activeTask = nil
        state = .idle
        currentLayer = nil
        currentItemTitle = ""
        lastNotice = nil
    }

    // MARK: - Live Dataset Builder

    private func buildLiveDataset(
        client: SubsonicClient,
        session: NavidromeSession,
        catalog: LibrarySongCatalogStore,
        favorites: FavoritesStore,
        history: ListeningHistoryStore,
        accountKey: String,
        legacyAccountKey: String?,
        libraryIdentifier: String,
        allowOnlineLyrics: Bool
    ) async -> AIBatchDataset {
        let albums = session.albums
        state = .preparing("正在读取艺人列表…")
        let rawArtists = (try? await client.artists()) ?? []

        state = .preparing("正在索引全库曲目…")
        var allSongs = catalog.availableSongs(for: libraryIdentifier)
        if allSongs.isEmpty, !albums.isEmpty {
            allSongs = (try? await catalog.songs(for: albums, using: client)) ?? []
        }

        let prioritizedSongs = Self.prioritizeSongs(
            songs: allSongs,
            favorites: favorites.activeServerURL == libraryIdentifier ? favorites.songs : [],
            history: history.activeServerURL == libraryIdentifier ? history.items : []
        )

        // Group songs by album name/artist for fast local album track title lookup.
        let songsByAlbum = Dictionary(grouping: prioritizedSongs) { song in
            "\(song.artist.lowercased())\u{1f}\(song.album.lowercased())"
        }
        let albumEntries: [(album: SubsonicAlbum, trackTitles: [String])] = albums.map { album in
            let key = "\(album.artist.lowercased())\u{1f}\(album.title.lowercased())"
            let tracks = (songsByAlbum[key] ?? []).map(\.title)
            return (album, tracks)
        }

        let albumsByArtist = Dictionary(grouping: albums) { $0.artist.lowercased() }
        let songsByArtist = Dictionary(grouping: prioritizedSongs) { $0.artist.lowercased() }
        let artistEntries: [(artist: SubsonicArtist, albums: [SubsonicAlbum], songCount: Int)] = rawArtists.map { artist in
            let key = artist.name.lowercased()
            let matchedAlbums = albumsByArtist[key] ?? []
            let count = songsByArtist[key]?.count ?? 0
            return (artist, matchedAlbums, count)
        }

        let diskCache = self.lyricsDiskCache
        let overrideStore = self.userOverrideStore
        let lyricsLoader: @Sendable (SubsonicSong) async -> AIBatchLyricsPayload? = { song in
            // 1. User-selected override
            if let override = overrideStore.load(accountKey: accountKey, songID: song.id) {
                let result: SubsonicLyricsResult = (override.structuredTracks?.isEmpty == false)
                    ? .structured(override.structuredTracks!)
                    : .text(override.rawLRC)
                if let lines = try? await NaviLyricsStore.buildLyrics(from: result, songDuration: song.duration),
                   !lines.isEmpty {
                    return AIBatchLyricsPayload(
                        lines: lines,
                        origin: override.origin,
                        rawLRC: override.rawLRC,
                        structuredTracks: override.structuredTracks,
                        isUserOverride: true
                    )
                }
            }
            // 2. Local disk cache
            if let cached = diskCache.load(accountKey: accountKey, legacyAccountKey: legacyAccountKey, songID: song.id) {
                let result: SubsonicLyricsResult = (cached.structuredTracks?.isEmpty == false)
                    ? .structured(cached.structuredTracks!)
                    : .text(cached.rawLRC)
                if let lines = try? await NaviLyricsStore.buildLyrics(from: result, songDuration: song.duration),
                   !lines.isEmpty {
                    return AIBatchLyricsPayload(
                        lines: lines,
                        origin: cached.origin,
                        rawLRC: cached.rawLRC,
                        structuredTracks: cached.structuredTracks,
                        isUserOverride: false
                    )
                }
            }
            // 3. Navidrome server lyrics
            if let serverResult = try? await client.lyrics(songID: song.id, artist: song.artist, title: song.title),
               let lines = try? await NaviLyricsStore.buildLyrics(from: serverResult, songDuration: song.duration),
               !lines.isEmpty {
                let formatted = LRCFormatter.format(lines: lines, title: song.title, artist: song.artist, album: song.album)
                let structured: [SubsonicStructuredLyrics]? = {
                    if case let .structured(tracks) = serverResult { return tracks }
                    return nil
                }()
                diskCache.save(
                    CachedLyricsRecord(
                        songID: song.id,
                        origin: .navidrome,
                        rawLRC: formatted,
                        structuredTracks: structured,
                        savedAt: Date()
                    ),
                    accountKey: accountKey
                )
                return AIBatchLyricsPayload(
                    lines: lines,
                    origin: .navidrome,
                    rawLRC: formatted,
                    structuredTracks: structured,
                    isUserOverride: false
                )
            }
            // 4. Optional LRCLIB online fallback
            if allowOnlineLyrics {
                let nowPlaying = await MainActor.run { client.makeNowPlayingSong(from: song) }
                if let external = try? await LRCLIBLyricsProvider().fetchLyrics(for: nowPlaying),
                   let lines = try? await NaviLyricsStore.buildLyrics(from: .text(external.rawLRC), songDuration: song.duration),
                   !lines.isEmpty {
                    diskCache.save(
                        CachedLyricsRecord(
                            songID: song.id,
                            origin: external.origin,
                            rawLRC: external.rawLRC,
                            structuredTracks: nil,
                            savedAt: Date()
                        ),
                        accountKey: accountKey
                    )
                    return AIBatchLyricsPayload(
                        lines: lines,
                        origin: external.origin,
                        rawLRC: external.rawLRC,
                        structuredTracks: nil,
                        isUserOverride: false
                    )
                }
            }
            return nil
        }

        return AIBatchDataset(
            accountKey: accountKey,
            legacyAccountKey: legacyAccountKey,
            artists: artistEntries,
            albums: albumEntries,
            songs: prioritizedSongs,
            lyricsLoader: lyricsLoader
        )
    }

    // MARK: - Execution Core

    private func runBatch(
        dataset: AIBatchDataset,
        layers: [AIBatchLayer],
        configuration: AIConfiguration
    ) async {
        // Recompute accurate coverage before launching.
        coverage = Self.computeCoverage(
            accountKey: dataset.accountKey,
            legacyAccountKey: dataset.legacyAccountKey,
            artistIDs: dataset.artists.map(\.artist.id),
            albumIDs: dataset.albums.map(\.album.id),
            songIDs: dataset.songs.map(\.id),
            insightCache: insightCache,
            translationStore: translationStore
        )

        let pendingArtists = layers.contains(.artists)
            ? dataset.artists.filter {
                !insightCache.hasCached(
                    accountKey: dataset.accountKey,
                    legacyAccountKey: dataset.legacyAccountKey,
                    targetKey: "artist-\($0.artist.id)"
                )
            }
            : []

        let pendingAlbums = layers.contains(.albums)
            ? dataset.albums.filter {
                !insightCache.hasCached(
                    accountKey: dataset.accountKey,
                    legacyAccountKey: dataset.legacyAccountKey,
                    targetKey: "album-\($0.album.id)"
                )
            }
            : []

        let pendingSongs = layers.contains(.songs)
            ? dataset.songs.filter {
                !insightCache.hasCached(
                    accountKey: dataset.accountKey,
                    legacyAccountKey: dataset.legacyAccountKey,
                    targetKey: "song-\($0.id)"
                )
            }
            : []

        let translatedIDs = translationStore.translatedSongIDs(accountKey: dataset.accountKey)
        let skippedIDs = translationStore.skippedSongIDs(accountKey: dataset.accountKey)
        let pendingLyrics = layers.contains(.lyrics)
            ? dataset.songs.filter { !translatedIDs.contains($0.id) && !skippedIDs.contains($0.id) }
            : []

        processedCount = 0
        generatedCount = 0
        skippedCount = 0
        failedCount = 0
        totalPlannedCount = pendingArtists.count + pendingAlbums.count + pendingSongs.count + pendingLyrics.count

        guard totalPlannedCount > 0 else {
            state = .completed
            currentLayer = nil
            currentItemTitle = ""
            lastNotice = "所选维度已全部补全，无需重复生成。"
            return
        }

        state = .running
        var translatedAnyLyrics = false

        // 1. Artists
        if !pendingArtists.isEmpty {
            currentLayer = .artists
            for entry in pendingArtists {
                guard !Task.isCancelled else { return }
                currentItemTitle = entry.artist.name
                let summaries = entry.albums.prefix(12).map { album in
                    if let year = album.year { return "\(album.title)（\(year)）" }
                    return album.title
                }
                let target = AIMusicInsightTarget.artist(
                    id: entry.artist.id,
                    name: entry.artist.name,
                    albumCount: max(entry.artist.albumCount, entry.albums.count),
                    songCount: entry.songCount,
                    albumSummaries: summaries
                )
                switch await executeInsight(target: target, accountKey: dataset.accountKey, configuration: configuration) {
                case .generated:
                    incrementCoverage(for: .artists, generated: true)
                case .failed:
                    break
                case let .fatal(message):
                    finishWithFatalError(message)
                    return
                }
                await paceBetweenItems()
            }
        }

        // 2. Albums
        if !pendingAlbums.isEmpty {
            currentLayer = .albums
            for entry in pendingAlbums {
                guard !Task.isCancelled else { return }
                currentItemTitle = entry.album.title
                let target = AIMusicInsightTarget.album(
                    id: entry.album.id,
                    title: entry.album.title,
                    artist: entry.album.artist,
                    year: entry.album.year,
                    trackTitles: Array(entry.trackTitles.prefix(20))
                )
                switch await executeInsight(target: target, accountKey: dataset.accountKey, configuration: configuration) {
                case .generated:
                    incrementCoverage(for: .albums, generated: true)
                case .failed:
                    break
                case let .fatal(message):
                    finishWithFatalError(message)
                    return
                }
                await paceBetweenItems()
            }
        }

        // 3. Songs
        if !pendingSongs.isEmpty {
            currentLayer = .songs
            for song in pendingSongs {
                guard !Task.isCancelled else { return }
                currentItemTitle = song.title
                let excerpt = cachedLyricsExcerpt(accountKey: dataset.accountKey, legacyAccountKey: dataset.legacyAccountKey, songID: song.id)
                let target = AIMusicInsightTarget.song(
                    id: song.id,
                    title: song.title,
                    artist: song.artist,
                    album: song.album,
                    lyricsExcerpt: excerpt
                )
                switch await executeInsight(target: target, accountKey: dataset.accountKey, configuration: configuration) {
                case .generated:
                    incrementCoverage(for: .songs, generated: true)
                case .failed:
                    break
                case let .fatal(message):
                    finishWithFatalError(message)
                    return
                }
                await paceBetweenItems()
            }
        }

        // 4. Foreign Lyrics Translation
        if !pendingLyrics.isEmpty {
            currentLayer = .lyrics
            for song in pendingLyrics {
                guard !Task.isCancelled else { return }
                currentItemTitle = song.title
                let payload = await dataset.lyricsLoader(song)
                guard !Task.isCancelled else { return }

                guard let payload, !payload.lines.isEmpty else {
                    processedCount += 1
                    skippedCount += 1
                    continue
                }
                guard DeepSeekService.needsChineseTranslation(lines: payload.lines) else {
                    translationStore.markSkipped(accountKey: dataset.accountKey, songID: song.id)
                    processedCount += 1
                    skippedCount += 1
                    incrementCoverage(for: .lyrics, generated: false, skipped: true)
                    continue
                }

                let nowPlaying = NowPlayingSong(
                    id: song.id,
                    title: song.title,
                    artist: song.artist,
                    album: song.album,
                    duration: song.duration,
                    streamURL: URL(string: "navi-batch://\(song.id)")!,
                    artworkURL: nil,
                    artworkIdentifier: song.coverArt,
                    suffix: song.suffix,
                    bitRate: song.bitRate
                )

                switch await translateWithRetry(song: nowPlaying, lines: payload.lines, configuration: configuration) {
                case let .success(translations):
                    var appliedCount = 0
                    let updatedLines = payload.lines.enumerated().map { idx, line -> LyricLine in
                        if let text = translations[idx]?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !text.isEmpty {
                            appliedCount += 1
                            return line.attachingTranslation(text)
                        }
                        return line
                    }
                    if appliedCount > 0 {
                        let formatted = LRCFormatter.format(
                            lines: updatedLines,
                            title: song.title,
                            artist: song.artist,
                            album: song.album
                        )
                        let persistedTracks = NaviLyricsStore.makePersistedTracksWithTranslations(
                            from: updatedLines,
                            existingTracks: payload.structuredTracks,
                            song: nowPlaying
                        )
                        if payload.isUserOverride,
                           let existing = userOverrideStore.load(accountKey: dataset.accountKey, songID: song.id) {
                            userOverrideStore.save(
                                UserLyricsOverrideRecord(
                                    songID: song.id,
                                    origin: existing.origin,
                                    rawLRC: formatted,
                                    structuredTracks: persistedTracks,
                                    selectedTitle: existing.selectedTitle,
                                    selectedAlbum: existing.selectedAlbum,
                                    savedAt: Date()
                                ),
                                accountKey: dataset.accountKey
                            )
                        } else {
                            lyricsDiskCache.save(
                                CachedLyricsRecord(
                                    songID: song.id,
                                    origin: payload.origin,
                                    rawLRC: formatted,
                                    structuredTracks: persistedTracks,
                                    savedAt: Date()
                                ),
                                accountKey: dataset.accountKey
                            )
                        }
                        translationStore.recordTranslation(
                            accountKey: dataset.accountKey,
                            songID: song.id,
                            title: song.title,
                            artist: song.artist,
                            album: song.album,
                            lineCount: appliedCount,
                            model: configuration.model
                        )
                        translatedAnyLyrics = true
                        generatedCount += 1
                        incrementCoverage(for: .lyrics, generated: true)
                    } else {
                        skippedCount += 1
                    }
                    processedCount += 1

                case let .fatal(message):
                    finishWithFatalError(message)
                    return

                case .transientFailure:
                    processedCount += 1
                    failedCount += 1
                }
                await paceBetweenItems()
            }
        }

        if translatedAnyLyrics {
            NaviLyricsStore.clearSharedCache()
        }

        guard !Task.isCancelled else { return }
        activeTask = nil
        currentLayer = nil
        currentItemTitle = ""
        state = .completed
        lastNotice = "补全完成：新增 \(generatedCount) 条，跳过 \(skippedCount) 条"
            + (failedCount > 0 ? "，失败 \(failedCount) 条" : "")
    }

    private enum InsightAttemptResult {
        case generated
        case failed
        case fatal(String)
    }

    private enum TranslateAttemptResult {
        case success([Int: String])
        case transientFailure
        case fatal(String)
    }

    private func executeInsight(
        target: AIMusicInsightTarget,
        accountKey: String,
        configuration: AIConfiguration
    ) async -> InsightAttemptResult {
        for attempt in 0..<2 {
            do {
                let insight = try await aiService.generateInsight(for: target, configuration: configuration)
                try Task.checkCancellation()
                insightCache.save(insight, for: target, accountKey: accountKey, model: configuration.model)
                processedCount += 1
                generatedCount += 1
                return .generated
            } catch is CancellationError {
                return .failed
            } catch let error as AIServiceError {
                if let fatal = fatalMessage(for: error) {
                    return .fatal(fatal)
                }
                if case .serverError(statusCode: 429, _) = error, attempt == 0 {
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                processedCount += 1
                failedCount += 1
                return .failed
            } catch {
                processedCount += 1
                failedCount += 1
                return .failed
            }
        }
        processedCount += 1
        failedCount += 1
        return .failed
    }

    private func translateWithRetry(
        song: NowPlayingSong,
        lines: [LyricLine],
        configuration: AIConfiguration
    ) async -> TranslateAttemptResult {
        for attempt in 0..<2 {
            do {
                let result = try await aiService.translateLyrics(
                    song: song,
                    lines: lines,
                    configuration: configuration
                )
                try Task.checkCancellation()
                return .success(result)
            } catch is CancellationError {
                return .transientFailure
            } catch let error as AIServiceError {
                if let fatal = fatalMessage(for: error) {
                    return .fatal(fatal)
                }
                if case .serverError(statusCode: 429, _) = error, attempt == 0 {
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                return .transientFailure
            } catch {
                return .transientFailure
            }
        }
        return .transientFailure
    }

    private func fatalMessage(for error: AIServiceError) -> String? {
        switch error {
        case .invalidConfiguration:
            return error.localizedDescription
        case let .serverError(statusCode, _) where statusCode == 401 || statusCode == 402:
            return error.localizedDescription
        default:
            return nil
        }
    }

    private func finishWithFatalError(_ message: String) {
        activeTask = nil
        currentLayer = nil
        currentItemTitle = ""
        state = .stoppedWithError(message)
        lastNotice = message
    }

    private func incrementCoverage(for layer: AIBatchLayer, generated: Bool, skipped: Bool = false) {
        guard let existing = coverage[layer] else { return }
        coverage[layer] = AIBatchLayerCoverage(
            layer: layer,
            completed: min(existing.total, existing.completed + (generated ? 1 : 0)),
            skipped: min(existing.total, existing.skipped + (skipped ? 1 : 0)),
            total: existing.total
        )
    }

    private func paceBetweenItems() async {
        guard interItemDelay > .zero else { return }
        try? await Task.sleep(for: interItemDelay)
    }

    private func cachedLyricsExcerpt(
        accountKey: String,
        legacyAccountKey: String?,
        songID: String
    ) -> String? {
        guard let cached = lyricsDiskCache.load(
            accountKey: accountKey,
            legacyAccountKey: legacyAccountKey,
            songID: songID
        ) else {
            return nil
        }
        let cleaned = cached.rawLRC
            .components(separatedBy: .newlines)
            .map { $0.replacingOccurrences(of: #"\[[^\]]+\]"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .prefix(8)
            .joined(separator: " / ")
        return cleaned.isEmpty ? nil : cleaned
    }
}
