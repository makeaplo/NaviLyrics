import AVFoundation
import Foundation
import Observation

@MainActor
@Observable
final class PlayerStore {
    private static let persistenceInterval: TimeInterval = 2
    private static let progressObservationInterval: TimeInterval = 0.2

    // MARK: 歌词视图依赖的成员（与 MeloX PlayerStore 对齐）

    private(set) var isPlaying = false
    private(set) var isBuffering = false
    private(set) var playbackErrorMessage: String?
    private(set) var duration: TimeInterval = 0
    private(set) var seekRevision = 0
    private(set) var currentSong: NowPlayingSong? {
        didSet {
            if oldValue?.id != currentSong?.id {
                onCurrentSongChanged?(currentSong)
            }
        }
    }
    private(set) var queue: [NowPlayingSong] = []
    private(set) var queueIndex: Int?
    private(set) var repeatMode: RepeatMode = .off
    private(set) var isShuffleEnabled = false
    private(set) var isHeartbeatModeEnabled = false
    private(set) var isHeartbeatReplenishing = false
    private(set) var heartbeatStatusMessage: String?
    private(set) var heartbeatSteerMode: HeartbeatSteerMode = .flow
    private(set) var heartbeatReasonsBySongID: [String: String] = [:]
    private(set) var heartbeatAverageBPM: Int?
    private(set) var qualifiedPlayEvent: PlaybackHistoryEvent?
    @ObservationIgnored var onPlaybackEvent: ((PlaybackHistoryEvent) -> Void)?
    @ObservationIgnored var onNowPlayingStarted: ((NowPlayingSong) -> Void)?
    @ObservationIgnored var onCurrentSongChanged: ((NowPlayingSong?) -> Void)?
    @ObservationIgnored var isFavoriteProvider: ((String) -> Bool)?
    @ObservationIgnored var onSetFavoriteRequested: ((NowPlayingSong, Bool) -> Void)?
    @ObservationIgnored var lockScreenLyricSubtitleProvider: ((NowPlayingSong, TimeInterval) -> String?)?
    @ObservationIgnored var shouldPauseOnTrackEnd: (() -> Bool)?
    @ObservationIgnored var isEndOfTrackSleepTimerActive: (() -> Bool)?
    @ObservationIgnored var streamingPolicyProvider: (() -> (isCellular: Bool, quality: CellularStreamingQuality, pauseFLACPrefetchOnCellular: Bool))?
    @ObservationIgnored var isRemoteRouteProvider: (() -> Bool)?
    @ObservationIgnored var onTransientNetworkFailure: (() async -> SubsonicClient?)?
    @ObservationIgnored var crossfadePolicyProvider: (() -> (option: CrossfadeOption, skipSameAlbum: Bool))?
    @ObservationIgnored var onListeningSessionFinished: ((ListeningSessionRecord) -> Void)?
    @ObservationIgnored var onPlaybackErrorReported: ((String) -> Void)?
    /// Invoked when Heartbeat Mode needs more tracks appended to keep playback endless.
    /// Receives (seedSong, recentSongs, excludedIDs) and returns newly chosen tracks.
    @ObservationIgnored var onHeartbeatReplenishNeeded: ((NowPlayingSong, [NowPlayingSong], Set<String>) async -> [NowPlayingSong])?
    /// 当前播放进度（秒），由时间观察器持续更新，歌词视图 onChange 依赖
    private(set) var progress: TimeInterval = 0
    private(set) var activeStreamWasCellular = false
    private(set) var activeStreamWasRemote = false
    private(set) var activeStreamQuality: CellularStreamingQuality = .originalLossless

    /// Pro audiophile audio quality badge (e.g. "无损 · FLAC · 968 kbps", "Hi-Res · FLAC · 24-bit",
    /// or "AAC · 320 kbps" when transcoded) with full sampling-rate & route details on tap.
    var activeAudioQualityBadge: AudioQualityBadge? {
        guard let song = currentSong else { return nil }
        let isConstrained = activeStreamWasCellular || activeStreamWasRemote
        let routeDetail: String = {
            if activeStreamWasCellular { return "蜂窝网络" }
            if activeStreamWasRemote { return "外出网络" }
            return "家里 Wi-Fi"
        }()

        if isConstrained, activeStreamQuality.isTranscoded {
            let params = activeStreamQuality.streamParameters
            let codec = params.format.uppercased()
            let bitrate = params.maxBitRate.map { "\($0) kbps" } ?? ""
            let label = bitrate.isEmpty ? codec : "\(codec) · \(bitrate)"
            let techDetail = [label, "外出转码", routeDetail]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            return AudioQualityBadge(label: label, isLossless: false, detail: techDetail)
        }

        guard let base = song.audioQualityBadge else { return nil }
        var detailParts: [String] = []
        if let suffix = song.suffix?.uppercased(), !suffix.isEmpty {
            detailParts.append(suffix)
        }
        if let bitRate = song.bitRate, bitRate > 0 {
            detailParts.append("\(bitRate) kbps")
        }
        if let sr = song.samplingRate, sr > 0 {
            let khz = Double(sr) / 1000.0
            let srText = khz.truncatingRemainder(dividingBy: 1) == 0
                ? "\(Int(khz)) kHz"
                : String(format: "%.1f kHz", khz)
            if let bd = song.bitDepth, bd > 0 {
                detailParts.append("\(bd)-bit / \(srText)")
            } else {
                detailParts.append(srText)
            }
        }
        detailParts.append(routeDetail)
        let detailText = detailParts.joined(separator: " · ")

        if base.isLossless,
           let suffix = song.suffix?.uppercased(), !suffix.isEmpty,
           (song.samplingRate ?? 0) > 48_000 || (song.bitDepth ?? 0) > 16 {
            let hiResSpec: String = {
                if let bd = song.bitDepth, bd > 0, let sr = song.samplingRate, sr > 0 {
                    let khz = Double(sr) / 1000.0
                    let srText = khz.truncatingRemainder(dividingBy: 1) == 0
                        ? "\(Int(khz))kHz"
                        : String(format: "%.1fkHz", khz)
                    return "\(bd)-bit/\(srText)"
                }
                if let bitRate = song.bitRate, bitRate > 0 {
                    return "\(bitRate) kbps"
                }
                return ""
            }()
            let hiResLabel = hiResSpec.isEmpty
                ? "Hi-Res · \(suffix)"
                : "Hi-Res · \(suffix) · \(hiResSpec)"
            return AudioQualityBadge(label: hiResLabel, isLossless: true, detail: detailText)
        }
        return AudioQualityBadge(label: base.label, isLossless: base.isLossless, detail: detailText)
    }

    private func currentStreamingPolicy() -> (isCellular: Bool, quality: CellularStreamingQuality, pauseFLACPrefetchOnCellular: Bool) {
        if let provider = streamingPolicyProvider {
            return provider()
        }
        return (NetworkPathMonitor.shared.isCellular, .originalLossless, true)
    }

    private var isRemoteRouteActive: Bool {
        isRemoteRouteProvider?() ?? false
    }

    private func isConstrainedRoute(
        policy: (isCellular: Bool, quality: CellularStreamingQuality, pauseFLACPrefetchOnCellular: Bool)
    ) -> Bool {
        policy.isCellular || isRemoteRouteActive
    }

    private func resolvedPlaybackURL(for song: NowPlayingSong, policy: (isCellular: Bool, quality: CellularStreamingQuality, pauseFLACPrefetchOnCellular: Bool)) -> URL {
        guard song.streamURL.scheme != "navi-demo" else { return song.streamURL }
        if isConstrainedRoute(policy: policy), policy.quality.isTranscoded {
            let params = policy.quality.streamParameters
            return SubsonicClient.applyStreamingQuality(
                to: song.streamURL,
                format: params.format,
                maxBitRate: params.maxBitRate
            )
        }
        return song.streamURL
    }

    private func shouldPrefetchFLAC(for song: NowPlayingSong, policy: (isCellular: Bool, quality: CellularStreamingQuality, pauseFLACPrefetchOnCellular: Bool)) -> Bool {
        guard Self.isStreamingFLAC(song) else { return false }
        if isConstrainedRoute(policy: policy) {
            return !policy.quality.isTranscoded && !policy.pauseFLACPrefetchOnCellular
        }
        return true
    }

    /// Exposed for unit testing effective route-aware playback URL & FLAC prefetch decisions.
    func effectivePlaybackURL(for song: NowPlayingSong) -> URL {
        resolvedPlaybackURL(for: song, policy: currentStreamingPolicy())
    }

    func willPrefetchFLAC(for song: NowPlayingSong) -> Bool {
        shouldPrefetchFLAC(for: song, policy: currentStreamingPolicy())
    }

    var canTogglePlayback: Bool {
        currentSong != nil && !isRestoringPlayback && (player != nil || isDemoPlayback)
    }

    /// 下一首将自动播放的歌曲（用于歌词预取；单曲循环时无需额外预取）。
    var nextSong: NowPlayingSong? {
        guard let queueIndex, !queue.isEmpty, repeatMode != .one, !heartbeatPausedAfterClear else {
            return nil
        }
        if queue.indices.contains(queueIndex + 1) {
            return queue[queueIndex + 1]
        }
        if repeatMode == .all, queue.count > 1 {
            return queue[0]
        }
        return nil
    }

    // MARK: 播放器

    private var player: AVQueuePlayer?
    @ObservationIgnored private weak var observedItem: AVPlayerItem?
    private var preparedFadePlayer: AVQueuePlayer?
    private var preparingFadeCache: Task<Void, Never>?
    private var preloadedNextItem: AVPlayerItem?
    private var preloadedNextSongID: String?
    private var timeObserver: Any?
    private var playbackEndObserver: NSObjectProtocol?
    private var playbackFailureObserver: NSObjectProtocol?
    private var audioSessionObservers: [NSObjectProtocol] = []
    private var itemStatusObservation: NSKeyValueObservation?
    private var itemDurationObservation: NSKeyValueObservation?
    private var timeControlStatusObservation: NSKeyValueObservation?
    private var currentItemObservation: NSKeyValueObservation?
    private var lastDiagnosticHeartbeatAt: Date = .distantPast
    private var restoreTimeoutTask: Task<Void, Never>?
    private var audioSessionActivationTask: Task<Void, Never>?
    private var demoProgressTask: Task<Void, Never>?
    private var flacSwapSeekTask: Task<Void, Never>?
    private var remoteSeekCoalesceTask: Task<Void, Never>?
    private var isPlayingLocalALAC = false
    private let persistence: PlaybackPersistenceStore
    private let remoteController = NowPlayingRemoteController()
    private var persistenceServerURL: String?
    private var queueRevision = UUID().uuidString
    private var isQueueSnapshotDirty = false
    private var queueEntryIDs: [UUID] = []
    private var originalQueueEntries: [(entryID: UUID, song: NowPlayingSong)] = []
    private var lastPersistedProgress: TimeInterval = -.infinity
    private(set) var isRestoringPlayback = false
    private var playsAfterRestore = false
    private var shouldResumeAfterInterruption = false
    private var ownsAudioSession = false
    private var playbackGeneration = 0
    private var playerInstanceGeneration = 0

