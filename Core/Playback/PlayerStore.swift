import AVFoundation
import Foundation
import MediaPlayer
import Observation
import UIKit

// MARK: - 播放状态（对应 MeloX PlayerStore 的歌词渲染所需接口）

nonisolated struct NowPlayingSong: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval
    let streamURL: URL
    let artworkURL: URL?
    /// Safe server-side identifier used to rebuild an authenticated artwork
    /// URL. Authenticated URLs themselves must never be persisted.
    let artworkIdentifier: String?

    init(
        id: String,
        title: String,
        artist: String,
        album: String,
        duration: TimeInterval,
        streamURL: URL,
        artworkURL: URL?,
        artworkIdentifier: String? = nil
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration.isFinite ? max(duration, 0) : 0
        self.streamURL = streamURL
        self.artworkURL = artworkURL
        self.artworkIdentifier = artworkIdentifier
    }

    // 兼容 MeloX 歌词分享代码的命名
    var name: String { title }
    var artistText: String { artist }
}

nonisolated enum RepeatMode: String, CaseIterable, Codable, Sendable {
    case off
    case all
    case one

    var next: RepeatMode {
        switch self {
        case .off: .all
        case .all: .one
        case .one: .off
        }
    }

    var isActive: Bool {
        self != .off
    }

    var systemImage: String {
        switch self {
        case .off, .all: "repeat"
        case .one: "repeat.1"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .off: "循环播放：关闭"
        case .all: "循环播放：列表循环"
        case .one: "循环播放：单曲循环"
        }
    }

    var remoteRepeatType: MPRepeatType {
        switch self {
        case .off: .off
        case .all: .all
        case .one: .one
        }
    }

    init(remoteRepeatType: MPRepeatType) {
        switch remoteRepeatType {
        case .off: self = .off
        case .one: self = .one
        case .all: self = .all
        @unknown default: self = .off
        }
    }
}

@MainActor
@Observable
final class PlayerStore {
    private nonisolated struct PersistedSong: Codable, Sendable {
        let id: String
        let title: String
        let artist: String
        let album: String
        let duration: TimeInterval
        let artworkIdentifier: String?

        init(song: NowPlayingSong, resolvedDuration: TimeInterval? = nil) {
            id = song.id
            title = song.title
            artist = song.artist
            album = song.album
            let value = resolvedDuration ?? song.duration
            duration = value.isFinite ? max(value, 0) : 0
            artworkIdentifier = song.artworkIdentifier
        }

        @MainActor
        func makeNowPlayingSong(
            using client: SubsonicClient
        ) -> NowPlayingSong {
            NowPlayingSong(
                id: id,
                title: title,
                artist: artist,
                album: album,
                duration: duration,
                streamURL: client.streamURL(songID: id),
                artworkURL: client.coverURL(
                    coverArt: artworkIdentifier,
                    size: 900
                ),
                artworkIdentifier: artworkIdentifier
            )
        }
    }

    private nonisolated struct PersistedPlaybackState: Codable, Sendable {
        let serverURL: String
        let queue: [PersistedSong]
        let queueIndex: Int
        let progress: TimeInterval
        let queueRevision: String?
    }

    private nonisolated struct PersistedPlaybackCursor: Codable, Sendable {
        let serverURL: String
        let queueRevision: String
        let queueIndex: Int
        let progress: TimeInterval
    }

    private nonisolated struct ThreadSafeDefaults: @unchecked Sendable {
        let value: UserDefaults
    }

    private static let playbackStateKey = "lastPlaybackState.v3."
    private static let playbackCursorKey = "lastPlaybackCursor.v1."
    private static let repeatModeKey = "playback.repeatMode"
    private static let shuffleEnabledKey = "playback.isShuffleEnabled"
    private static let persistenceInterval: TimeInterval = 2
    private static let progressObservationInterval: TimeInterval = 0.2
    private static let cursorPersistenceQueue = DispatchQueue(
        label: "com.makeapp.NaviLyrics.playback-cursor",
        qos: .utility
    )

    // MARK: 歌词视图依赖的成员（与 MeloX PlayerStore 对齐）

    private(set) var isPlaying = false
    private(set) var isBuffering = false
    private(set) var playbackErrorMessage: String?
    private(set) var duration: TimeInterval = 0
    private(set) var seekRevision = 0
    private(set) var currentSong: NowPlayingSong?
    private(set) var queue: [NowPlayingSong] = []
    private(set) var queueIndex: Int?
    private(set) var repeatMode: RepeatMode = .off
    private(set) var isShuffleEnabled = false
    private(set) var qualifiedPlayEvent: PlaybackHistoryEvent?
    @ObservationIgnored var onPlaybackEvent: ((PlaybackHistoryEvent) -> Void)?
    /// 当前播放进度（秒），由时间观察器持续更新，歌词视图 onChange 依赖
    private(set) var progress: TimeInterval = 0

    var canTogglePlayback: Bool {
        currentSong != nil && !isRestoringPlayback && (player != nil || isDemoPlayback)
    }

    /// 下一首将自动播放的歌曲（用于歌词预取；单曲循环时无需额外预取）。
    var nextSong: NowPlayingSong? {
        guard let queueIndex, !queue.isEmpty, repeatMode != .one else {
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

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var playbackEndObserver: NSObjectProtocol?
    private var playbackFailureObserver: NSObjectProtocol?
    private var audioSessionObservers: [NSObjectProtocol] = []
    private var itemStatusObservation: NSKeyValueObservation?
    private var timeControlStatusObservation: NSKeyValueObservation?
    private var restoreTimeoutTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var audioSessionActivationTask: Task<Void, Never>?
    private var nowPlayingArtwork: MPMediaItemArtwork?
    private var demoProgressTask: Task<Void, Never>?
    private var remoteCommandHandlers: [
        (command: MPRemoteCommand, token: Any)
    ] = []
    private let defaults: UserDefaults
    private var persistenceServerURL: String?
    private var queueRevision = UUID().uuidString
    private var isQueueSnapshotDirty = false
    private var originalQueue: [NowPlayingSong] = []
    private var lastPersistedProgress: TimeInterval = -.infinity
    private var lastNowPlayingInfoProgress: TimeInterval = -.infinity
    private(set) var isRestoringPlayback = false
    private var playsAfterRestore = false
    private var shouldResumeAfterInterruption = false
    private var ownsAudioSession = false
    private var playbackGeneration = 0
    private var accumulatedPlaybackTime: TimeInterval = 0
    private var lastObservedProgress: TimeInterval?
    private var hasQualifiedCurrentPlay = false
    private var hasCompletedCurrentPlay = false
    private var isDemoPlayback = false
    private var pendingRestoreProgress: TimeInterval?
    private var pendingSeekTarget: TimeInterval?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let rawRepeat = defaults.string(forKey: Self.repeatModeKey),
           let savedRepeat = RepeatMode(rawValue: rawRepeat) {
            repeatMode = savedRepeat
        }
        isShuffleEnabled = defaults.bool(forKey: Self.shuffleEnabledKey)
        prepareAudioSession()
        installAudioSessionObservers()
        configureRemoteCommands()
    }

    // MARK: 控制

    func cycleRepeatMode() {
        setRepeatMode(repeatMode.next)
    }

    func setRepeatMode(_ mode: RepeatMode) {
        guard repeatMode != mode else { return }
        repeatMode = mode
        defaults.set(mode.rawValue, forKey: Self.repeatModeKey)
        updateRemoteCommandAvailability()
    }

    func toggleShuffle() {
        setShuffleEnabled(!isShuffleEnabled)
    }

    func setShuffleEnabled(_ enabled: Bool) {
        guard isShuffleEnabled != enabled else { return }
        isShuffleEnabled = enabled
        defaults.set(enabled, forKey: Self.shuffleEnabledKey)

        if enabled {
            if queue.count > 1 {
                originalQueue = queue
                if let currentIndex = queueIndex,
                   queue.indices.contains(currentIndex) {
                    let current = queue[currentIndex]
                    var remaining = queue
                    remaining.remove(at: currentIndex)
                    remaining.shuffle()
                    queue = [current] + remaining
                    queueIndex = 0
                } else {
                    queue.shuffle()
                }
                markQueueSnapshotDirty()
                persistPlaybackState(force: true)
            }
        } else if !originalQueue.isEmpty {
            let restored = originalQueue
            originalQueue = []
            queue = restored
            if let currentID = currentSong?.id,
               let restoredIndex = restored.firstIndex(where: { $0.id == currentID }) {
                queueIndex = restoredIndex
            } else if let currentIndex = queueIndex {
                queueIndex = min(currentIndex, max(restored.count - 1, 0))
            }
            markQueueSnapshotDirty()
            persistPlaybackState(force: true)
        }
        updateRemoteCommandAvailability()
    }

    func load(song: NowPlayingSong, autoplay: Bool = true) {
        if currentSong?.id != song.id { recordSkipIfNeeded() }
        persistPlaybackState(force: true)
        isRestoringPlayback = false
        restoreTimeoutTask?.cancel()
        originalQueue = []
        queue = [song]
        queueIndex = 0
        markQueueSnapshotDirty()
        loadCurrentSong(song, autoplay: autoplay)
    }

    func load(
        queue: [NowPlayingSong],
        startingAt index: Int,
        autoplay: Bool = true
    ) {
        guard queue.indices.contains(index) else { return }
        if currentSong?.id != queue[index].id { recordSkipIfNeeded() }
        persistPlaybackState(force: true)
        isRestoringPlayback = false
        restoreTimeoutTask?.cancel()
        if isShuffleEnabled, queue.count > 1 {
            originalQueue = queue
            let selected = queue[index]
            var remaining = queue
            remaining.remove(at: index)
            remaining.shuffle()
            self.queue = [selected] + remaining
            queueIndex = 0
        } else {
            originalQueue = []
            self.queue = queue
            queueIndex = index
        }
        markQueueSnapshotDirty()
        loadCurrentSong(self.queue[queueIndex ?? 0], autoplay: autoplay)
    }

    func playQueueItem(at index: Int) {
        guard queue.indices.contains(index) else { return }
        if queueIndex != index { recordSkipIfNeeded() }
        persistPlaybackState(force: true)
        isRestoringPlayback = false
        restoreTimeoutTask?.cancel()
        queueIndex = index
        loadCurrentSong(queue[index], autoplay: true)
    }

    /// Adds songs after the current item or at the end of the queue.
    /// If nothing is playing yet, the first song starts immediately.
    func enqueue(
        _ songs: [NowPlayingSong],
        afterCurrent: Bool
    ) {
        guard !songs.isEmpty else { return }
        guard let currentIndex = queueIndex,
              currentSong != nil,
              queue.indices.contains(currentIndex) else {
            load(queue: songs, startingAt: 0)
            return
        }

        let insertionIndex = afterCurrent
            ? currentIndex + 1
            : queue.count
        queue.insert(contentsOf: songs, at: insertionIndex)
        if !originalQueue.isEmpty {
            if afterCurrent,
               let currentID = currentSong?.id,
               let originalIndex = originalQueue.firstIndex(where: { $0.id == currentID }) {
                originalQueue.insert(contentsOf: songs, at: originalIndex + 1)
            } else {
                originalQueue.append(contentsOf: songs)
            }
        }
        markQueueSnapshotDirty()
        persistPlaybackState(force: true)
        updateRemoteCommandAvailability()
    }

    private func loadCurrentSong(
        _ song: NowPlayingSong,
        autoplay: Bool,
        restoring: Bool = false
    ) {
        isRestoringPlayback = restoring
        playsAfterRestore = false
        restoreTimeoutTask?.cancel()
        playbackGeneration &+= 1
        let generation = playbackGeneration

        artworkTask?.cancel()
        artworkTask = nil
        tearDownPlayer()
        currentSong = song
        nowPlayingArtwork = song.artworkURL.flatMap {
            ArtworkImageRepository.shared.cachedImage(for: $0)
        }.map(Self.makeMediaArtwork(from:))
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

        let item = AVPlayerItem(url: song.streamURL)
        let newPlayer = AVPlayer(playerItem: item)
        newPlayer.automaticallyWaitsToMinimizeStalling = true
        player = newPlayer
        installTimeObserver(for: newPlayer, generation: generation)
        installPlaybackObservers(
            for: newPlayer,
            item: item,
            generation: generation
        )
        updateRemoteCommandAvailability()
        updateNowPlayingInfo(force: true)
        loadNowPlayingArtwork(for: song, generation: generation)

        if autoplay {
            play()
        } else {
            persistPlaybackState(force: true)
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
        guard let state = persistedPlaybackState(
            for: normalizedServerURL
        ), state.queue.indices.contains(state.queueIndex) else {
            return false
        }

        let restoredQueue = state.queue.map {
            $0.makeNowPlayingSong(using: client)
        }
        guard restoredQueue.indices.contains(state.queueIndex) else {
            return false
        }

        isRestoringPlayback = true
        originalQueue = []
        queue = restoredQueue
        queueIndex = state.queueIndex
        queueRevision = state.queueRevision ?? UUID().uuidString
        isQueueSnapshotDirty = false
        loadCurrentSong(restoredQueue[state.queueIndex], autoplay: false, restoring: true)

        let savedProgress = state.progress.isFinite ? state.progress : 0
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
            let revision = queueRevision
            let state = PersistedPlaybackState(
                serverURL: serverURL,
                queue: queue.enumerated().map { index, song in
                    PersistedSong(song: song, resolvedDuration: index == queueIndex ? duration : nil)
                },
                queueIndex: queueIndex,
                progress: currentProgress,
                queueRevision: revision
            )
            guard let data = try? JSONEncoder().encode(state) else { return }
            defaults.set(data, forKey: Self.playbackStateKey + serverURL)
            defaults.removeObject(forKey: Self.playbackCursorKey + serverURL)
            isQueueSnapshotDirty = false
            lastPersistedProgress = currentProgress
            return
        }

        // Hot playback loop: only persist the lightweight cursor off the main thread
        // instead of re-encoding the entire queue every few seconds.
        lastPersistedProgress = currentProgress
        let cursor = PersistedPlaybackCursor(
            serverURL: serverURL,
            queueRevision: queueRevision,
            queueIndex: queueIndex,
            progress: currentProgress
        )
        let cursorKey = Self.playbackCursorKey + serverURL
        let defaultsBox = ThreadSafeDefaults(value: defaults)
        Self.cursorPersistenceQueue.async {
            guard let data = try? JSONEncoder().encode(cursor) else { return }
            defaultsBox.value.set(data, forKey: cursorKey)
        }
    }

    func clearPersistedPlaybackState() {
        if let account = persistenceServerURL {
            defaults.removeObject(forKey: Self.playbackStateKey + account)
            defaults.removeObject(forKey: Self.playbackCursorKey + account)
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
        return queue.indices.contains(queueIndex + 1) || repeatMode == .all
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
        self.queueIndex = previousIndex
        loadCurrentSong(queue[previousIndex], autoplay: true)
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
        } else {
            pause()
            return
        }
        recordSkipIfNeeded()
        persistPlaybackState(force: true)
        if nextIndex == queueIndex {
            replayCurrentSong()
            return
        }
        self.queueIndex = nextIndex
        loadCurrentSong(queue[nextIndex], autoplay: true)
    }

    func removeQueueItems(at offsets: IndexSet) {
        guard let currentIndex = queueIndex else { return }
        let validOffsets = offsets.filter { queue.indices.contains($0) }
        guard !validOffsets.isEmpty,
              !validOffsets.contains(currentIndex) else {
            return
        }

        var removedIDs: [String] = []
        for offset in validOffsets.sorted(by: >) {
            removedIDs.append(queue[offset].id)
            queue.remove(at: offset)
        }
        if !originalQueue.isEmpty {
            for removedID in removedIDs {
                if let originalOffset = originalQueue.firstIndex(where: { $0.id == removedID }) {
                    originalQueue.remove(at: originalOffset)
                }
            }
        }
        let removedBeforeCurrent = validOffsets.filter {
            $0 < currentIndex
        }.count
        queueIndex = currentIndex - removedBeforeCurrent
        markQueueSnapshotDirty()
        persistPlaybackState(force: true)
        updateRemoteCommandAvailability()
    }

    func moveQueueItem(from offsets: IndexSet, to destination: Int) {
        guard offsets.count == 1,
              let source = offsets.first,
              queue.indices.contains(source),
              let currentIndex = queueIndex,
              source != currentIndex else {
            return
        }

        let item = queue.remove(at: source)
        var insertionIndex = destination
        if source < destination {
            insertionIndex -= 1
        }
        insertionIndex = min(max(insertionIndex, 0), queue.count)
        queue.insert(item, at: insertionIndex)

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
        let removedIDs = queue.dropFirst(currentIndex + 1).map(\.id)
        queue = Array(queue.prefix(currentIndex + 1))
        if !originalQueue.isEmpty {
            for removedID in removedIDs {
                if let originalOffset = originalQueue.firstIndex(where: { $0.id == removedID }) {
                    originalQueue.remove(at: originalOffset)
                }
            }
        }
        markQueueSnapshotDirty()
        persistPlaybackState(force: true)
        updateRemoteCommandAvailability()
    }

    func play() {
        guard currentSong != nil, !isRestoringPlayback else { return }
        if duration > 0, progress >= duration - 0.25 {
            accumulatedPlaybackTime = 0
            hasQualifiedCurrentPlay = false
            hasCompletedCurrentPlay = false
            seek(to: 0)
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
        isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        updateNowPlayingInfo(force: true)
        persistPlaybackState(force: true)
        activateAudioSessionAndStart(player: player, generation: playbackGeneration)
    }

    func pause() {
        guard currentSong != nil else { return }
        lastObservedProgress = estimatedProgress()
        audioSessionActivationTask?.cancel()
        audioSessionActivationTask = nil
        demoProgressTask?.cancel()
        demoProgressTask = nil
        player?.pause()
        isPlaying = false
        isBuffering = false
        updateNowPlayingInfo(force: true)
        persistPlaybackState(force: true)
    }

    func retryPlayback() {
        guard let currentSong else { return }
        let target = progress
        let listened = accumulatedPlaybackTime
        let qualified = hasQualifiedCurrentPlay
        loadCurrentSong(currentSong, autoplay: false, restoring: true)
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
        audioSessionActivationTask?.cancel()
        audioSessionActivationTask = nil
        artworkTask?.cancel()
        artworkTask = nil
        nowPlayingArtwork = nil
        playbackGeneration &+= 1
        tearDownPlayer()
        currentSong = nil
        queue = []
        originalQueue = []
        queueIndex = nil
        isQueueSnapshotDirty = false
        duration = 0
        progress = 0
        isPlaying = false
        isBuffering = false
        playbackErrorMessage = nil
        qualifiedPlayEvent = nil
        seekRevision &+= 1
        updateRemoteCommandAvailability()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        deactivateAudioSession()
    }

    func togglePlayPause() {
        guard canTogglePlayback else { return }
        isPlaying ? pause() : play()
    }

    func seek(to time: TimeInterval) {
        guard currentSong != nil,
              time.isFinite else {
            return
        }
        let upperBound = duration > 0 ? duration : max(time, 0)
        let target = min(max(time, 0), upperBound)
        isRestoringPlayback = false
        playsAfterRestore = false
        pendingRestoreProgress = nil
        restoreTimeoutTask?.cancel()
        performSeek(to: target, finishesRestore: false)
    }

    private func performSeek(to target: TimeInterval, finishesRestore: Bool) {
        progress = target
        lastObservedProgress = target
        seekRevision &+= 1
        if let player {
            pendingSeekTarget = target
            let generation = playbackGeneration
            let revision = seekRevision
            let cmTime = CMTime(seconds: target, preferredTimescale: 600)
            player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] completed in
                Task { @MainActor [weak self] in
                    guard let self, self.playbackGeneration == generation,
                          self.seekRevision == revision else { return }
                    self.pendingSeekTarget = nil
                    if finishesRestore, !completed {
                        self.playbackErrorMessage = "恢复播放位置失败，请重试。"
                        self.updateNowPlayingInfo(force: true)
                        return
                    }
                    let position = completed ? target : self.estimatedProgress()
                    self.progress = position
                    self.lastObservedProgress = position
                    if finishesRestore {
                        self.finishPlaybackRestore(at: position)
                    } else {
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
        guard let player else { return max(progress, 0) }
        let time = player.currentTime().seconds
        return time.isFinite ? max(time, 0) : max(progress, 0)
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
        let next = max(seconds, 0)
        if isPlaying, let previous = lastObservedProgress {
            let delta = next - previous
            if delta > 0, delta <= 2 { accumulatedPlaybackTime += delta }
        }
        lastObservedProgress = next
        progress = next
        recordQualifiedPlayIfNeeded()
        persistPlaybackState()
        updateNowPlayingInfo()
    }

    // MARK: 时间与播放器观察

    private func installTimeObserver(
        for player: AVPlayer,
        generation: Int
    ) {
        guard timeObserver == nil else { return }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(
                seconds: Self.progressObservationInterval,
                preferredTimescale: 600
            ),
            queue: .main
        ) { [weak self] time in
            let seconds = time.seconds
            guard seconds.isFinite else { return }
            Task { @MainActor [weak self] in
                guard let self,
                      self.playbackGeneration == generation else {
                    return
                }
                self.recordPlaybackProgress(seconds)
            }
        }
    }

    private func installPlaybackObservers(
        for player: AVPlayer,
        item: AVPlayerItem,
        generation: Int
    ) {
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
            let message = (notification.userInfo?[
                AVPlayerItemFailedToPlayToEndTimeErrorKey
            ] as? Error)?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self,
                      self.playbackGeneration == generation else {
                    return
                }
                self.handlePlaybackFailure(message: message)
            }
        }

        itemStatusObservation = item.observe(
            \.status,
            options: [.initial, .new]
        ) { [weak self] item, _ in
            let status = item.status
            let message = item.error?.localizedDescription
            let itemDuration = item.duration.seconds
            Task { @MainActor [weak self] in
                guard let self,
                      self.playbackGeneration == generation else {
                    return
                }
                self.handleItemStatus(
                    status,
                    duration: itemDuration,
                    errorMessage: message
                )
            }
        }

        timeControlStatusObservation = player.observe(
            \.timeControlStatus,
            options: [.initial, .new]
        ) { [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self,
                      self.playbackGeneration == generation else {
                    return
                }
                self.isBuffering =
                    self.isPlaying
                    && status == .waitingToPlayAtSpecifiedRate
            }
        }
    }

    private func handleItemStatus(
        _ status: AVPlayerItem.Status,
        duration itemDuration: TimeInterval,
        errorMessage: String?
    ) {
        switch status {
        case .readyToPlay:
            if itemDuration.isFinite, itemDuration > 0 {
                duration = itemDuration
                if let song = currentSong, song.duration != itemDuration {
                    let resolved = NowPlayingSong(
                        id: song.id, title: song.title, artist: song.artist, album: song.album,
                        duration: itemDuration, streamURL: song.streamURL, artworkURL: song.artworkURL,
                        artworkIdentifier: song.artworkIdentifier
                    )
                    currentSong = resolved
                    if let index = queueIndex, queue.indices.contains(index) {
                        queue[index] = resolved
                        markQueueSnapshotDirty()
                    }
                    if let originalIndex = originalQueue.firstIndex(where: { $0.id == resolved.id }) {
                        originalQueue[originalIndex] = resolved
                    }
                }
            }
            restorePositionIfReady()
            playbackErrorMessage = nil
            updateNowPlayingInfo(force: true)
        case .failed:
            handlePlaybackFailure(message: errorMessage)
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    private func handlePlaybackFailure(message: String?) {
        isPlaying = false
        isBuffering = false
        // Keep the saved position intact if preparation or the restoring seek failed.
        isRestoringPlayback = pendingRestoreProgress != nil
        pendingSeekTarget = nil
        restoreTimeoutTask?.cancel()
        playbackErrorMessage = message.map {
            "播放失败：\($0)"
        } ?? "播放失败，请检查网络或音频格式"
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
        emitPlaybackEvent(.qualified)
    }

    private func emitPlaybackEvent(_ kind: PlaybackEventKind) {
        guard let currentSong else { return }
        let event = PlaybackHistoryEvent(
            song: currentSong,
            playedAt: Date(),
            kind: kind
        )
        qualifiedPlayEvent = event
        onPlaybackEvent?(event)
    }

    private func recordSkipIfNeeded() {
        guard currentSong != nil, accumulatedPlaybackTime >= 3,
              !hasCompletedCurrentPlay else { return }
        emitPlaybackEvent(.skipped)
    }

    private func finishCurrentSong() {
        guard currentSong != nil, !hasCompletedCurrentPlay else { return }
        hasCompletedCurrentPlay = true
        if hasQualifiedCurrentPlay { emitPlaybackEvent(.completed) }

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
        } else {
            pause()
            return
        }

        persistPlaybackState(force: true)
        if nextIndex == queueIndex {
            replayCurrentSong()
            return
        }
        self.queueIndex = nextIndex
        loadCurrentSong(queue[nextIndex], autoplay: true)
    }

    private func replayCurrentSong() {
        accumulatedPlaybackTime = 0
        hasQualifiedCurrentPlay = false
        hasCompletedCurrentPlay = false
        seek(to: 0)
        if isDemoPlayback {
            isPlaying = true
            isBuffering = false
            startDemoProgressTask()
            updateNowPlayingInfo(force: true)
            persistPlaybackState(force: true)
        } else if let player {
            isPlaying = true
            isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            updateNowPlayingInfo(force: true)
            persistPlaybackState(force: true)
            activateAudioSessionAndStart(player: player, generation: playbackGeneration)
        }
    }

    private func tearDownPlayer() {
        demoProgressTask?.cancel()
        demoProgressTask = nil
        isDemoPlayback = false
        player?.pause()
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        if let playbackEndObserver {
            NotificationCenter.default.removeObserver(playbackEndObserver)
        }
        playbackEndObserver = nil
        if let playbackFailureObserver {
            NotificationCenter.default.removeObserver(
                playbackFailureObserver
            )
        }
        playbackFailureObserver = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        timeControlStatusObservation?.invalidate()
        timeControlStatusObservation = nil
        player?.replaceCurrentItem(with: nil)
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
        performSeek(to: target, finishesRestore: true)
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

    private func persistedPlaybackState(
        for normalizedServerURL: String
    ) -> PersistedPlaybackState? {
        guard let data = defaults.data(forKey: Self.playbackStateKey + normalizedServerURL),
              let state = try? JSONDecoder().decode(PersistedPlaybackState.self, from: data),
              state.serverURL == normalizedServerURL else { return nil }
        if let stateRevision = state.queueRevision,
           let cursorData = defaults.data(forKey: Self.playbackCursorKey + normalizedServerURL),
           let cursor = try? JSONDecoder().decode(PersistedPlaybackCursor.self, from: cursorData),
           cursor.serverURL == normalizedServerURL,
           cursor.queueRevision == stateRevision,
           state.queue.indices.contains(cursor.queueIndex) {
            return PersistedPlaybackState(
                serverURL: state.serverURL,
                queue: state.queue,
                queueIndex: cursor.queueIndex,
                progress: cursor.progress,
                queueRevision: state.queueRevision
            )
        }
        return state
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
            shouldResumeAfterInterruption = isPlaying
            pause()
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

    // MARK: 锁屏与耳机遥控

    func refreshNowPlayingInfo() {
        updateNowPlayingInfo(force: true)
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()

        remoteCommandHandlers.append((
            center.playCommand,
            center.playCommand.addTarget { [weak self] _ in
                Task { @MainActor [weak self] in self?.play() }
                return .success
            }
        ))
        remoteCommandHandlers.append((
            center.pauseCommand,
            center.pauseCommand.addTarget { [weak self] _ in
                Task { @MainActor [weak self] in self?.pause() }
                return .success
            }
        ))
        remoteCommandHandlers.append((
            center.togglePlayPauseCommand,
            center.togglePlayPauseCommand.addTarget { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.togglePlayPause()
                }
                return .success
            }
        ))
        remoteCommandHandlers.append((
            center.previousTrackCommand,
            center.previousTrackCommand.addTarget { [weak self] _ in
                Task { @MainActor [weak self] in self?.playPrevious() }
                return .success
            }
        ))
        remoteCommandHandlers.append((
            center.nextTrackCommand,
            center.nextTrackCommand.addTarget { [weak self] _ in
                Task { @MainActor [weak self] in self?.playNext() }
                return .success
            }
        ))
        remoteCommandHandlers.append((
            center.changePlaybackPositionCommand,
            center.changePlaybackPositionCommand.addTarget {
                [weak self] event in
                guard let event = event
                    as? MPChangePlaybackPositionCommandEvent else {
                    return .commandFailed
                }
                let position = event.positionTime
                Task { @MainActor [weak self] in
                    self?.seek(to: position)
                }
                return .success
            }
        ))
        remoteCommandHandlers.append((
            center.changeRepeatModeCommand,
            center.changeRepeatModeCommand.addTarget { [weak self] event in
                guard let event = event as? MPChangeRepeatModeCommandEvent else {
                    return .commandFailed
                }
                let mode = RepeatMode(remoteRepeatType: event.repeatType)
                Task { @MainActor [weak self] in
                    self?.setRepeatMode(mode)
                }
                return .success
            }
        ))
        remoteCommandHandlers.append((
            center.changeShuffleModeCommand,
            center.changeShuffleModeCommand.addTarget { [weak self] event in
                guard let event = event as? MPChangeShuffleModeCommandEvent else {
                    return .commandFailed
                }
                let enabled = event.shuffleType != .off
                Task { @MainActor [weak self] in
                    self?.setShuffleEnabled(enabled)
                }
                return .success
            }
        ))
        updateRemoteCommandAvailability()
    }

    private func updateRemoteCommandAvailability() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = canTogglePlayback && !isPlaying
        center.pauseCommand.isEnabled = canTogglePlayback && isPlaying
        center.togglePlayPauseCommand.isEnabled = canTogglePlayback
        center.previousTrackCommand.isEnabled = canPlayPrevious
        center.nextTrackCommand.isEnabled = canPlayNext
        center.changePlaybackPositionCommand.isEnabled =
            canTogglePlayback && duration > 0
        center.changeRepeatModeCommand.isEnabled = true
        center.changeRepeatModeCommand.currentRepeatType = repeatMode.remoteRepeatType
        center.changeShuffleModeCommand.isEnabled = true
        center.changeShuffleModeCommand.currentShuffleType =
            isShuffleEnabled ? .items : .off
    }

    private func loadNowPlayingArtwork(
        for song: NowPlayingSong,
        generation: Int
    ) {
        guard let artworkURL = song.artworkURL else { return }
        if nowPlayingArtwork != nil {
            return
        }

        artworkTask = Task { [weak self] in
            guard let image = await ArtworkImageRepository.shared.image(
                for: artworkURL
            ), !Task.isCancelled,
                  let self,
                  self.playbackGeneration == generation,
                  self.currentSong?.id == song.id else {
                return
            }
            self.nowPlayingArtwork = Self.makeMediaArtwork(from: image)
            self.updateNowPlayingInfo(force: true)
        }
    }

    private func updateNowPlayingInfo(
        force: Bool = false
    ) {
        guard let song = currentSong else { return }
        let elapsed = estimatedProgress()
        guard force
                || abs(elapsed - lastNowPlayingInfoProgress) >= 1 else {
            return
        }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: song.title,
            MPMediaItemPropertyArtist: song.artist,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyExternalContentIdentifier: song.id,
        ]
        if !song.album.isEmpty {
            info[MPMediaItemPropertyAlbumTitle] = song.album
        }
        if duration.isFinite, duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let nowPlayingArtwork {
            info[MPMediaItemPropertyArtwork] = nowPlayingArtwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState =
            isPlaying ? .playing : .paused
        lastNowPlayingInfoProgress = elapsed
        updateRemoteCommandAvailability()
    }

    private nonisolated static func makeMediaArtwork(
        from image: UIImage
    ) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    private static func normalizedServerURL(_ value: String) -> String {
        LibraryIdentity.normalizedKey(value)
    }

    isolated deinit {
        restoreTimeoutTask?.cancel()
        audioSessionActivationTask?.cancel()
        artworkTask?.cancel()
        demoProgressTask?.cancel()
        tearDownPlayer()
        for observer in audioSessionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        for handler in remoteCommandHandlers {
            handler.command.removeTarget(handler.token)
        }
    }
}