    /// Exposed for regression testing of gapless next-item prebuffering.
    var preloadedUpcomingSongID: String? { preloadedNextSongID }
    var activeDeckItemCount: Int { player?.items().count ?? 0 }
    var isCrossfading: Bool { crossfadeDeck.isCrossfading }
    private var accumulatedPlaybackTime: TimeInterval = 0
    private var lastObservedProgress: TimeInterval?
    private var hasQualifiedCurrentPlay = false
    private var hasCompletedCurrentPlay = false
    private var isDemoPlayback = false
    private var pendingRestoreProgress: TimeInterval?
    private var pendingSeekTarget: TimeInterval?
    private let crossfadeDeck = CrossfadeDeckController()
    private var currentSessionStartedAt = Date()
    private var currentSourceContext: PlaybackSourceContext = .unknown
    private var hasEmittedSessionForCurrentTrack = false
    private var currentTrackUsedCrossfade = false
    private var hasTriggeredCrossfadeForCurrentTrack = false
    private var currentTrackSeekCount = 0
    private var currentTrackPauseCount = 0
    private var currentTrackWasAutoAdvanced = false
    @ObservationIgnored private(set) var heartbeatReplenishTask: Task<Void, Never>?
    // A batch belongs to the queue, while an advance belongs to the track
    // that reached its end (which may be later than the prefetch seed).
    private var pendingHeartbeatAdvance: Int?
    private var heartbeatRecentIDs: [String] = []
    private var heartbeatPausedAfterClear = false
    // Track occurrences, not song IDs: a manual insertion may duplicate a recommendation.
    @ObservationIgnored private var recommendedEntryIDs: Set<UUID> = []
    // Entries explicitly inserted ("下一首 / 稍后播放") or reordered by the user.
    // Passive context tails from All Songs / Album / Playlist are kept separate so
    // Heartbeat Mode can replace passive tails without losing manual inserts.
    @ObservationIgnored private var explicitManualEntryIDs: Set<UUID> = []
    /// Per-entry recommendation provenance (source + engine + automatic/manual) persisted with the queue.
    @ObservationIgnored private var entryAttributionByID: [UUID: QueueEntryAttribution] = [:]
    var currentEntryAttribution: QueueEntryAttribution? {
        guard let i = queueIndex, queueEntryIDs.indices.contains(i) else { return nil }
        return entryAttributionByID[queueEntryIDs[i]]
    }
    private var currentEntryWasRecommended: Bool {
        guard let i = queueIndex, queueEntryIDs.indices.contains(i) else { return false }
        return recommendedEntryIDs.contains(queueEntryIDs[i])
    }
    private(set) var recentQualifiedSongs: [NowPlayingSong] = []
    var activeRecommendationEngine: String = RadioContext.version
    @ObservationIgnored private(set) var playbackIntentRevision = 0
    @ObservationIgnored private var failedItemGeneration: Int?
    @ObservationIgnored private var hasAutoRetriedCurrentTrack = false
    @ObservationIgnored private var networkRetryTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        persistence = PlaybackPersistenceStore(defaults: defaults)
        repeatMode = persistence.loadRepeatMode()
        isShuffleEnabled = persistence.loadShuffleEnabled()
        isHeartbeatModeEnabled = persistence.loadHeartbeatModeEnabled()
        prepareAudioSession()
        installAudioSessionObservers()
        configureRemoteCommands()
    }

    // MARK: 控制

    func refreshTransitionPreload() {
        syncPreloadedNextItem()
    }

    func cycleRepeatMode() {
        setRepeatMode(repeatMode.next)
    }

    func setRepeatMode(_ mode: RepeatMode) {
        guard repeatMode != mode else { return }
        repeatMode = mode
        persistence.saveRepeatMode(mode)
        syncPreloadedNextItem()
        updateRemoteCommandAvailability()
    }

    func toggleShuffle() {
        setShuffleEnabled(!isShuffleEnabled)
    }

    func setShuffleEnabled(_ enabled: Bool) {
        guard isShuffleEnabled != enabled else { return }
        isShuffleEnabled = enabled
        persistence.saveShuffleEnabled(enabled)
        ensureQueueEntryIDsAligned()

        if enabled {
            if queue.count > 1 {
                let entries = zip(queueEntryIDs, queue).map { (entryID: $0, song: $1) }
                originalQueueEntries = entries
                if let currentIndex = queueIndex,
                   entries.indices.contains(currentIndex) {
                    let current = entries[currentIndex]
                    var remaining = entries
                    remaining.remove(at: currentIndex)
                    remaining.shuffle()
                    let shuffled = [current] + remaining
                    queue = shuffled.map(\.song)
                    queueEntryIDs = shuffled.map(\.entryID)
                    queueIndex = 0
                } else {
                    let shuffled = entries.shuffled()
                    queue = shuffled.map(\.song)
                    queueEntryIDs = shuffled.map(\.entryID)
                }
                markQueueSnapshotDirty()
                persistPlaybackState(force: true)
            }
        } else if !originalQueueEntries.isEmpty {
            let currentEntryID: UUID? = queueIndex.flatMap {
                queueEntryIDs.indices.contains($0) ? queueEntryIDs[$0] : nil
            }
            let restored = originalQueueEntries
            originalQueueEntries = []
            queue = restored.map(\.song)
            queueEntryIDs = restored.map(\.entryID)
            if let currentEntryID,
               let restoredIndex = restored.firstIndex(where: { $0.entryID == currentEntryID }) {
                queueIndex = restoredIndex
            } else if let currentID = currentSong?.id,
                      let restoredIndex = restored.firstIndex(where: { $0.song.id == currentID }) {
                queueIndex = restoredIndex
            } else if let currentIndex = queueIndex {
                queueIndex = min(currentIndex, max(restored.count - 1, 0))
            }
            markQueueSnapshotDirty()
            persistPlaybackState(force: true)
        }
        syncPreloadedNextItem()
        updateRemoteCommandAvailability()
    }

    func load(
        song: NowPlayingSong,
        autoplay: Bool = true,
        source: PlaybackSourceContext = .unknown
    ) {
        cancelHeartbeatBatch()
        heartbeatPausedAfterClear = false
        if currentSong?.id != song.id {
            recordSkipIfNeeded()
            emitListeningSessionIfNeeded(wasSkipped: !hasCompletedCurrentPlay, wasCompleted: hasCompletedCurrentPlay)
        }
        persistPlaybackState(force: true)
        isRestoringPlayback = false
        restoreTimeoutTask?.cancel()
        currentSourceContext = source
        originalQueueEntries = []
        queue = [song]
        let singleEntryID = UUID()
        queueEntryIDs = [singleEntryID]
        recommendedEntryIDs = source == .heartbeatMode ? [singleEntryID] : []
        explicitManualEntryIDs = []
        entryAttributionByID = [:]
        if source == .heartbeatMode {
            entryAttributionByID[singleEntryID] = QueueEntryAttribution(
                source: .heartbeatMode,
                engine: activeRecommendationEngine,
                automatic: true
            )
        }
        queueIndex = 0
        markQueueSnapshotDirty()
        loadCurrentSong(song, autoplay: autoplay)
    }

    func load(
        queue: [NowPlayingSong],
        startingAt index: Int,
        autoplay: Bool = true,
        shuffle: Bool? = nil,
        source: PlaybackSourceContext = .unknown,
        recommendationEngine: String? = nil,
        shelfID: String? = nil
    ) {
        guard queue.indices.contains(index) else { return }
        cancelHeartbeatBatch()
        heartbeatPausedAfterClear = false
        if let shuffle, isShuffleEnabled != shuffle {
            isShuffleEnabled = shuffle
            persistence.saveShuffleEnabled(shuffle)
        }
        let entries = queue.map { (entryID: UUID(), song: $0) }
        let useShuffle = (shuffle ?? isShuffleEnabled) && entries.count > 1
        let chosenStartIndex = (shuffle == true && entries.count > 1)
            ? Int.random(in: entries.indices)
            : index
        let selectedSong = entries[chosenStartIndex].song

        if currentSong?.id != selectedSong.id {
            recordSkipIfNeeded()
            emitListeningSessionIfNeeded(wasSkipped: !hasCompletedCurrentPlay, wasCompleted: hasCompletedCurrentPlay)
        }
        persistPlaybackState(force: true)
        isRestoringPlayback = false
        currentSourceContext = source
        restoreTimeoutTask?.cancel()
        if useShuffle {
            originalQueueEntries = entries
            let selected = entries[chosenStartIndex]
            var remaining = entries
            remaining.remove(at: chosenStartIndex)
            remaining.shuffle()
            let shuffled = [selected] + remaining
            self.queue = shuffled.map(\.song)
            self.queueEntryIDs = shuffled.map(\.entryID)
            queueIndex = 0
        } else {
            originalQueueEntries = []
            self.queue = entries.map(\.song)
            self.queueEntryIDs = entries.map(\.entryID)
            queueIndex = index
        }
        recommendedEntryIDs = source == .heartbeatMode ? Set(queueEntryIDs) : []
        explicitManualEntryIDs = []
        entryAttributionByID = [:]
        if source == .homeRecommend || source == .homeRediscover || source == .heartbeatMode {
            let effectiveEngine: String
            if let recommendationEngine, !recommendationEngine.isEmpty {
                effectiveEngine = recommendationEngine
            } else if source == .homeRecommend {
                effectiveEngine = PersonalizedRecommendationEngine.forYouVersion
            } else if source == .homeRediscover {
                effectiveEngine = AppleReunionEngine.strategyVersion
            } else {
                effectiveEngine = activeRecommendationEngine
            }
            let selectedEntryID = entries[chosenStartIndex].entryID
            let originalRankByID = Dictionary(
                uniqueKeysWithValues: entries.enumerated().map { ($0.element.entryID, $0.offset + 1) }
            )
            for entryID in queueEntryIDs {
                let isAutomatic = (source == .heartbeatMode) || (entryID != selectedEntryID)
                entryAttributionByID[entryID] = QueueEntryAttribution(
                    source: source,
                    engine: effectiveEngine,
                    automatic: isAutomatic,
                    shelfID: shelfID,
                    rank: originalRankByID[entryID],
                    slotKind: nil
                )
            }
        }
        markQueueSnapshotDirty()
        let shouldSeedAllSongsHeartbeat = source == .allSongs
            && !useShuffle
            && isHeartbeatModeEnabled
            && repeatMode != .one
            && onHeartbeatReplenishNeeded != nil
            && hasPassiveUpcomingTail
        loadCurrentSong(
            self.queue[queueIndex ?? 0],
            autoplay: autoplay,
            skipInitialHeartbeatCheck: shouldSeedAllSongsHeartbeat
        )
        if shouldSeedAllSongsHeartbeat {
            requestHeartbeatReplenishNow(replacingRecommendations: true)
        }
    }

    /// Rebuilds stream & artwork URLs for all queued songs after a dual-server route switch
    /// (e.g. home LAN ↔ Tailscale 5G), refreshing upcoming preloads without interrupting
    /// the currently playing audio item.
    func refreshQueueURLs(using client: SubsonicClient) {
        guard !queue.isEmpty else { return }
        func rebind(_ song: NowPlayingSong) -> NowPlayingSong {
            guard song.streamURL.scheme != "navi-demo" else { return song }
            return NowPlayingSong(
                id: song.id,
                title: song.title,
                artist: song.artist,
                album: song.album,
                duration: song.duration,
                streamURL: client.streamURL(songID: song.id),
                artworkURL: client.coverURL(coverArt: song.artworkIdentifier, size: 900),
                artworkIdentifier: song.artworkIdentifier,
                suffix: song.suffix,
                bitRate: song.bitRate,
                bpm: song.bpm,
                genre: song.genre,
                year: song.year,
                samplingRate: song.samplingRate,
                bitDepth: song.bitDepth,
                channelCount: song.channelCount
            )
        }
        queue = queue.map(rebind)
        if !originalQueueEntries.isEmpty {
            originalQueueEntries = originalQueueEntries.map { ($0.entryID, rebind($0.song)) }
        }
        if let idx = queueIndex, queue.indices.contains(idx) {
            currentSong = queue[idx]
        }
        // Discard any AVPlayerItem prebuffered from the stale route and re-preload on the new route.
        let policy = currentStreamingPolicy()
        if isConstrainedRoute(policy: policy),
           (policy.quality.isTranscoded || policy.pauseFLACPrefetchOnCellular) {
            LosslessFLACCache.shared.cancelAllExcept(keeping: [])
        }
        if let player, let preloaded = preloadedNextItem, player.currentItem !== preloaded {
            player.remove(preloaded)
        }
        clearPreload()
        syncPreloadedNextItem()
        PlaybackDiagnosticsLog.shared.record(
            category: "Network",
            event: "routeRefreshed",
            fields: [
                "routeHost": client.baseURL.host ?? "unknown",
                "route": isRemoteRouteActive ? "remote" : "lan",
                "networkType": NetworkPathMonitor.shared.isCellular ? "cellular" : "wifi",
                "queueCount": "\(queue.count)",
            ]
        )
    }

    func playQueueItem(
        at index: Int,
        autoplay: Bool = true,
        source: PlaybackSourceContext? = nil
    ) {
        guard queue.indices.contains(index) else { return }
        guard queueIndex != index else {
            if playbackErrorMessage != nil { retryPlayback() }
            else if hasCompletedCurrentPlay { play() }
            return
        }
        recordSkipIfNeeded()
        emitListeningSessionIfNeeded(wasSkipped: !hasCompletedCurrentPlay, wasCompleted: hasCompletedCurrentPlay)
        persistPlaybackState(force: true)
        if let source {
            currentSourceContext = source
        }
        isRestoringPlayback = false
        restoreTimeoutTask?.cancel()
        queueIndex = index
        loadCurrentSong(queue[index], autoplay: autoplay)
    }

    /// Adds songs after the current item or at the end of the queue.
    /// If nothing is playing yet, the first song starts immediately.
    func enqueue(
        _ songs: [NowPlayingSong],
        afterCurrent: Bool,
        recommended: Bool = false,
        source: PlaybackSourceContext? = nil,
        recommendationEngine: String? = nil,
        rank: Int? = nil,
        slotKind: String? = nil
    ) {
        guard !songs.isEmpty else { return }
        guard let currentIndex = queueIndex,
              currentSong != nil,
              queue.indices.contains(currentIndex) else {
            load(
                queue: songs,
                startingAt: 0,
                source: source ?? (recommended ? .heartbeatMode : .unknown),
                recommendationEngine: recommendationEngine
            )
            if let firstID = queueEntryIDs.first, let source,
               source == .homeRediscover || source == .homeRecommend {
                entryAttributionByID[firstID] = QueueEntryAttribution(
                    source: source,
                    engine: recommendationEngine ?? (source == .homeRediscover ? AppleReunionEngine.strategyVersion : PersonalizedRecommendationEngine.forYouVersion),
                    automatic: recommended,
                    shelfID: nil,
                    rank: rank,
                    slotKind: slotKind
                )
            }
            return
        }

        ensureQueueEntryIDsAligned()
        let insertionIndex = afterCurrent
            ? currentIndex + 1
            : queue.count
        let newEntries = songs.map { (entryID: UUID(), song: $0) }
        if recommended {
            recommendedEntryIDs.formUnion(newEntries.map(\.entryID))
            let engineName = recommendationEngine ?? activeRecommendationEngine
            for entry in newEntries {
                entryAttributionByID[entry.entryID] = QueueEntryAttribution(
                    source: source ?? .heartbeatMode,
                    engine: engineName,
                    automatic: true,
                    shelfID: nil,
                    rank: rank,
                    slotKind: slotKind
                )
            }
        } else {
            explicitManualEntryIDs.formUnion(newEntries.map(\.entryID))
            if let source, source == .homeRediscover || source == .homeRecommend {
                let engineName = recommendationEngine ?? (
                    source == .homeRediscover ? AppleReunionEngine.strategyVersion : PersonalizedRecommendationEngine.forYouVersion
                )
                for entry in newEntries {
                    entryAttributionByID[entry.entryID] = QueueEntryAttribution(
                        source: source,
                        engine: engineName,
                        automatic: false,
                        shelfID: nil,
                        rank: rank,
                        slotKind: slotKind
                    )
                }
            }
            if heartbeatPausedAfterClear {
                heartbeatPausedAfterClear = false
                heartbeatStatusMessage = nil
            }
        }
        queue.insert(contentsOf: songs, at: insertionIndex)
        queueEntryIDs.insert(contentsOf: newEntries.map(\.entryID), at: insertionIndex)
        if !originalQueueEntries.isEmpty {
            let currentEntryID = queueEntryIDs[currentIndex]
            if afterCurrent,
               let originalIndex = originalQueueEntries.firstIndex(where: { $0.entryID == currentEntryID }) {
                originalQueueEntries.insert(contentsOf: newEntries, at: originalIndex + 1)
            } else if afterCurrent,
                      let currentID = currentSong?.id,
                      let originalIndex = originalQueueEntries.firstIndex(where: { $0.song.id == currentID }) {
                originalQueueEntries.insert(contentsOf: newEntries, at: originalIndex + 1)
            } else {
                originalQueueEntries.append(contentsOf: newEntries)
            }
        }
        markQueueSnapshotDirty()
        persistPlaybackState(force: true)
        syncPreloadedNextItem()
        updateRemoteCommandAvailability()
    }

    /// Inserts a single song immediately after the current track and jumps to play it
    /// while preserving the rest of the existing queue and without starting Heartbeat Mode.
    /// If nothing is playing yet, loads the single song cleanly.
    func playInsertedNow(
        _ song: NowPlayingSong,
        autoplay: Bool = true,
        source: PlaybackSourceContext,
        recommendationEngine: String? = nil,
        rank: Int? = nil,
        slotKind: String? = nil
    ) {
        guard let currentIndex = queueIndex,
              let current = currentSong,
              queue.indices.contains(currentIndex) else {
            load(
                queue: [song],
                startingAt: 0,
                autoplay: autoplay,
                shuffle: false,
                source: source,
                recommendationEngine: recommendationEngine
            )
            if let entryID = queueEntryIDs.first,
               source == .homeRediscover || source == .homeRecommend {
                entryAttributionByID[entryID] = QueueEntryAttribution(
                    source: source,
                    engine: recommendationEngine ?? (
                        source == .homeRediscover ? AppleReunionEngine.strategyVersion : PersonalizedRecommendationEngine.forYouVersion
                    ),
                    automatic: false,
                    shelfID: nil,
                    rank: rank,
                    slotKind: slotKind
                )
                markQueueSnapshotDirty()
                persistPlaybackState(force: true)
            }
            return
        }
        if current.id == song.id {
            if autoplay && !isPlaying {
                play()
            }
            return
        }
        enqueue(
            [song],
            afterCurrent: true,
            recommended: false,
            source: source,
            recommendationEngine: recommendationEngine,
            rank: rank,
            slotKind: slotKind
        )
        let insertedIndex = currentIndex + 1
        guard queue.indices.contains(insertedIndex) else { return }
        // Keep the surrounding queue's `currentSourceContext` intact (e.g., album or heartbeat);
        // the inserted track carries its own per-entry `QueueEntryAttribution`.
        playQueueItem(at: insertedIndex, autoplay: autoplay, source: nil)
    }

    private func loadCurrentSong(
        _ song: NowPlayingSong,
        autoplay: Bool,
        restoring: Bool = false,
        outgoingPlayer: AVQueuePlayer? = nil,
        fadeDuration: TimeInterval = 0,
        preparedPlayer: AVQueuePlayer? = nil,
        transitionID: String? = nil,
        skipInitialHeartbeatCheck: Bool = false,
        preservingAutoRetryState: Bool = false,
        isAutoAdvance: Bool = false
    ) {
        playbackIntentRevision &+= 1
        pendingHeartbeatAdvance = nil
        shouldResumeAfterInterruption = false
        isRestoringPlayback = restoring
        playsAfterRestore = false
        restoreTimeoutTask?.cancel()
        networkRetryTask?.cancel()
        networkRetryTask = nil
        if !preservingAutoRetryState {
            hasAutoRetriedCurrentTrack = false
        }
        flacSwapSeekTask?.cancel()
        flacSwapSeekTask = nil
        remoteSeekCoalesceTask?.cancel()
        remoteSeekCoalesceTask = nil
        playbackGeneration &+= 1
        let generation = playbackGeneration

        if outgoingPlayer == nil {
            tearDownPlayer()
        } else {
            demoProgressTask?.cancel()
            demoProgressTask = nil
            isDemoPlayback = false
        }
        currentSong = song
        currentSessionStartedAt = Date()
        hasEmittedSessionForCurrentTrack = false
        currentTrackUsedCrossfade = outgoingPlayer != nil && fadeDuration >= 1
        hasTriggeredCrossfadeForCurrentTrack = false
        currentTrackSeekCount = 0
        currentTrackPauseCount = 0
        currentTrackWasAutoAdvanced = isAutoAdvance
        isPlayingLocalALAC = false
        remoteController.prepareArtwork(
            for: song,
            shouldLoadRemote: song.streamURL.scheme != "navi-demo"
        ) { [weak self] in
            guard let self,
                  self.playbackGeneration == generation,
                  self.currentSong?.id == song.id else {
                return
            }
            self.updateNowPlayingInfo(force: true)
        }
        duration = song.duration
        progress = 0
        isPlaying = false
        isBuffering = false
        playbackErrorMessage = nil
        accumulatedPlaybackTime = 0
        lastObservedProgress = nil
        hasQualifiedCurrentPlay = false
        hasCompletedCurrentPlay = false
        pendingSeekTarget = nil
        pendingRestoreProgress = nil

        if song.streamURL.scheme == "navi-demo" {
            isDemoPlayback = true
            updateRemoteCommandAvailability()
            updateNowPlayingInfo(force: true)
            if autoplay {
                play()
            } else {
                persistPlaybackState(force: true)
            }
            return
        }

        let policy = currentStreamingPolicy()
        let isRemote = isRemoteRouteActive
        let isConstrained = policy.isCellular || isRemote
        activeStreamWasCellular = policy.isCellular
        activeStreamWasRemote = isRemote
        activeStreamQuality = isConstrained ? policy.quality : .originalLossless

        // Cancel stale background FLAC downloads from skipped songs so upload bandwidth
        // stays dedicated to the active stream (and immediate upcoming track on LAN).
        let keptFLACIDs = Set([song.id, nextSong?.id].compactMap { $0 })
        LosslessFLACCache.shared.cancelAllExcept(keeping: keptFLACIDs)

        let resolvedURL: URL
        if !(isConstrained && policy.quality.isTranscoded),
           Self.isStreamingFLAC(song),
           let cachedALAC = LosslessFLACCache.shared.cachedALACURL(for: song.id) {
            resolvedURL = cachedALAC
            isPlayingLocalALAC = true
        } else {
            resolvedURL = resolvedPlaybackURL(for: song, policy: policy)
            isPlayingLocalALAC = false
            if shouldPrefetchFLAC(for: song, policy: policy) {
                LosslessFLACCache.shared.prepareLosslessFile(
                    songID: song.id,
                    streamURL: song.streamURL
                )
            }
        }
        let item: AVPlayerItem
        let newPlayer: AVQueuePlayer
        if let preparedPlayer, let ready = preparedPlayer.currentItem,
           (ready.asset as? AVURLAsset)?.url == resolvedURL {
            item = ready
            item.preferredForwardBufferDuration = 0
            newPlayer = preparedPlayer
            if outgoingPlayer == nil { newPlayer.volume = 1 }
        } else {
            item = Self.makePlayerItem(url: resolvedURL)
            newPlayer = AVQueuePlayer(items: [item])
        }
        newPlayer.actionAtItemEnd = .pause
        newPlayer.automaticallyWaitsToMinimizeStalling = true
        playerInstanceGeneration &+= 1
        let instanceGeneration = playerInstanceGeneration
        player = newPlayer
        installPlayerObservers(for: newPlayer, instanceGeneration: instanceGeneration)
        installItemObservers(for: item, generation: generation)
        PlaybackDiagnosticsLog.shared.record(
            category: "Player",
            event: "loadCurrentSong",
            fields: [
                "songID": song.id,
                "title": song.title,
                "suffix": song.suffix ?? "nil",
                "bitRate": song.bitRate.map(String.init) ?? "nil",
                "songDuration": PlaybackDiagnosticsLog.fmtSeconds(song.duration),
                "autoplay": "\(autoplay)",
                "restoring": "\(restoring)",
                "localALAC": "\(isPlayingLocalALAC)",
                "route": isRemote ? "remote" : "lan",
                "transcoded": "\(isConstrained && policy.quality.isTranscoded)",
            ]
        )
        updateRemoteCommandAvailability()
        updateNowPlayingInfo(force: true)

        if autoplay {
            if let outgoingPlayer, fadeDuration > 0 {
                crossfadeDeck.startCrossfade(
                    outgoing: outgoingPlayer,
                    incoming: newPlayer,
                    duration: fadeDuration,
                    transitionID: transitionID
                )
            }
            play()
        } else {
            outgoingPlayer?.pause()
            outgoingPlayer?.removeAllItems()
            persistPlaybackState(force: true)
        }
        if !restoring && !skipInitialHeartbeatCheck {
            checkHeartbeatReplenishIfNeeded()
        }
    }

    /// Restores the last queue and position for the connected account. Restored
    /// audio remains paused so launching the app never starts sound by itself.
    @discardableResult
    func restoreLastPlayback(
        for serverURL: String,
        using client: SubsonicClient
    ) -> Bool {
        reset()
        let normalizedServerURL = Self.normalizedServerURL(serverURL)
        persistenceServerURL = normalizedServerURL
        guard let restored = persistence.loadRestoredState(
            for: normalizedServerURL,
            using: client
        ) else {
            return false
        }

        originalQueueEntries = restored.originalQueue
        queue = restored.queue
        queueEntryIDs = restored.queueEntryIDs
        currentSourceContext = restored.source
        recommendedEntryIDs = restored.recommendedEntryIDs
        explicitManualEntryIDs = restored.explicitManualEntryIDs
        entryAttributionByID = restored.entryAttributionByID
        heartbeatPausedAfterClear = isHeartbeatModeEnabled && restored.heartbeatPausedAfterClear
        queueIndex = restored.queueIndex
        queueRevision = restored.queueRevision
        isQueueSnapshotDirty = false

        let restoredSong = restored.queue[restored.queueIndex]
        let skipsColdFLACSeek = Self.avoidsColdRestoreSeek(for: restoredSong)
        PlaybackDiagnosticsLog.shared.record(
            category: "Player",
            event: "restoreLastPlayback",
            fields: [
                "songID": restoredSong.id,
                "title": restoredSong.title,
                "suffix": restoredSong.suffix ?? "nil",
                "savedProgress": PlaybackDiagnosticsLog.fmtSeconds(restored.progress),
                "songDuration": PlaybackDiagnosticsLog.fmtSeconds(restoredSong.duration),
                "skipColdFLACSeek": "\(skipsColdFLACSeek)",
                "queueIndex": "\(restored.queueIndex)/\(restored.queue.count)",
            ]
        )
        if skipsColdFLACSeek {
            // Avoid seeking an unbuffered raw HTTP FLAC stream during cold restore:
            // AVPlayer's timeline can advance to the target offset while CoreAudio
            // decodes from 0:00, causing lyrics & progress bar to finish early.
            loadCurrentSong(
                restoredSong,
                autoplay: false,
                restoring: false
            )
            progress = 0
            lastObservedProgress = 0
            lastPersistedProgress = 0
            seekRevision &+= 1
            updateNowPlayingInfo(force: true)
            return true
        }

        isRestoringPlayback = true
        loadCurrentSong(
            restoredSong,
            autoplay: false,
            restoring: true
        )

        let savedProgress = restored.progress
        let target = duration > 0 ? min(max(savedProgress, 0), duration) : max(savedProgress, 0)
        progress = target
        pendingRestoreProgress = max(savedProgress, 0)
        seekRevision &+= 1
        let generation = playbackGeneration
        if isDemoPlayback {
            finishPlaybackRestore(at: target)
        } else {
            restorePositionIfReady()
            scheduleRestoreTimeout(generation: generation)
        }
        return true
    }

    private static func isStreamingFLAC(_ song: NowPlayingSong) -> Bool {
        song.streamURL.scheme != "navi-demo"
            && !song.streamURL.isFileURL
            && song.suffix?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "flac"
    }

    private static func avoidsColdRestoreSeek(for song: NowPlayingSong) -> Bool {
        isStreamingFLAC(song)
            && LosslessFLACCache.shared.cachedALACURL(for: song.id) == nil
    }

    private static func makePlayerItem(url: URL) -> AVPlayerItem {
        if url.isFileURL {
            let asset = AVURLAsset(
                url: url,
                options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
            )
            return AVPlayerItem(asset: asset)
        }
        return AVPlayerItem(url: url)
    }

    private func ensureQueueEntryIDsAligned() {
        if queueEntryIDs.count != queue.count {
            queueEntryIDs = queue.map { _ in UUID() }
        }
    }

    func persistPlaybackState(force: Bool = false) {
        guard !isDemoPlayback,
              !isRestoringPlayback,
              let serverURL = persistenceServerURL,
              let queueIndex,
              queue.indices.contains(queueIndex) else {
            return
        }

        let currentProgress = estimatedProgress()
        guard currentProgress.isFinite,
              force
                || isQueueSnapshotDirty
                || abs(currentProgress - lastPersistedProgress)
                    >= Self.persistenceInterval else {
            return
        }

        if force || isQueueSnapshotDirty {
            ensureQueueEntryIDsAligned()
            persistence.saveSnapshot(
                account: serverURL,
                queue: queue,
                queueEntryIDs: queueEntryIDs,
                originalQueue: originalQueueEntries,
                queueIndex: queueIndex,
                resolvedDuration: duration,
                progress: currentProgress,
                queueRevision: queueRevision,
                source: currentSourceContext,
                recommendedEntryIDs: recommendedEntryIDs,
                explicitManualEntryIDs: explicitManualEntryIDs,
                entryAttributionByID: entryAttributionByID,
                heartbeatPausedAfterClear: heartbeatPausedAfterClear
            )
            isQueueSnapshotDirty = false
            lastPersistedProgress = currentProgress
            return
        }

        // Hot playback loop: only persist the lightweight cursor off the main thread
        // instead of re-encoding the entire queue every few seconds.
        lastPersistedProgress = currentProgress
        persistence.saveCursorAsync(
            account: serverURL,
            queueRevision: queueRevision,
            queueIndex: queueIndex,
            progress: currentProgress
        )
    }

    func clearPersistedPlaybackState() {
        if let account = persistenceServerURL {
            persistence.clear(for: account)
        }
        isQueueSnapshotDirty = false
        lastPersistedProgress = -.infinity
    }

    private func markQueueSnapshotDirty() {
        queueRevision = UUID().uuidString
        isQueueSnapshotDirty = true
    }

    var canPlayPrevious: Bool {
        guard currentSong != nil else { return false }
        return progress > 3
            || (queueIndex.map { $0 > 0 } ?? false)
            || (repeatMode == .all && queue.count > 1)
    }

    var canPlayNext: Bool {
        guard let queueIndex, !queue.isEmpty else { return false }
        return queue.indices.contains(queueIndex + 1)
            || repeatMode == .all
            || (isHeartbeatModeEnabled && repeatMode != .one && onHeartbeatReplenishNeeded != nil)
    }

    var remainingUpcomingCount: Int {
        guard let queueIndex, queue.indices.contains(queueIndex) else { return 0 }
        return max(0, queue.count - 1 - queueIndex)
    }

    private var hasPassiveUpcomingTail: Bool {
        guard let idx = queueIndex, queue.indices.contains(idx) else { return false }
        ensureQueueEntryIDsAligned()
        return queue.indices.dropFirst(idx + 1).contains { i in
            let entryID = queueEntryIDs[i]
            return !recommendedEntryIDs.contains(entryID) && !explicitManualEntryIDs.contains(entryID)
        }
    }

    func setHeartbeatMode(_ enabled: Bool) {
        guard isHeartbeatModeEnabled != enabled else {
            if enabled {
                heartbeatPausedAfterClear = false
                checkHeartbeatReplenishIfNeeded()
            }
            return
        }
        playbackIntentRevision &+= 1
        isHeartbeatModeEnabled = enabled
        heartbeatPausedAfterClear = false
        persistence.saveHeartbeatModeEnabled(enabled)
        if enabled {
            if repeatMode == .one {
                repeatMode = .off
                persistence.saveRepeatMode(.off)
            }
            heartbeatStatusMessage = "心动模式已开启 · 队列不足时自动续播"
            if hasPassiveUpcomingTail, onHeartbeatReplenishNeeded != nil {
                requestHeartbeatReplenishNow(replacingRecommendations: true)
            } else {
                checkHeartbeatReplenishIfNeeded()
            }
        } else {
            cancelHeartbeatBatch()
        }
        updateRemoteCommandAvailability()
    }

    func toggleHeartbeatMode() {
        setHeartbeatMode(!isHeartbeatModeEnabled)
    }

    /// Switches local AudioMuse acoustic steering preset and immediately refreshes
    /// upcoming automatic recommendations while preserving explicit manual inserts.
    func setHeartbeatSteerMode(_ mode: HeartbeatSteerMode) {
        let changed = heartbeatSteerMode != mode
        heartbeatSteerMode = mode
        if !isHeartbeatModeEnabled {
            setHeartbeatMode(true)
        } else if changed {
            refreshHeartbeatUpcoming()
        }
    }

    func updateHeartbeatSelectionMetadata(
        reasonsBySongID: [String: String],
        averageBPM: Int?
    ) {
        for (songID, reason) in reasonsBySongID {
            heartbeatReasonsBySongID[songID] = reason
        }
        let queuedIDs = Set(queue.map(\.id))
        if !queuedIDs.isEmpty {
            heartbeatReasonsBySongID = heartbeatReasonsBySongID.filter {
                queuedIDs.contains($0.key) || reasonsBySongID[$0.key] != nil
            }
        }
        heartbeatAverageBPM = averageBPM
    }

    /// One-tap "暂时不想听" from Queue: snoozes the track for 30 days, removes it
    /// from the queue immediately, and triggers Heartbeat auto-replenish if needed.
    @discardableResult
    func snoozeAndRemoveQueueItem(
        at index: Int,
        behavior: PlaybackBehaviorStore
    ) -> NowPlayingSong? {
        guard queue.indices.contains(index), index != queueIndex else { return nil }
        let song = queue[index]
        behavior.setSnoozed(true, songID: song.id)
        removeQueueItems(at: IndexSet(integer: index))
        removeAutomaticUpcoming(songID: song.id)
        heartbeatReasonsBySongID.removeValue(forKey: song.id)
        return song
    }

    private func cancelHeartbeatBatch() {
        heartbeatReplenishTask?.cancel()
        heartbeatReplenishTask = nil
        isHeartbeatReplenishing = false
        pendingHeartbeatAdvance = nil
        heartbeatRecentIDs.removeAll()
        heartbeatReasonsBySongID.removeAll()
        heartbeatAverageBPM = nil
        heartbeatStatusMessage = nil
    }

    func requestHeartbeatReplenishNow(advanceWhenReady: Bool = false, replacingRecommendations: Bool = false) {
        guard isHeartbeatModeEnabled, let current = currentSong,
              let provider = onHeartbeatReplenishNeeded else {
            return
        }
        heartbeatPausedAfterClear = false
        if advanceWhenReady {
            pendingHeartbeatAdvance = playbackGeneration
        }
        if heartbeatReplenishTask != nil {
            return
        }
        isHeartbeatReplenishing = true
        heartbeatStatusMessage = "心动模式正在挑选下一批曲目…"
        ensureQueueEntryIDsAligned()
        let currentIndex = queueIndex ?? 0
        // Appending flows from the last queued song. Refreshing replaces both previous
        // automatic recommendations and any passive source tail (e.g. All Songs A-Z),
        // while strictly preserving explicit manual inserts ("下一首 / 稍后播放" / dragged rows).
        let upcoming = queue.indices.dropFirst(currentIndex + 1)
        let replaceable: Set<UUID> = replacingRecommendations
            ? Set(upcoming.map { queueEntryIDs[$0] }.filter { !explicitManualEntryIDs.contains($0) })
            : []
        let boundary = upcoming.last { !replaceable.contains(queueEntryIDs[$0]) }
        let seed = boundary.map { queue[$0] } ?? current
        let recentWindow = recentQualifiedSongs.filter { $0.id != seed.id }
        let preservedHistoryIDs = queue.prefix(currentIndex + 1).suffix(40).map(\.id)
        let preservedUpcomingIDs = upcoming
            .filter { !replaceable.contains(queueEntryIDs[$0]) }
            .map { queue[$0].id }
        let excludedIDs = Set(preservedHistoryIDs)
            .union(preservedUpcomingIDs)
            .union(heartbeatRecentIDs)
        heartbeatReplenishTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            let additions = await provider(seed, recentWindow, excludedIDs)
            // A cancelled provider can still return after a new request has
            // started. Never clear the new task's state from the old task.
            guard !Task.isCancelled, let self, self.isHeartbeatModeEnabled else { return }
            self.heartbeatReplenishTask = nil
            self.isHeartbeatReplenishing = false

            let shouldAdvance = self.pendingHeartbeatAdvance == self.playbackGeneration
            self.pendingHeartbeatAdvance = nil

            guard !additions.isEmpty else {
                self.heartbeatStatusMessage = "曲库暂未匹配到更多新歌"
                if shouldAdvance {
                    self.pause()
                }
                return
            }

            self.ensureQueueEntryIDsAligned()
            let existingUpcomingIDs: Set<String> = {
                guard let idx = self.queueIndex, self.queue.indices.contains(idx) else { return [] }
                var ids: Set<String> = [self.queue[idx].id]
                for i in self.queue.indices.dropFirst(idx + 1) {
                    let entryID = self.queueEntryIDs[i]
                    if !replaceable.contains(entryID) || self.explicitManualEntryIDs.contains(entryID) {
                        ids.insert(self.queue[i].id)
                    }
                }
                return ids
            }()
            var seen = existingUpcomingIDs
            let filtered = additions.filter { seen.insert($0.id).inserted }
            if replacingRecommendations && filtered.isEmpty {
                self.heartbeatStatusMessage = "本次没有新推荐，接着听原来的队列"
                if shouldAdvance { self.pause() }
                return
            }
            // A tiny library can return only songs already waiting. Do not
            // duplicate them or the current song; retry as the queue advances.
            guard !filtered.isEmpty else {
                self.heartbeatStatusMessage = "暂无其他可推荐的歌曲"
                if shouldAdvance { self.pause() }
                return
            }
            let toEnqueue = filtered
            // Commit only after a usable result. Keep explicit manual entries, moved rows and
            // songs already reached while waiting for the provider.
            var preservedManualCount = 0
            if replacingRecommendations, let index = self.queueIndex {
                let upcomingEntryIDs = self.queueEntryIDs.dropFirst(index + 1)
                preservedManualCount = upcomingEntryIDs.filter { self.explicitManualEntryIDs.contains($0) }.count
                let removed = replaceable
                    .subtracting(self.explicitManualEntryIDs)
                    .intersection(upcomingEntryIDs)
                for i in self.queueEntryIDs.indices.reversed() where removed.contains(self.queueEntryIDs[i]) {
                    self.queueEntryIDs.remove(at: i)
                    self.queue.remove(at: i)
                }
                self.recommendedEntryIDs.subtract(removed)
                self.explicitManualEntryIDs.subtract(removed)
                for removedID in removed { self.entryAttributionByID.removeValue(forKey: removedID) }
                self.originalQueueEntries.removeAll { removed.contains($0.entryID) }
            }
            self.heartbeatRecentIDs.append(contentsOf: toEnqueue.map(\.id))
            if self.heartbeatRecentIDs.count > 80 {
                self.heartbeatRecentIDs = Array(self.heartbeatRecentIDs.suffix(80))
            }
            self.enqueue(toEnqueue, afterCurrent: false, recommended: true)
            if replacingRecommendations {
                let modePrefix = self.heartbeatSteerMode == .flow
                    ? ""
                    : "按「\(self.heartbeatSteerMode.title)」"
                self.heartbeatStatusMessage = preservedManualCount > 0
                    ? "已\(modePrefix)换 \(toEnqueue.count) 首新推荐，保留你插播的 \(preservedManualCount) 首"
                    : "已\(modePrefix)为你挑选 \(toEnqueue.count) 首心动曲目"
            } else {
                self.heartbeatStatusMessage = "心动模式已续播 \(toEnqueue.count) 首歌曲"
            }
            self.updateRemoteCommandAvailability()

            if shouldAdvance,
               let idx = self.queueIndex,
               self.queue.indices.contains(idx + 1) {
                self.queueIndex = idx + 1
                self.loadCurrentSong(self.queue[idx + 1], autoplay: true)
            }
        }
    }

    /// Returns true if the queue item at `index` was explicitly inserted or reordered by the user.
    func isManuallyQueued(at index: Int) -> Bool {
        guard queueEntryIDs.indices.contains(index) else { return false }
        return explicitManualEntryIDs.contains(queueEntryIDs[index])
    }

    /// Replaces upcoming tracks with a fresh Heartbeat Mode batch while keeping the current song playing.
    func refreshHeartbeatUpcoming() {
        guard isHeartbeatModeEnabled, queueIndex != nil else { return }
        playbackIntentRevision &+= 1
        heartbeatReplenishTask?.cancel()
        heartbeatReplenishTask = nil
        isHeartbeatReplenishing = false
        pendingHeartbeatAdvance = nil
        heartbeatPausedAfterClear = false

        requestHeartbeatReplenishNow(replacingRecommendations: true)
    }

    private func checkHeartbeatReplenishIfNeeded() {
        guard isHeartbeatModeEnabled,
              !heartbeatPausedAfterClear,
              repeatMode != .one,
              currentSong != nil,
              onHeartbeatReplenishNeeded != nil,
              remainingUpcomingCount <= 2 else {
            return
        }
        requestHeartbeatReplenishNow(advanceWhenReady: false)
    }

    var canClearUpcomingQueue: Bool {
        guard let queueIndex else { return false }
        return queue.indices.contains(queueIndex + 1)
    }

    func playPrevious() {
        guard currentSong != nil else { return }
        if progress > 3 {
            seek(to: 0)
            return
        }
        guard let queueIndex else {
            seek(to: 0)
            return
        }
        let previousIndex: Int
        if queueIndex > 0, queue.indices.contains(queueIndex - 1) {
            previousIndex = queueIndex - 1
        } else if repeatMode == .all, queue.count > 1 {
            previousIndex = queue.count - 1
        } else {
            seek(to: 0)
            return
        }
        persistPlaybackState(force: true)
        recordSkipIfNeeded()
        emitListeningSessionIfNeeded(wasSkipped: !hasCompletedCurrentPlay, wasCompleted: hasCompletedCurrentPlay)
        let shouldMicroFade = isPlaying && !isDemoPlayback && (crossfadePolicyProvider?().option ?? .off) != .off
        let outgoing = shouldMicroFade ? detachCurrentPlayerForFade() : nil
        self.queueIndex = previousIndex
        loadCurrentSong(
            queue[previousIndex],
            autoplay: true,
            outgoingPlayer: outgoing,
            fadeDuration: outgoing != nil ? 0.22 : 0
        )
    }

    func playNext() {
        guard let queueIndex, !queue.isEmpty else {
            pause()
            return
        }
        let nextIndex: Int
        if queue.indices.contains(queueIndex + 1) {
            nextIndex = queueIndex + 1
        } else if repeatMode == .all {
            nextIndex = 0
        } else if isHeartbeatModeEnabled, onHeartbeatReplenishNeeded != nil {
            recordSkipIfNeeded()
            emitListeningSessionIfNeeded(wasSkipped: !hasCompletedCurrentPlay, wasCompleted: hasCompletedCurrentPlay)
            persistPlaybackState(force: true)
            requestHeartbeatReplenishNow(advanceWhenReady: true)
            return
        } else {
            pause()
            return
        }
        recordSkipIfNeeded()
        emitListeningSessionIfNeeded(wasSkipped: !hasCompletedCurrentPlay, wasCompleted: hasCompletedCurrentPlay)
        persistPlaybackState(force: true)
        if nextIndex == queueIndex {
            replayCurrentSong()
            return
        }
        let crossfadeEnabled = (crossfadePolicyProvider?().option ?? .off) != .off
        if isPlaying, !isDemoPlayback, crossfadeEnabled {
            let standby = takePreparedPlayer(for: queue[nextIndex])
            let outgoing = detachCurrentPlayerForFade()
            self.queueIndex = nextIndex
            loadCurrentSong(
                queue[nextIndex],
                autoplay: true,
                outgoingPlayer: outgoing,
                fadeDuration: outgoing != nil ? 0.22 : 0,
                preparedPlayer: standby
            )
            return
        }
        if let player,
           let preloaded = preloadedNextItem,
           preloadedNextSongID == queue[nextIndex].id,
           preloaded.status == .readyToPlay,
           player.items().contains(preloaded) {
            player.advanceToNextItem()
            if player.currentItem === preloaded {
                adoptPreloadedItem(preloaded, at: nextIndex, autoplay: true)
                return
            }
        }
        self.queueIndex = nextIndex
        loadCurrentSong(queue[nextIndex], autoplay: true)
    }

    func removeAutomaticUpcoming(songID: String) {
        guard let index = queueIndex else { return }
        let matches = queue.indices.filter {
            $0 > index && queue[$0].id == songID && recommendedEntryIDs.contains(queueEntryIDs[$0])
        }
        if !matches.isEmpty { removeQueueItems(at: IndexSet(matches)) }
    }

    func removeQueueItems(at offsets: IndexSet) {
        guard let currentIndex = queueIndex else { return }
        let validOffsets = offsets.filter { queue.indices.contains($0) }
        guard !validOffsets.isEmpty,
              !validOffsets.contains(currentIndex) else {
            return
        }

        ensureQueueEntryIDsAligned()
        var removedEntryIDs: Set<UUID> = []
        for offset in validOffsets.sorted(by: >) {
            removedEntryIDs.insert(queueEntryIDs[offset])
            queue.remove(at: offset)
            queueEntryIDs.remove(at: offset)
        }
        if !originalQueueEntries.isEmpty {
            originalQueueEntries.removeAll { removedEntryIDs.contains($0.entryID) }
        }
        let removedBeforeCurrent = validOffsets.filter {
            $0 < currentIndex
        }.count
        recommendedEntryIDs.subtract(removedEntryIDs)
        explicitManualEntryIDs.subtract(removedEntryIDs)
        for removedID in removedEntryIDs { entryAttributionByID.removeValue(forKey: removedID) }
        queueIndex = currentIndex - removedBeforeCurrent
        markQueueSnapshotDirty()
        persistPlaybackState(force: true)
        syncPreloadedNextItem()
        updateRemoteCommandAvailability()
        checkHeartbeatReplenishIfNeeded()
    }

    func moveQueueItem(from offsets: IndexSet, to destination: Int) {
        guard offsets.count == 1,
              let source = offsets.first,
              queue.indices.contains(source),
              let currentIndex = queueIndex,
              source != currentIndex else {
            return
        }

        ensureQueueEntryIDsAligned()
        let item = queue.remove(at: source)
        let entryID = queueEntryIDs.remove(at: source)
        recommendedEntryIDs.remove(entryID)
        explicitManualEntryIDs.insert(entryID)
        var insertionIndex = destination
        if source < destination {
            insertionIndex -= 1
        }
        insertionIndex = min(max(insertionIndex, 0), queue.count)
        queue.insert(item, at: insertionIndex)
        queueEntryIDs.insert(entryID, at: insertionIndex)

        var adjustedCurrentIndex = currentIndex
        if source < currentIndex {
            adjustedCurrentIndex -= 1
        }
        if insertionIndex <= adjustedCurrentIndex {
            adjustedCurrentIndex += 1
        }
        queueIndex = adjustedCurrentIndex
        markQueueSnapshotDirty()
        persistPlaybackState(force: true)
        syncPreloadedNextItem()
        updateRemoteCommandAvailability()
    }

    func moveQueueItems(in indices: [Int], from offsets: IndexSet, to destination: Int) {
        guard offsets.count == 1, let offset = offsets.first,
              indices.indices.contains(offset), let last = indices.last else { return }
        let target = destination >= indices.count ? last + 1 : indices[max(destination, 0)]
        moveQueueItem(from: IndexSet(integer: indices[offset]), to: target)
    }

    func clearUpcomingQueue() {
        guard canClearUpcomingQueue,
              let currentIndex = queueIndex else {
            return
        }
        // Respect explicit clear: cancel any pending auto-refill and pause Heartbeat until resumed.
        playbackIntentRevision &+= 1
        heartbeatReplenishTask?.cancel()
        heartbeatReplenishTask = nil
        isHeartbeatReplenishing = false
        pendingHeartbeatAdvance = nil
        if isHeartbeatModeEnabled {
            heartbeatPausedAfterClear = true
            heartbeatStatusMessage = "已清空待播 · 本首播完后停止"
        }

        ensureQueueEntryIDsAligned()
        let removedEntryIDs = Set(queueEntryIDs.dropFirst(currentIndex + 1))
        recommendedEntryIDs.subtract(removedEntryIDs)
        explicitManualEntryIDs.subtract(removedEntryIDs)
        for removedID in removedEntryIDs { entryAttributionByID.removeValue(forKey: removedID) }
        queue = Array(queue.prefix(currentIndex + 1))
        queueEntryIDs = Array(queueEntryIDs.prefix(currentIndex + 1))
        if !originalQueueEntries.isEmpty {
            originalQueueEntries.removeAll { removedEntryIDs.contains($0.entryID) }
        }
        markQueueSnapshotDirty()
        persistPlaybackState(force: true)
        syncPreloadedNextItem()
        updateRemoteCommandAvailability()
    }

    func play() {
        guard let currentSong else { return }
        if failedItemGeneration == playbackGeneration {
            retryPlayback()
            return
        }
        playbackIntentRevision &+= 1
        if isRestoringPlayback {
            playsAfterRestore = true
            return
        }
        if duration > 0, (hasCompletedCurrentPlay || progress >= duration - 0.25) {
            if isDemoPlayback {
                accumulatedPlaybackTime = 0
                hasQualifiedCurrentPlay = false
                hasCompletedCurrentPlay = false
                seek(to: 0)
            } else {
                // Reload cleanly from 0:00 so finished AVQueuePlayer items or streaming FLAC
                // tracks never get stuck buffering or drift out of sync with lyrics.
                loadCurrentSong(currentSong, autoplay: true)
                return
            }
        }
        if !isDemoPlayback, player?.currentItem == nil {
            loadCurrentSong(currentSong, autoplay: true)
            return
        }
        lastObservedProgress = estimatedProgress()
        playbackErrorMessage = nil
        if isDemoPlayback {
            isPlaying = true
            isBuffering = false
            startDemoProgressTask()
            updateNowPlayingInfo(force: true)
            persistPlaybackState(force: true)
            return
        }
        guard let player else { return }
        isPlaying = true
        isBuffering = player.currentItem != nil
            && player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        PlaybackDiagnosticsLog.shared.record(
            category: "Player",
            event: "play",
            fields: [
                "songID": currentSong.id,
                "progress": PlaybackDiagnosticsLog.fmtSeconds(progress),
                "itemTime": Self.optionalSeconds(player.currentItem?.currentTime().seconds),
                "duration": PlaybackDiagnosticsLog.fmtSeconds(duration),
                "itemDuration": Self.optionalSeconds(player.currentItem?.duration.seconds),
                "loaded": Self.timeRangesSummary(player.currentItem?.loadedTimeRanges),
            ]
        )
        updateNowPlayingInfo(force: true)
        persistPlaybackState(force: true)
        onNowPlayingStarted?(currentSong)
        activateAudioSessionAndStart(player: player, generation: playbackGeneration)
    }

    func pause() {
        playbackIntentRevision &+= 1
        pendingHeartbeatAdvance = nil
        playsAfterRestore = false
        shouldResumeAfterInterruption = false
        guard currentSong != nil else { return }
        if isPlaying {
            currentTrackPauseCount += 1
        }
        lastObservedProgress = estimatedProgress()
        audioSessionActivationTask?.cancel()
        audioSessionActivationTask = nil
        networkRetryTask?.cancel()
        networkRetryTask = nil
        demoProgressTask?.cancel()
        demoProgressTask = nil
        crossfadeDeck.cancelAll(restoreVolumeOn: player)
        player?.pause()
        isPlaying = false
        isBuffering = false
        PlaybackDiagnosticsLog.shared.record(
            category: "Player",
            event: "pause",
            fields: [
                "songID": currentSong?.id ?? "nil",
                "progress": PlaybackDiagnosticsLog.fmtSeconds(progress),
                "itemTime": Self.optionalSeconds(player?.currentItem?.currentTime().seconds),
                "duration": PlaybackDiagnosticsLog.fmtSeconds(duration),
            ]
        )
        updateNowPlayingInfo(force: true)
        persistPlaybackState(force: true)
    }

    func retryPlayback() {
        performRetry(
            resumeAt: progress,
            listened: accumulatedPlaybackTime,
            qualified: hasQualifiedCurrentPlay,
            preservingAutoRetryState: false
        )
    }

    private func performRetry(
        resumeAt target: TimeInterval,
        listened: TimeInterval,
        qualified: Bool,
        preservingAutoRetryState: Bool
    ) {
        guard let currentSong else { return }
        loadCurrentSong(
            currentSong,
            autoplay: false,
            restoring: true,
            preservingAutoRetryState: preservingAutoRetryState
        )
        accumulatedPlaybackTime = listened
        hasQualifiedCurrentPlay = qualified
        progress = target
        pendingRestoreProgress = target
        playsAfterRestore = true
        if isDemoPlayback {
            finishPlaybackRestore(at: target)
        } else {
            restorePositionIfReady()
            scheduleRestoreTimeout(generation: playbackGeneration)
        }
    }

    func reset(clearsPersistedState: Bool = false) {
        if clearsPersistedState {
            clearPersistedPlaybackState()
        } else {
            persistPlaybackState(force: true)
        }
        persistenceServerURL = nil
        isRestoringPlayback = false
        playsAfterRestore = false
        pendingRestoreProgress = nil
        pendingSeekTarget = nil
        shouldResumeAfterInterruption = false
        restoreTimeoutTask?.cancel()
        networkRetryTask?.cancel()
        networkRetryTask = nil
        hasAutoRetriedCurrentTrack = false
        flacSwapSeekTask?.cancel()
        flacSwapSeekTask = nil
        remoteSeekCoalesceTask?.cancel()
        remoteSeekCoalesceTask = nil
        playbackIntentRevision &+= 1
        cancelHeartbeatBatch()
        audioSessionActivationTask?.cancel()
        audioSessionActivationTask = nil
        playbackGeneration &+= 1
        tearDownPlayer()
        isPlayingLocalALAC = false
        currentSong = nil
        queue = []
        queueEntryIDs = []
        recommendedEntryIDs.removeAll()
        explicitManualEntryIDs.removeAll()
        entryAttributionByID.removeAll()
        recentQualifiedSongs.removeAll()
        activeRecommendationEngine = RadioContext.version
        heartbeatPausedAfterClear = false
        currentSourceContext = .unknown
        originalQueueEntries = []
        queueIndex = nil
        isQueueSnapshotDirty = false
        duration = 0
        progress = 0
        isPlaying = false
        isBuffering = false
        playbackErrorMessage = nil
        qualifiedPlayEvent = nil
        seekRevision &+= 1
        remoteController.reset(availability: commandAvailability)
        deactivateAudioSession()
    }

    func togglePlayPause() {
        guard canTogglePlayback else { return }
        isPlaying ? pause() : play()
    }

    func seek(to time: TimeInterval, source: String = "app") {
        guard let currentSong,
              time.isFinite else {
            return
        }
        if source != "restore" {
            playbackIntentRevision &+= 1
            pendingHeartbeatAdvance = nil
            currentTrackSeekCount += 1
            crossfadeDeck.cancelAll(restoreVolumeOn: player)
        }
        let upperBound = duration > 0 ? duration : max(time, 0)
        let target = min(max(time, 0), upperBound)
        isRestoringPlayback = false
        playsAfterRestore = false
        pendingRestoreProgress = nil
        restoreTimeoutTask?.cancel()
        remoteSeekCoalesceTask?.cancel()
        remoteSeekCoalesceTask = nil
        flacSwapSeekTask?.cancel()
        flacSwapSeekTask = nil

        if !((activeStreamWasCellular || activeStreamWasRemote) && activeStreamQuality.isTranscoded),
           Self.isStreamingFLAC(currentSong),
           !isPlayingLocalALAC {
            seekStreamingFLACViaLosslessCache(
                song: currentSong,
                target: target,
                source: source
            )
            return
        }
        performSeek(to: target, finishesRestore: false, source: source)
    }

    private func seekFromRemote(to time: TimeInterval) {
        guard currentSong != nil, time.isFinite else { return }
        let upperBound = duration > 0 ? duration : max(time, 0)
        let target = min(max(time, 0), upperBound)
        progress = target
        lastObservedProgress = target
        pendingSeekTarget = target
        remoteSeekCoalesceTask?.cancel()
        let generation = playbackGeneration
        remoteSeekCoalesceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(120))
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.playbackGeneration == generation else {
                return
            }
            self.remoteSeekCoalesceTask = nil
            self.seek(to: target, source: "remote")
        }
    }

    /// Swaps a streaming raw HTTP FLAC track to its local bit-perfect ALAC (`.m4a`)
    /// copy before seeking, eliminating AVPlayer HTTP raw-FLAC VBR byte-offset drift.
    private func seekStreamingFLACViaLosslessCache(
        song: NowPlayingSong,
        target: TimeInterval,
        source: String
    ) {
        progress = target
        lastObservedProgress = target
        pendingSeekTarget = target
        seekRevision &+= 1
        let generation = playbackGeneration
        let revision = seekRevision
        let wasPlaying = isPlaying

        if let cachedALAC = LosslessFLACCache.shared.cachedALACURL(for: song.id) {
            swapCurrentItemToLocalALAC(
                cachedALAC,
                song: song,
                target: target,
                resumePlaying: wasPlaying,
                source: source
            )
            return
        }

        PlaybackDiagnosticsLog.shared.record(
            category: "AudioCache",
            event: "awaitingLocalALACForSeek",
            fields: [
                "songID": song.id,
                "target": PlaybackDiagnosticsLog.fmtSeconds(target),
                "source": source,
            ]
        )
        isBuffering = true
        let prepareTask = LosslessFLACCache.shared.prepareLosslessFile(
            songID: song.id,
            streamURL: song.streamURL
        )
        flacSwapSeekTask = Task { @MainActor [weak self] in
            let localURL = await prepareTask.value
            guard let self,
                  !Task.isCancelled,
                  self.playbackGeneration == generation,
                  self.seekRevision == revision,
                  self.currentSong?.id == song.id else {
                return
            }
            self.flacSwapSeekTask = nil
            if let localURL {
                self.swapCurrentItemToLocalALAC(
                    localURL,
                    song: song,
                    target: target,
                    resumePlaying: self.isPlaying,
                    source: source
                )
            } else {
                self.isBuffering = false
                self.performSeek(to: target, finishesRestore: false, source: source)
            }
        }
    }

    private func swapCurrentItemToLocalALAC(
        _ localURL: URL,
        song: NowPlayingSong,
        target: TimeInterval,
        resumePlaying: Bool,
        source: String
    ) {
        playbackGeneration &+= 1
        let generation = playbackGeneration
        let item = Self.makePlayerItem(url: localURL)
        let newPlayer = AVQueuePlayer(items: [item])
        newPlayer.actionAtItemEnd = .pause
        newPlayer.automaticallyWaitsToMinimizeStalling = true

        tearDownPlayer()
        isPlayingLocalALAC = true
        playerInstanceGeneration &+= 1
        let instanceGeneration = playerInstanceGeneration
        player = newPlayer
        installPlayerObservers(for: newPlayer, instanceGeneration: instanceGeneration)
        installItemObservers(for: item, generation: generation)

        PlaybackDiagnosticsLog.shared.record(
            category: "AudioCache",
            event: "swappedToLocalALAC",
            fields: [
                "songID": song.id,
                "target": PlaybackDiagnosticsLog.fmtSeconds(target),
                "resumePlaying": "\(resumePlaying)",
                "source": source,
            ]
        )

        isPlaying = resumePlaying
        isBuffering = resumePlaying
        performSeek(
            to: target,
            finishesRestore: false,
            source: "\(source)+alac",
            startPlaybackAfterSeek: resumePlaying
        )
        updateNowPlayingInfo(force: true)
    }

    private func performSeek(
        to target: TimeInterval,
        finishesRestore: Bool,
        source: String = "app",
        startPlaybackAfterSeek: Bool = false
    ) {
        let beforeItemTime = player?.currentItem?.currentTime().seconds
        let beforeProgress = progress
        progress = target
        lastObservedProgress = target
        seekRevision &+= 1
        if let player {
            pendingSeekTarget = target
            let generation = playbackGeneration
            let revision = seekRevision
            let cmTime = CMTime(seconds: target, preferredTimescale: 600)
            PlaybackDiagnosticsLog.shared.record(
                category: "Player",
                event: "seekStart",
                fields: [
                    "source": source,
                    "localALAC": "\(isPlayingLocalALAC)",
                    "target": PlaybackDiagnosticsLog.fmtSeconds(target),
                    "beforeProgress": PlaybackDiagnosticsLog.fmtSeconds(beforeProgress),
                    "beforeItemTime": Self.optionalSeconds(beforeItemTime),
                    "finishesRestore": "\(finishesRestore)",
                    "seekable": Self.timeRangesSummary(player.currentItem?.seekableTimeRanges),
                ]
            )
            player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] completed in
                Task { @MainActor [weak self] in
                    guard let self, self.playbackGeneration == generation,
                          self.seekRevision == revision else { return }
                    self.pendingSeekTarget = nil
                    if finishesRestore, !completed {
                        PlaybackDiagnosticsLog.shared.record(
                            category: "Player",
                            event: "seekRestoreFailed",
                            fields: ["target": PlaybackDiagnosticsLog.fmtSeconds(target)]
                        )
                        self.playbackErrorMessage = "恢复播放位置失败，请重试。"
                        self.updateNowPlayingInfo(force: true)
                        return
                    }
                    let actualItemTime = self.player?.currentItem?.currentTime().seconds
                    let position: TimeInterval = {
                        if let actualItemTime, actualItemTime.isFinite, actualItemTime >= 0 {
                            return self.duration > 0 ? min(actualItemTime, self.duration) : actualItemTime
                        }
                        return completed ? target : self.estimatedProgress()
                    }()
                    PlaybackDiagnosticsLog.shared.record(
                        category: "Player",
                        event: "seekDone",
                        fields: [
                            "source": source,
                            "localALAC": "\(self.isPlayingLocalALAC)",
                            "completed": "\(completed)",
                            "target": PlaybackDiagnosticsLog.fmtSeconds(target),
                            "actualItemTime": Self.optionalSeconds(actualItemTime),
                            "position": PlaybackDiagnosticsLog.fmtSeconds(position),
                            "itemDuration": Self.optionalSeconds(self.player?.currentItem?.duration.seconds),
                            "loaded": Self.timeRangesSummary(self.player?.currentItem?.loadedTimeRanges),
                        ]
                    )
                    self.progress = position
                    self.lastObservedProgress = position
                    if finishesRestore {
                        self.finishPlaybackRestore(at: position)
                    } else {
                        if startPlaybackAfterSeek, self.isPlaying, let activePlayer = self.player {
                            self.activateAudioSessionAndStart(
                                player: activePlayer,
                                generation: generation
                            )
                        }
                        self.updateNowPlayingInfo(force: true)
                        self.persistPlaybackState(force: true)
                    }
                }
            }
        }
        updateNowPlayingInfo(force: true)
        persistPlaybackState(force: true)
    }

    /// 当前播放进度（歌词高亮用）
    func estimatedProgress() -> TimeInterval {
        if let pendingSeekTarget { return pendingSeekTarget }
        if isRestoringPlayback { return max(progress, 0) }
        guard let item = player?.currentItem else { return max(progress, 0) }
        let time = item.currentTime().seconds
        guard time.isFinite else { return max(progress, 0) }
        let clampedLow = max(time, 0)
        return duration > 0 ? min(clampedLow, duration) : clampedLow
    }

    /// 指定时刻的播放进度（TimelineView 驱动用）
    func estimatedProgress(at date: Date) -> TimeInterval {
        estimatedProgress()
    }

    private func startDemoProgressTask() {
        demoProgressTask?.cancel()
        let generation = playbackGeneration
        demoProgressTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(200))
                } catch {
                    return
                }
                guard let self,
                      self.playbackGeneration == generation,
                      self.isDemoPlayback,
                      self.isPlaying else {
                    return
                }
                self.advanceDemoPlayback(by: 0.2)
            }
        }
    }

    /// Shared progress accounting; deterministic demo ticks exercise the same event path.
    func advanceDemoPlayback(by interval: TimeInterval) {
        guard isDemoPlayback, isPlaying, interval.isFinite, interval > 0 else { return }
        let next = duration > 0 ? min(progress + interval, duration) : progress + interval
        recordPlaybackProgress(next)
        if duration > 0, progress >= duration { finishCurrentSong() }
    }

    private func recordPlaybackProgress(_ seconds: TimeInterval) {
        guard seconds.isFinite, pendingSeekTarget == nil, !isRestoringPlayback else { return }
        let clampedLow = max(seconds, 0)
        let next = duration > 0 ? min(clampedLow, duration) : clampedLow
        if isPlaying, let previous = lastObservedProgress {
            let delta = next - previous
            if delta > 0, delta <= 2 { accumulatedPlaybackTime += delta }
        }
        lastObservedProgress = next
        progress = next
        if isPlaying, !isDemoPlayback {
            let now = Date()
            if now.timeIntervalSince(lastDiagnosticHeartbeatAt) >= 5 {
                lastDiagnosticHeartbeatAt = now
                PlaybackDiagnosticsLog.shared.record(
                    category: "Sync",
                    event: "heartbeat",
                    fields: [
                        "songID": currentSong?.id ?? "nil",
                        "rawTime": PlaybackDiagnosticsLog.fmtSeconds(seconds),
                        "progress": PlaybackDiagnosticsLog.fmtSeconds(next),
                        "duration": PlaybackDiagnosticsLog.fmtSeconds(duration),
                        "itemDuration": Self.optionalSeconds(player?.currentItem?.duration.seconds),
                        "rate": String(format: "%.2f", player?.rate ?? 0),
                        "loaded": Self.timeRangesSummary(player?.currentItem?.loadedTimeRanges),
                    ]
                )
            }
        }
        recordQualifiedPlayIfNeeded()
        persistPlaybackState()
        updateNowPlayingInfo()
        triggerCrossfadeIfNeeded()
    }

    private func configuredFade(from current: NowPlayingSong, to next: NowPlayingSong) -> TimeInterval {
        let config = crossfadePolicyProvider?() ?? (.off, true)
        return CrossfadePolicy.effectiveDuration(
            option: config.option, current: current, next: next, repeatMode: repeatMode,
            isSleepTimerEndOfTrack: isEndOfTrackSleepTimerActive?() == true,
            skipSameAlbum: config.skipSameAlbum
        )
    }

    private func triggerCrossfadeIfNeeded() {
        guard isPlaying, !isDemoPlayback, !isRestoringPlayback, pendingSeekTarget == nil,
              !hasTriggeredCrossfadeForCurrentTrack, !hasCompletedCurrentPlay,
              let player, player.timeControlStatus == .playing, player.rate > 0,
              let item = player.currentItem, item === observedItem,
              let currentSong, let upcoming = nextSong,
              let nextIndex = nextQueueIndexMatching(songID: upcoming.id) else { return }
        let fadeDuration = configuredFade(from: currentSong, to: upcoming)
        guard fadeDuration > 0 else { return }
        let end = item.duration.seconds
        let position = item.currentTime().seconds
        let remaining = end - position
        // A late callback or a cold next track must fall through to ordinary end-of-item.
        guard end.isFinite, position.isFinite, remaining <= fadeDuration, remaining > 0.5,
              let incoming = takePreparedPlayer(for: upcoming) else { return }

        hasTriggeredCrossfadeForCurrentTrack = true
        hasCompletedCurrentPlay = true
        if hasQualifiedCurrentPlay { emitPlaybackEvent(.completed) }
        emitListeningSessionIfNeeded(wasSkipped: false, wasCompleted: true)

        let actualFade = remaining
        let transitionID = UUID().uuidString
        PlaybackDiagnosticsLog.shared.record(
            category: "Crossfade",
            event: "start",
            fields: [
                "transitionID": transitionID,
                "outgoingTime": PlaybackDiagnosticsLog.fmtSeconds(position),
                "outgoingDuration": PlaybackDiagnosticsLog.fmtSeconds(end),
                "fromSongID": currentSong.id,
                "toSongID": upcoming.id,
                "fadeSeconds": PlaybackDiagnosticsLog.fmtSeconds(actualFade),
            ]
        )
        AnalyticsEventStore.shared.trackUI(
            "crossfade_transition",
            screen: "player",
            properties: ["seconds": "\(Int(actualFade.rounded()))"]
        )

        let outgoing = detachCurrentPlayerForFade()
        self.queueIndex = nextIndex
        loadCurrentSong(
            upcoming,
            autoplay: true,
            outgoingPlayer: outgoing,
            fadeDuration: actualFade,
            preparedPlayer: incoming,
            transitionID: transitionID,
            isAutoAdvance: true
        )
    }

    private func detachCurrentPlayerForFade() -> AVQueuePlayer? {
        guard let existing = player else { return nil }
        existing.actionAtItemEnd = .pause
        if let timeObserver {
            existing.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        clearItemObservers()
        timeControlStatusObservation?.invalidate()
        timeControlStatusObservation = nil
        currentItemObservation?.invalidate()
        currentItemObservation = nil
        for trailing in existing.items().dropFirst() {
            existing.remove(trailing)
        }
        clearPreload()
        player = nil
        return existing
    }

    // MARK: 时间与播放器观察

    private func installPlayerObservers(
        for player: AVQueuePlayer,
        instanceGeneration: Int
    ) {
        if timeObserver == nil {
            timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(
                    seconds: Self.progressObservationInterval,
                    preferredTimescale: 600
                ),
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    // A queued tick can outlive its item after gapless advancement.
                    guard let self, self.playerInstanceGeneration == instanceGeneration,
                          let item = self.player?.currentItem, item === self.observedItem else { return }
                    self.recordPlaybackProgress(item.currentTime().seconds)
                }
            }
        }

        timeControlStatusObservation?.invalidate()
        timeControlStatusObservation = player.observe(
            \.timeControlStatus,
            options: [.initial, .new]
        ) { [weak self] player, _ in
            let status = player.timeControlStatus
            let waitingReason = player.reasonForWaitingToPlay?.rawValue ?? "none"
            let rate = player.rate
            let itemTime = player.currentItem?.currentTime().seconds
            let hasItem = player.currentItem != nil
            Task { @MainActor [weak self] in
                guard let self,
                      self.playerInstanceGeneration == instanceGeneration else {
                    return
                }
                self.isBuffering =
                    self.isPlaying
                    && hasItem
                    && status == .waitingToPlayAtSpecifiedRate
                PlaybackDiagnosticsLog.shared.record(
                    category: "AVPlayer",
                    event: "timeControlStatus",
                    fields: [
                        "status": Self.timeControlStatusName(status),
                        "waiting": waitingReason,
                        "rate": String(format: "%.2f", rate),
                        "itemTime": Self.optionalSeconds(itemTime),
                        "progress": PlaybackDiagnosticsLog.fmtSeconds(self.progress),
                    ]
                )
            }
        }

        currentItemObservation?.invalidate()
        currentItemObservation = player.observe(
            \.currentItem,
            options: [.new]
        ) { [weak self] player, _ in
            let currentItem = player.currentItem
            Task { @MainActor [weak self] in
                guard let self,
                      self.playerInstanceGeneration == instanceGeneration else {
                    return
                }
                if let currentItem,
                   currentItem === self.preloadedNextItem,
                   let nextSongID = self.preloadedNextSongID,
                   let nextIndex = self.nextQueueIndexMatching(songID: nextSongID) {
                    // AVQueuePlayer already advanced gaplessly to the preloaded next item.
                    self.hasCompletedCurrentPlay = true
                    if self.hasQualifiedCurrentPlay {
                        self.emitPlaybackEvent(.completed)
                    }
                    self.emitListeningSessionIfNeeded(wasSkipped: false, wasCompleted: true)
                    self.adoptPreloadedItem(currentItem, at: nextIndex, autoplay: self.isPlaying)
                } else if currentItem == nil, self.isPlaying {
                    self.isBuffering = false
                }
            }
        }
    }

    private func nextQueueIndexMatching(songID: String) -> Int? {
        guard let queueIndex, !queue.isEmpty, !heartbeatPausedAfterClear else { return nil }
        if queue.indices.contains(queueIndex + 1), queue[queueIndex + 1].id == songID {
            return queueIndex + 1
        }
        if repeatMode == .all, queue.first?.id == songID {
            return 0
        }
        return nil
    }

    private func installItemObservers(
        for item: AVPlayerItem,
        generation: Int
    ) {
        clearItemObservers()
        observedItem = item
        playbackEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.playbackGeneration == generation else {
                    return
                }
                self.finishCurrentSong()
            }
        }

        playbackFailureObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let error = notification.userInfo?[
                AVPlayerItemFailedToPlayToEndTimeErrorKey
            ] as? Error
            let message = error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self,
                      self.playbackGeneration == generation else {
                    return
                }
                self.handlePlaybackFailure(message: message, error: error)
            }
        }

        itemStatusObservation = item.observe(
            \.status,
            options: [.initial, .new]
        ) { [weak self] item, _ in
            let status = item.status
            let error = item.error
            let message = error?.localizedDescription
            let itemDuration = item.duration.seconds
            Task { @MainActor [weak self] in
                guard let self,
                      self.playbackGeneration == generation else {
                    return
                }
                self.handleItemStatus(
                    status,
                    duration: itemDuration,
                    errorMessage: message,
                    error: error
                )
            }
        }

        itemDurationObservation = item.observe(
            \.duration,
            options: [.new]
        ) { [weak self] item, _ in
            let updatedDuration = item.duration.seconds
            let currentTime = item.currentTime().seconds
            Task { @MainActor [weak self] in
                guard let self,
                      self.playbackGeneration == generation,
                      updatedDuration.isFinite,
                      updatedDuration > 0 else {
                    return
                }
                let previousDuration = self.duration
                if abs(previousDuration - updatedDuration) >= 0.5 {
                    PlaybackDiagnosticsLog.shared.record(
                        category: "AVPlayer",
                        event: "itemDurationChanged",
                        fields: [
                            "songID": self.currentSong?.id ?? "nil",
                            "prevDuration": PlaybackDiagnosticsLog.fmtSeconds(previousDuration),
                            "newDuration": PlaybackDiagnosticsLog.fmtSeconds(updatedDuration),
                            "itemTime": Self.optionalSeconds(currentTime),
                        ]
                    )
                }
            }
        }
    }

    private func clearItemObservers() {
        observedItem = nil
        if let playbackEndObserver {
            NotificationCenter.default.removeObserver(playbackEndObserver)
        }
        playbackEndObserver = nil
        if let playbackFailureObserver {
            NotificationCenter.default.removeObserver(playbackFailureObserver)
        }
        playbackFailureObserver = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        itemDurationObservation?.invalidate()
        itemDurationObservation = nil
    }

    private func clearPreload() {
        preparingFadeCache?.cancel()
        preparingFadeCache = nil
        preparedFadePlayer?.pause()
        preparedFadePlayer?.removeAllItems()
        preparedFadePlayer = nil
        preloadedNextItem = nil
        preloadedNextSongID = nil
    }

    private func stageFade(url: URL) {
        let item = Self.makePlayerItem(url: url)
        item.preferredForwardBufferDuration = 5
        let standby = AVQueuePlayer(items: [item])
        standby.actionAtItemEnd = .pause
        standby.volume = 0
        preparedFadePlayer = standby
    }

    private func takePreparedPlayer(for song: NowPlayingSong) -> AVQueuePlayer? {
        guard preloadedNextSongID == song.id, let standby = preparedFadePlayer,
              let item = standby.currentItem, item.status == .readyToPlay,
              let url = (item.asset as? AVURLAsset)?.url else { return nil }
        let policy = currentStreamingPolicy()
        let isConstrained = isConstrainedRoute(policy: policy)
        let cached = Self.isStreamingFLAC(song) && !(isConstrained && policy.quality.isTranscoded)
            ? LosslessFLACCache.shared.cachedALACURL(for: song.id) : nil
        guard url == (cached ?? resolvedPlaybackURL(for: song, policy: policy)) else { return nil }
        preparedFadePlayer = nil
        return standby
    }

    /// Either queue an item for gapless advancement or prepare a separate, paused
    /// player for overlap. Never let both paths own the same transition.
    private func syncPreloadedNextItem() {
        guard !isDemoPlayback, !isRestoringPlayback, let currentSong, let player,
              let currentItem = player.currentItem, currentItem === observedItem,
              currentItem.status == .readyToPlay else { return }

        let desiredNext = nextSong.flatMap { candidate in
            candidate.id != currentSong.id && candidate.streamURL.scheme != "navi-demo"
                && isEndOfTrackSleepTimerActive?() != true ? candidate : nil
        }
        let usesFade = desiredNext.map { configuredFade(from: currentSong, to: $0) > 0 } ?? false
        if let desiredNext, preloadedNextSongID == desiredNext.id {
            if usesFade, preparedFadePlayer != nil || preparingFadeCache != nil { return }
            if !usesFade, let existing = preloadedNextItem, player.items().contains(existing) {
                player.actionAtItemEnd = .advance
                return
            }
        }

        player.actionAtItemEnd = .pause
        for trailingItem in player.items().dropFirst() {
            player.remove(trailingItem)
        }
        clearPreload()
        guard let desiredNext else { return }
        let policy = currentStreamingPolicy()
        let isConstrained = isConstrainedRoute(policy: policy)
        let nextURL: URL
        if !(isConstrained && policy.quality.isTranscoded),
           Self.isStreamingFLAC(desiredNext),
           let cachedALAC = LosslessFLACCache.shared.cachedALACURL(for: desiredNext.id) {
            nextURL = cachedALAC
        } else {
            nextURL = resolvedPlaybackURL(for: desiredNext, policy: policy)
            if shouldPrefetchFLAC(for: desiredNext, policy: policy) {
                let job = LosslessFLACCache.shared.prepareLosslessFile(
                    songID: desiredNext.id,
                    streamURL: desiredNext.streamURL
                )
                if usesFade {
                    preloadedNextSongID = desiredNext.id
                    preparingFadeCache = Task { @MainActor [weak self] in
                        let local = await job.value
                        guard !Task.isCancelled, let self,
                              self.preloadedNextSongID == desiredNext.id else { return }
                        self.preparingFadeCache = nil
                        self.stageFade(url: local ?? nextURL)
                    }
                    return
                }
            }
        }
        if usesFade {
            preloadedNextSongID = desiredNext.id
            stageFade(url: nextURL)
            return
        }
        let nextItem = Self.makePlayerItem(url: nextURL)
        nextItem.preferredForwardBufferDuration = 5
        if player.canInsert(nextItem, after: currentItem) {
            player.insert(nextItem, after: currentItem)
            preloadedNextItem = nextItem
            preloadedNextSongID = desiredNext.id
            player.actionAtItemEnd = .advance
        } else {
            player.actionAtItemEnd = .pause
        }
    }

    private func adoptPreloadedItem(
        _ item: AVPlayerItem,
        at index: Int,
        autoplay: Bool,
        isAutoAdvance: Bool = false
    ) {
        guard queue.indices.contains(index) else { return }
        playbackIntentRevision &+= 1
        pendingHeartbeatAdvance = nil
        let song = queue[index]
        isRestoringPlayback = false
        playsAfterRestore = false
        restoreTimeoutTask?.cancel()
        playbackGeneration &+= 1
        let generation = playbackGeneration

        clearPreload()
        queueIndex = index
        currentSong = song
        currentSessionStartedAt = Date()
        hasEmittedSessionForCurrentTrack = false
        currentTrackUsedCrossfade = false
        currentTrackWasAutoAdvanced = isAutoAdvance
        hasTriggeredCrossfadeForCurrentTrack = false
        currentTrackSeekCount = 0
        currentTrackPauseCount = 0
        let policy = currentStreamingPolicy()
        let isRemote = isRemoteRouteActive
        let isConstrained = policy.isCellular || isRemote
        hasAutoRetriedCurrentTrack = false
        activeStreamWasCellular = policy.isCellular
        activeStreamWasRemote = isRemote
        activeStreamQuality = isConstrained ? policy.quality : .originalLossless
        let keptFLACIDs = Set([song.id, nextSong?.id].compactMap { $0 })
        LosslessFLACCache.shared.cancelAllExcept(keeping: keptFLACIDs)
        isPlayingLocalALAC = (item.asset as? AVURLAsset)?.url.isFileURL == true
            && Self.isStreamingFLAC(song)
        if !isPlayingLocalALAC, shouldPrefetchFLAC(for: song, policy: policy) {
            LosslessFLACCache.shared.prepareLosslessFile(
                songID: song.id,
                streamURL: song.streamURL
            )
        }
        duration = song.duration
        progress = 0
        playbackErrorMessage = nil
        accumulatedPlaybackTime = 0
        lastObservedProgress = 0
        hasQualifiedCurrentPlay = false
        hasCompletedCurrentPlay = false
        pendingSeekTarget = nil
        pendingRestoreProgress = nil

        remoteController.prepareArtwork(
            for: song,
            shouldLoadRemote: song.streamURL.scheme != "navi-demo"
        ) { [weak self] in
            guard let self,
                  self.playbackGeneration == generation,
                  self.currentSong?.id == song.id else {
                return
            }
            self.updateNowPlayingInfo(force: true)
        }

        installItemObservers(for: item, generation: generation)
        if autoplay, let player {
            isPlaying = true
            isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            onNowPlayingStarted?(song)
            if player.rate == 0 {
                activateAudioSessionAndStart(player: player, generation: generation)
            }
        }
        updateRemoteCommandAvailability()
        updateNowPlayingInfo(force: true)
        persistPlaybackState(force: true)
        checkHeartbeatReplenishIfNeeded()
    }

    private func handleItemStatus(
        _ status: AVPlayerItem.Status,
        duration itemDuration: TimeInterval,
        errorMessage: String?,
        error: Error? = nil
    ) {
        switch status {
        case .readyToPlay:
            hasAutoRetriedCurrentTrack = false
            PlaybackDiagnosticsLog.shared.record(
                category: "AVPlayer",
                event: "itemReadyToPlay",
                fields: [
                    "songID": currentSong?.id ?? "nil",
                    "songDuration": PlaybackDiagnosticsLog.fmtSeconds(duration),
                    "itemDuration": Self.optionalSeconds(itemDuration),
                    "seekable": Self.timeRangesSummary(player?.currentItem?.seekableTimeRanges),
                ]
            )
            if itemDuration.isFinite, itemDuration > 0 {
                duration = itemDuration
                if let song = currentSong, song.duration != itemDuration {
                    let resolved = NowPlayingSong(
                        id: song.id, title: song.title, artist: song.artist, album: song.album,
                        duration: itemDuration, streamURL: song.streamURL, artworkURL: song.artworkURL,
                        artworkIdentifier: song.artworkIdentifier,
                        suffix: song.suffix, bitRate: song.bitRate,
                        bpm: song.bpm, genre: song.genre, year: song.year,
                        samplingRate: song.samplingRate, bitDepth: song.bitDepth,
                        channelCount: song.channelCount
                    )
                    currentSong = resolved
                    if let index = queueIndex, queue.indices.contains(index) {
                        queue[index] = resolved
                        markQueueSnapshotDirty()
                    }
                    for originalIndex in originalQueueEntries.indices where originalQueueEntries[originalIndex].song.id == resolved.id {
                        originalQueueEntries[originalIndex].song = resolved
                    }
                }
            }
            restorePositionIfReady()
            syncPreloadedNextItem()
            playbackErrorMessage = nil
            updateNowPlayingInfo(force: true)
        case .failed:
            handlePlaybackFailure(message: errorMessage, error: error)
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    /// Exposed for deterministic unit testing of 1-shot transient network recovery.
    func simulatePlaybackFailureForTesting(error: Error? = nil, message: String? = nil) {
        handlePlaybackFailure(message: message ?? error?.localizedDescription, error: error)
    }

    /// Detects transient network timeouts or disconnects (including wrapped AVFoundation
    /// underlying NSErrors) eligible for a single automatic route re-probe & resume.
    nonisolated static func isTransientNetworkError(error: Error?, message: String?) -> Bool {
        let transientCodes: Set<Int> = [
            NSURLErrorTimedOut,
            NSURLErrorCannotFindHost,
            NSURLErrorCannotConnectToHost,
            NSURLErrorNetworkConnectionLost,
            NSURLErrorDNSLookupFailed,
            NSURLErrorNotConnectedToInternet,
            NSURLErrorInternationalRoamingOff,
            NSURLErrorDataNotAllowed,
        ]
        var cursor = error as NSError?
        var depth = 0
        while let current = cursor, depth < 5 {
            if current.domain == NSURLErrorDomain, transientCodes.contains(current.code) {
                return true
            }
            cursor = current.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        guard let lower = message?.lowercased(), !lower.isEmpty else {
            return false
        }
        let needles = [
            "timed out",
            "请求超时",
            "connection was lost",
            "网络连接已中断",
            "could not connect",
            "无法连接",
            "network connection",
            "似乎已断开与互联网的连接",
            "offline",
        ]
        return needles.contains { lower.contains($0) }
    }

    private func handlePlaybackFailure(message: String?, error: Error? = nil) {
        // KVO and AVPlayerItemFailedToPlayToEndTime can describe the same failure.
        guard failedItemGeneration != playbackGeneration else { return }
        failedItemGeneration = playbackGeneration
        pendingHeartbeatAdvance = nil
        playsAfterRestore = false

        let canAutoRecover = !isDemoPlayback
            && !hasAutoRetriedCurrentTrack
            && currentSong != nil
            && onTransientNetworkFailure != nil
            && Self.isTransientNetworkError(error: error, message: message)
        if canAutoRecover,
           let song = currentSong,
           let recoverHandler = onTransientNetworkFailure {
            hasAutoRetriedCurrentTrack = true
            let resumeTarget = max(pendingRestoreProgress ?? 0, progress)
            let listened = accumulatedPlaybackTime
            let qualified = hasQualifiedCurrentPlay
            let expectedIntent = playbackIntentRevision
            isBuffering = true
            playbackErrorMessage = nil
            restoreTimeoutTask?.cancel()
            PlaybackDiagnosticsLog.shared.record(
                category: "Player",
                event: "networkAutoRetryStart",
                fields: [
                    "songID": song.id,
                    "message": message ?? "unknown",
                    "progress": PlaybackDiagnosticsLog.fmtSeconds(resumeTarget),
                    "route": activeStreamWasRemote ? "remote" : "lan",
                    "networkType": NetworkPathMonitor.shared.isCellular ? "cellular" : "wifi",
                    "streamHost": song.streamURL.host ?? "unknown",
                ]
            )
            networkRetryTask?.cancel()
            networkRetryTask = Task { @MainActor [weak self] in
                let refreshedClient = await recoverHandler()
                guard let self,
                      !Task.isCancelled,
                      self.playbackIntentRevision == expectedIntent,
                      self.currentSong?.id == song.id else {
                    return
                }
                self.networkRetryTask = nil
                if let refreshedClient {
                    self.refreshQueueURLs(using: refreshedClient)
                }
                self.performRetry(
                    resumeAt: resumeTarget,
                    listened: listened,
                    qualified: qualified,
                    preservingAutoRetryState: true
                )
            }
            return
        }

        PlaybackDiagnosticsLog.shared.record(
            category: "Player",
            event: "playbackFailure",
            fields: [
                "songID": currentSong?.id ?? "nil",
                "message": message ?? "unknown",
                "progress": PlaybackDiagnosticsLog.fmtSeconds(progress),
                "route": activeStreamWasRemote ? "remote" : "lan",
                "networkType": NetworkPathMonitor.shared.isCellular ? "cellular" : "wifi",
                "streamHost": currentSong?.streamURL.host ?? "unknown",
            ]
        )
        isPlaying = false
        isBuffering = false
        // Keep the saved position intact if preparation or the restoring seek failed.
        isRestoringPlayback = pendingRestoreProgress != nil
        pendingSeekTarget = nil
        restoreTimeoutTask?.cancel()
        playbackErrorMessage = message.map {
            "播放失败：\($0)"
        } ?? "播放失败，请检查网络或音频格式"
        onPlaybackErrorReported?(playbackErrorMessage ?? "播放失败")
        updateNowPlayingInfo(force: true)
    }

    private func recordQualifiedPlayIfNeeded() {
        guard !hasQualifiedCurrentPlay,
              isPlaying,
              currentSong != nil else {
            return
        }

        let qualificationThreshold: TimeInterval
        if duration.isFinite, duration > 0 {
            qualificationThreshold = min(30, max(duration * 0.5, 1))
        } else {
            qualificationThreshold = 30
        }
        guard accumulatedPlaybackTime >= qualificationThreshold else {
            return
        }

        hasQualifiedCurrentPlay = true
        if let song = currentSong {
            recentQualifiedSongs.append(song)
            if recentQualifiedSongs.count > 24 { recentQualifiedSongs.removeFirst() }
        }
        emitPlaybackEvent(.qualified)
    }

    /// Attribution metadata for the active queue entry when it originated from
    /// Heartbeat Mode, Home "为你推荐", or Apple Reunion ("久违重逢").
    var recommendationAttribution: [String: String]? {
        guard let index = queueIndex, queueEntryIDs.indices.contains(index) else { return nil }
        let entry = queueEntryIDs[index]
        if let attr = entryAttributionByID[entry] {
            var fields: [String: String] = [
                "entryID": entry.uuidString,
                "source": attr.source.rawValue,
                "engine": attr.engine,
                "automatic": "\(attr.automatic)",
                "position": "\(index)",
                "playedSeconds": "\(Int(accumulatedPlaybackTime))",
            ]
            if let shelfID = attr.shelfID { fields["shelfID"] = shelfID }
            if let rank = attr.rank { fields["rank"] = "\(rank)" }
            if let slotKind = attr.slotKind { fields["slotKind"] = slotKind }
            return fields
        }
        guard recommendedEntryIDs.contains(entry) || currentSourceContext == .homeRecommend else { return nil }
        return ["entryID": entry.uuidString, "source": currentSourceContext.rawValue,
                "engine": activeRecommendationEngine,
                "automatic": "\(recommendedEntryIDs.contains(entry))",
                "position": "\(index)", "playedSeconds": "\(Int(accumulatedPlaybackTime))"]
    }

    func recommendationFeedbackProperties(songID: String, action: String) -> [String: String] {
        var fields: [String: String]
        if currentSong?.id == songID {
            fields = recommendationAttribution ?? [
                "source": currentSourceContext.rawValue,
                "automatic": "false",
            ]
        } else {
            fields = [
                "source": "other",
                "automatic": "false",
            ]
        }
        fields["songID"] = songID
        fields["action"] = action
        if fields["engine"] == nil {
            fields["engine"] = activeRecommendationEngine
        }
        return fields
    }

    private func emitPlaybackEvent(_ kind: PlaybackEventKind) {
        guard let currentSong else { return }
        let event = PlaybackHistoryEvent(
            song: currentSong,
            playedAt: Date(),
            kind: kind,
            listenedSeconds: accumulatedPlaybackTime,
            isAutomaticRecommendation: currentEntryWasRecommended
        )
        qualifiedPlayEvent = event
        onPlaybackEvent?(event)
    }

    private func recordSkipIfNeeded() {
        guard failedItemGeneration != playbackGeneration, currentSong != nil, accumulatedPlaybackTime >= 3,
              !hasCompletedCurrentPlay else { return }
        emitPlaybackEvent(.skipped)
    }

    private func finishCurrentSong() {
        guard currentSong != nil, !hasCompletedCurrentPlay else { return }
        PlaybackDiagnosticsLog.shared.record(
            category: "Player",
            event: "didPlayToEnd",
            fields: [
                "songID": currentSong?.id ?? "nil",
                "progress": PlaybackDiagnosticsLog.fmtSeconds(progress),
                "itemTime": Self.optionalSeconds(player?.currentItem?.currentTime().seconds),
                "duration": PlaybackDiagnosticsLog.fmtSeconds(duration),
                "itemDuration": Self.optionalSeconds(player?.currentItem?.duration.seconds),
            ]
        )
        hasCompletedCurrentPlay = true
        if hasQualifiedCurrentPlay { emitPlaybackEvent(.completed) }
        emitListeningSessionIfNeeded(wasSkipped: false, wasCompleted: true)

        if shouldPauseOnTrackEnd?() == true || heartbeatPausedAfterClear {
            pause()
            return
        }

        if repeatMode == .one {
            replayCurrentSong()
            return
        }

        guard let queueIndex, !queue.isEmpty else {
            pause()
            return
        }
        let nextIndex: Int
        if queue.indices.contains(queueIndex + 1) {
            nextIndex = queueIndex + 1
        } else if repeatMode == .all {
            nextIndex = 0
        } else if isHeartbeatModeEnabled, onHeartbeatReplenishNeeded != nil {
            persistPlaybackState(force: true)
            requestHeartbeatReplenishNow(advanceWhenReady: true)
            return
        } else {
            heartbeatPausedAfterClear = false
            pause()
            return
        }

        persistPlaybackState(force: true)
        if nextIndex == queueIndex {
            replayCurrentSong()
            return
        }
        if let player,
           let preloaded = preloadedNextItem,
           preloadedNextSongID == queue[nextIndex].id {
            if player.currentItem !== preloaded,
               player.items().contains(preloaded) {
                player.advanceToNextItem()
            }
            if player.currentItem === preloaded {
                adoptPreloadedItem(preloaded, at: nextIndex, autoplay: true, isAutoAdvance: true)
                return
            }
        }
        let standby = takePreparedPlayer(for: queue[nextIndex])
        self.queueIndex = nextIndex
        loadCurrentSong(queue[nextIndex], autoplay: true, preparedPlayer: standby, isAutoAdvance: true)
    }

    private func replayCurrentSong() {
        guard let currentSong else { return }
        if isDemoPlayback {
            accumulatedPlaybackTime = 0
            hasQualifiedCurrentPlay = false
            hasCompletedCurrentPlay = false
            currentTrackWasAutoAdvanced = true
            seek(to: 0)
            isPlaying = true
            isBuffering = false
            startDemoProgressTask()
            updateNowPlayingInfo(force: true)
            persistPlaybackState(force: true)
        } else {
            // Reload a fresh AVPlayerItem at 0:00 instead of seeking an ended AVQueuePlayer item;
            // prevents infinite buffering on 1-song queues and FLAC stream seek-offset drift.
            loadCurrentSong(currentSong, autoplay: true, isAutoAdvance: true)
        }
    }

    private func emitListeningSessionIfNeeded(
        wasSkipped: Bool,
        wasCompleted: Bool
    ) {
        guard !hasEmittedSessionForCurrentTrack,
              let song = currentSong,
              song.streamURL.scheme != "navi-demo",
              accumulatedPlaybackTime >= 3 else {
            return
        }
        hasEmittedSessionForCurrentTrack = true
        let observedRate = Double(player?.rate ?? 0)
        let effectiveRate = observedRate > 0 ? observedRate : 1.0
        let entryAttr = currentEntryAttribution
        let resolvedSource = entryAttr?.source
            ?? (currentEntryWasRecommended ? .heartbeatMode : currentSourceContext)
        let resolvedIsHeartbeat = (entryAttr?.source == .heartbeatMode)
            || (entryAttr == nil && (currentEntryWasRecommended || currentSourceContext == .heartbeatMode))
        let record = ListeningSessionRecord(
            startedAt: currentSessionStartedAt,
            endedAt: Date(),
            songID: song.id,
            title: song.title,
            artist: song.artist,
            album: song.album,
            durationSeconds: duration > 0 ? duration : song.duration,
            playedSeconds: accumulatedPlaybackTime,
            sourceContext: resolvedSource,
            wasSkipped: wasSkipped,
            wasCompleted: wasCompleted,
            networkType: activeStreamWasCellular ? "cellular" : "wifi",
            crossfadeUsed: currentTrackUsedCrossfade,
            bpm: song.bpm,
            bitRate: song.bitRate,
            samplingRate: song.samplingRate,
            bitDepth: song.bitDepth,
            suffix: song.suffix,
            genre: song.genre,
            year: song.year,
            playbackRate: effectiveRate,
            seekCount: currentTrackSeekCount,
            pauseCount: currentTrackPauseCount,
            skipPositionSeconds: wasSkipped ? progress : nil,
            isHeartbeatMode: resolvedIsHeartbeat,
            isAutoAdvanced: currentTrackWasAutoAdvanced
        )
        onListeningSessionFinished?(record)
    }

    private func tearDownPlayer() {
        crossfadeDeck.cancelAll()
        demoProgressTask?.cancel()
        demoProgressTask = nil
        isDemoPlayback = false
        clearPreload()
        player?.pause()
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        clearItemObservers()
        timeControlStatusObservation?.invalidate()
        timeControlStatusObservation = nil
        currentItemObservation?.invalidate()
        currentItemObservation = nil
        player?.removeAllItems()
        player = nil
    }

    // MARK: 播放恢复与持久化迁移

    private func finishPlaybackRestore(at target: TimeInterval) {
        restoreTimeoutTask?.cancel()
        progress = target
        isRestoringPlayback = false
        pendingRestoreProgress = nil
        pendingSeekTarget = nil
        lastObservedProgress = target
        lastPersistedProgress = target
        seekRevision &+= 1
        syncPreloadedNextItem()
        updateNowPlayingInfo(force: true)
        persistPlaybackState(force: true)
        if playsAfterRestore {
            playsAfterRestore = false
            play()
        }
    }

    private func restorePositionIfReady() {
        guard isRestoringPlayback, let saved = pendingRestoreProgress,
              pendingSeekTarget == nil, player?.currentItem?.status == .readyToPlay else { return }
        let target = duration > 0 ? min(saved, duration) : saved
        performSeek(to: target, finishesRestore: true, source: "restore")
    }

    private func scheduleRestoreTimeout(
        generation: Int
    ) {
        restoreTimeoutTask?.cancel()
        restoreTimeoutTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(15))
            } catch {
                return
            }
            guard let self,
                  self.playbackGeneration == generation,
                  self.isRestoringPlayback else {
                return
            }
            self.playbackErrorMessage = "恢复播放位置较慢，请检查网络或点按重试。"
        }
    }

    // MARK: 系统音频会话

    private func prepareAudioSession() {
        AudioSessionCoordinator.shared.preparePlaybackCategory()
    }

    private func activateAudioSessionAndStart(
        player: AVPlayer,
        generation: Int
    ) {
        if ownsAudioSession {
            player.play()
            isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            return
        }
        audioSessionActivationTask?.cancel()
        audioSessionActivationTask = Task { @MainActor [weak self, weak player] in
            do {
                try await AudioSessionCoordinator.shared.activatePlayback()
                guard let self, let player,
                      !Task.isCancelled,
                      self.playbackGeneration == generation,
                      self.isPlaying else {
                    return
                }
                self.ownsAudioSession = true
                player.play()
                self.isBuffering =
                    player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                self.updateNowPlayingInfo(force: true)
            } catch {
                guard let self,
                      !Task.isCancelled,
                      self.playbackGeneration == generation else {
                    return
                }
                self.isPlaying = false
                self.isBuffering = false
                self.playbackErrorMessage =
                    "无法启用音频：\(error.localizedDescription)"
                self.updateNowPlayingInfo(force: true)
            }
        }
    }

    private func deactivateAudioSession() {
        audioSessionActivationTask?.cancel()
        audioSessionActivationTask = nil
        guard ownsAudioSession else { return }
        ownsAudioSession = false
        AudioSessionCoordinator.shared.deactivatePlayback()
    }

    /// Automatically clears a transient offline failure once cellular/Wi-Fi connectivity returns
    /// (e.g. exiting an elevator or subway dead-zone), granting a fresh recovery attempt.
    func recoverAfterNetworkRestored() {
        guard !isDemoPlayback,
              currentSong != nil,
              playbackErrorMessage != nil,
              networkRetryTask == nil else {
            return
        }
        hasAutoRetriedCurrentTrack = false
        retryPlayback()
    }

    private func installAudioSessionObservers() {
        let center = NotificationCenter.default
        audioSessionObservers.append(
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(),
                queue: .main
            ) { [weak self] notification in
                let rawType = notification.userInfo?[
                    AVAudioSessionInterruptionTypeKey
                ] as? UInt
                let rawOptions = notification.userInfo?[
                    AVAudioSessionInterruptionOptionKey
                ] as? UInt
                Task { @MainActor [weak self] in
                    self?.handleAudioInterruption(
                        rawType: rawType,
                        rawOptions: rawOptions
                    )
                }
            }
        )
        audioSessionObservers.append(
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: AVAudioSession.sharedInstance(),
                queue: .main
            ) { [weak self] notification in
                let rawReason = notification.userInfo?[
                    AVAudioSessionRouteChangeReasonKey
                ] as? UInt
                Task { @MainActor [weak self] in
                    guard rawReason.flatMap(
                        AVAudioSession.RouteChangeReason.init(rawValue:)
                    ) == .oldDeviceUnavailable else {
                        return
                    }
                    self?.pause()
                }
            }
        )
        audioSessionObservers.append(
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: AVAudioSession.sharedInstance(),
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.ownsAudioSession = false
                    self.prepareAudioSession()
                    PlaybackDiagnosticsLog.shared.record(
                        category: "AudioSession",
                        event: "mediaServicesReset"
                    )
                }
            }
        )
    }

    private func handleAudioInterruption(
        rawType: UInt?,
        rawOptions: UInt?
    ) {
        guard let rawType,
              let type = AVAudioSession.InterruptionType(
                rawValue: rawType
              ) else {
            return
        }
        switch type {
        case .began:
            ownsAudioSession = false
            let wasPlaying = isPlaying
            pause()
            shouldResumeAfterInterruption = wasPlaying
        case .ended:
            let options = AVAudioSession.InterruptionOptions(
                rawValue: rawOptions ?? 0
            )
            let shouldResume = shouldResumeAfterInterruption
                && options.contains(.shouldResume)
            shouldResumeAfterInterruption = false
            if shouldResume {
                play()
            }
        @unknown default:
            break
        }
    }

    // MARK: 诊断快照

    func makeDiagnosticSnapshot(
        lyrics: [LyricLine] = [],
        lyricsOrigin: String = "none",
        lyricsFromCache: Bool = false,
        lyricsAdvanceTime: TimeInterval = 0,
        highlightedLyricID: LyricLine.ID? = nil
    ) -> PlaybackDiagnosticsLog.LivePlaybackSnapshot? {
        guard let song = currentSong else { return nil }
        let item = player?.currentItem
        let rawItemDuration = item?.duration.seconds
        let resolvedItemDuration = rawItemDuration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let rawItemTime = item?.currentTime().seconds
        let resolvedItemTime = rawItemTime.flatMap { $0.isFinite ? $0 : nil }

        let highlightedIndex = highlightedLyricID.flatMap { id in
            lyrics.firstIndex(where: { $0.id == id })
        }
        let highlightedLine = highlightedIndex.map { lyrics[$0] }
        let nextLine: LyricLine? = {
            if let idx = highlightedIndex, idx + 1 < lyrics.count {
                return lyrics[idx + 1]
            }
            return highlightedIndex == nil ? lyrics.first : nil
        }()

        let itemStatusName: String = {
            guard let status = item?.status else { return "noItem" }
            switch status {
            case .unknown: return "unknown"
            case .readyToPlay: return "readyToPlay"
            case .failed: return "failed"
            @unknown default: return "other"
            }
        }()

        return PlaybackDiagnosticsLog.LivePlaybackSnapshot(
            songID: song.id,
            title: song.title,
            artist: song.artist,
            suffix: song.suffix ?? "",
            bitRate: song.bitRate,
            isDemo: isDemoPlayback,
            isPlaying: isPlaying,
            isBuffering: isBuffering,
            isRestoring: isRestoringPlayback,
            playerRate: player?.rate ?? 0,
            timeControlStatus: player.map { Self.timeControlStatusName($0.timeControlStatus) } ?? "noPlayer",
            waitingReason: player?.reasonForWaitingToPlay?.rawValue ?? "none",
            itemStatus: itemStatusName,
            songDuration: duration,
            itemDuration: resolvedItemDuration,
            storeProgress: progress,
            itemCurrentTime: resolvedItemTime,
            loadedRangeSummary: Self.timeRangesSummary(item?.loadedTimeRanges),
            seekableRangeSummary: Self.timeRangesSummary(item?.seekableTimeRanges),
            queueCount: queue.count,
            queueIndex: queueIndex,
            repeatMode: repeatMode.rawValue,
            isShuffleEnabled: isShuffleEnabled,
            seekRevision: seekRevision,
            playbackError: playbackErrorMessage,
            lyricsOrigin: lyricsOrigin,
            lyricsFromCache: lyricsFromCache,
            lyricsCount: lyrics.count,
            lyricsSyllableSynced: lyrics.contains(where: \.isSyllableSynced),
            lyricsAdvanceTime: lyricsAdvanceTime,
            highlightedLyricTime: highlightedLine?.time,
            highlightedLyricText: highlightedLine?.text,
            nextLyricTime: nextLine?.time,
            nextLyricText: nextLine?.text
        )
    }

    private static func optionalSeconds(_ value: TimeInterval?) -> String {
        guard let value, value.isFinite else { return "nil" }
        return PlaybackDiagnosticsLog.fmtSeconds(value)
    }

    private static func timeControlStatusName(_ status: AVPlayer.TimeControlStatus) -> String {
        switch status {
        case .paused: "paused"
        case .waitingToPlayAtSpecifiedRate: "waiting"
        case .playing: "playing"
        @unknown default: "other"
        }
    }

    private static func timeRangesSummary(_ ranges: [NSValue]?) -> String {
        guard let ranges, !ranges.isEmpty else { return "[]" }
        let formatted = ranges.prefix(3).compactMap { value -> String? in
            let range = value.timeRangeValue
            let start = range.start.seconds
            let dur = range.duration.seconds
            guard start.isFinite, dur.isFinite else { return nil }
            return String(format: "%.1f..%.1f", start, start + dur)
        }
        return "[\(formatted.joined(separator: ","))]"
    }

    // MARK: 锁屏与耳机遥控

    func refreshNowPlayingInfo() {
        updateNowPlayingInfo(force: true)
    }

    func syncFavoriteRemoteState() {
        updateRemoteCommandAvailability()
    }

    private var commandAvailability: NowPlayingRemoteController.CommandAvailability {
        let activeSong = currentSong
        return NowPlayingRemoteController.CommandAvailability(
            canTogglePlayback: canTogglePlayback,
            isPlaying: isPlaying,
            canPlayPrevious: canPlayPrevious,
            canPlayNext: canPlayNext,
            duration: duration,
            repeatMode: repeatMode,
            isShuffleEnabled: isShuffleEnabled,
            canToggleFavorite: activeSong != nil && onSetFavoriteRequested != nil,
            isFavorite: activeSong.map { isFavoriteProvider?($0.id) ?? false } ?? false
        )
    }

    private func configureRemoteCommands() {
        remoteController.configureRemoteCommands(
            handlers: NowPlayingRemoteController.CommandHandlers(
                play: { [weak self] in self?.play() },
                pause: { [weak self] in self?.pause() },
                togglePlayPause: { [weak self] in self?.togglePlayPause() },
                previousTrack: { [weak self] in self?.playPrevious() },
                nextTrack: { [weak self] in self?.playNext() },
                seek: { [weak self] position in self?.seekFromRemote(to: position) },
                setRepeatMode: { [weak self] mode in self?.setRepeatMode(mode) },
                setShuffleEnabled: { [weak self] enabled in self?.setShuffleEnabled(enabled) },
                setFavorite: { [weak self] shouldFavorite in
                    guard let self, let song = self.currentSong else { return }
                    self.onSetFavoriteRequested?(song, shouldFavorite)
                }
            )
        )
        updateRemoteCommandAvailability()
    }

    private func updateRemoteCommandAvailability() {
        remoteController.updateAvailability(commandAvailability)
    }

    private func updateNowPlayingInfo(
        force: Bool = false
    ) {
        guard let song = currentSong else { return }
        let elapsed = estimatedProgress()
        let lyricSubtitle = lockScreenLyricSubtitleProvider?(song, elapsed)
        remoteController.updateNowPlayingInfo(
            song: song,
            elapsed: elapsed,
            duration: duration,
            isPlaying: isPlaying,
            availability: commandAvailability,
            lyricSubtitle: lyricSubtitle,
            force: force
        )
    }

    private static func normalizedServerURL(_ value: String) -> String {
        LibraryIdentity.normalizedKey(value)
    }

    isolated deinit {
        restoreTimeoutTask?.cancel()
        flacSwapSeekTask?.cancel()
        remoteSeekCoalesceTask?.cancel()
        audioSessionActivationTask?.cancel()
        demoProgressTask?.cancel()
        tearDownPlayer()
        for observer in audioSessionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}
