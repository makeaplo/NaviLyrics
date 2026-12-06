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

    private var player: AVQueuePlayer?
    private var preloadedNextItem: AVPlayerItem?
    private var preloadedNextSongID: String?
    private var timeObserver: Any?
    private var playbackEndObserver: NSObjectProtocol?
    private var playbackFailureObserver: NSObjectProtocol?
    private var audioSessionObservers: [NSObjectProtocol] = []
    private var itemStatusObservation: NSKeyValueObservation?
    private var timeControlStatusObservation: NSKeyValueObservation?
    private var currentItemObservation: NSKeyValueObservation?
    private var restoreTimeoutTask: Task<Void, Never>?
    private var audioSessionActivationTask: Task<Void, Never>?
    private var demoProgressTask: Task<Void, Never>?
    private let persistence: PlaybackPersistenceStore
    private let remoteController = NowPlayingRemoteController()
    private var persistenceServerURL: String?
    private var queueRevision = UUID().uuidString
    private var isQueueSnapshotDirty = false
    private var originalQueue: [NowPlayingSong] = []
    private var lastPersistedProgress: TimeInterval = -.infinity
    private(set) var isRestoringPlayback = false
    private var playsAfterRestore = false
    private var shouldResumeAfterInterruption = false
    private var ownsAudioSession = false
    private var playbackGeneration = 0
    private var playerInstanceGeneration = 0

    /// Exposed for regression testing of gapless next-item prebuffering.
    var preloadedUpcomingSongID: String? { preloadedNextSongID }
    private var accumulatedPlaybackTime: TimeInterval = 0
    private var lastObservedProgress: TimeInterval?
    private var hasQualifiedCurrentPlay = false
    private var hasCompletedCurrentPlay = false
    private var isDemoPlayback = false
    private var pendingRestoreProgress: TimeInterval?
    private var pendingSeekTarget: TimeInterval?

    init(defaults: UserDefaults = .standard) {
        persistence = PlaybackPersistenceStore(defaults: defaults)
        repeatMode = persistence.loadRepeatMode()
        isShuffleEnabled = persistence.loadShuffleEnabled()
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
        syncPreloadedNextItem()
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
        syncPreloadedNextItem()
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

        tearDownPlayer()
        currentSong = song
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

        let item = AVPlayerItem(url: song.streamURL)
        let newPlayer = AVQueuePlayer(items: [item])
        newPlayer.actionAtItemEnd = .pause
        newPlayer.automaticallyWaitsToMinimizeStalling = true
        playerInstanceGeneration &+= 1
        let instanceGeneration = playerInstanceGeneration
        player = newPlayer
        installPlayerObservers(for: newPlayer, instanceGeneration: instanceGeneration)
        installItemObservers(for: item, generation: generation)
        updateRemoteCommandAvailability()
        updateNowPlayingInfo(force: true)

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
        guard let restored = persistence.loadRestoredState(
            for: normalizedServerURL,
            using: client
        ) else {
            return false
        }

        isRestoringPlayback = true
        originalQueue = []
        queue = restored.queue
        queueIndex = restored.queueIndex
        queueRevision = restored.queueRevision
        isQueueSnapshotDirty = false
        loadCurrentSong(
            restored.queue[restored.queueIndex],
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
            persistence.saveSnapshot(
                account: serverURL,
                queue: queue,
                queueIndex: queueIndex,
                resolvedDuration: duration,
                progress: currentProgress,
                queueRevision: queueRevision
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
        syncPreloadedNextItem()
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
        syncPreloadedNextItem()
        updateRemoteCommandAvailability()
    }

    func play() {
        guard let currentSong else { return }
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
        remoteController.reset(availability: commandAvailability)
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
            let tolerance = CMTime(seconds: 0.2, preferredTimescale: 600)
            player.seek(to: cmTime, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] completed in
                Task { @MainActor [weak self] in
                    guard let self, self.playbackGeneration == generation,
                          self.seekRevision == revision else { return }
                    self.pendingSeekTarget = nil
                    if finishesRestore, !completed {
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
            ) { [weak self] time in
                let seconds = time.seconds
                guard seconds.isFinite else { return }
                Task { @MainActor [weak self] in
                    guard let self,
                          self.playerInstanceGeneration == instanceGeneration else {
                        return
                    }
                    self.recordPlaybackProgress(seconds)
                }
            }
        }

        timeControlStatusObservation?.invalidate()
        timeControlStatusObservation = player.observe(
            \.timeControlStatus,
            options: [.initial, .new]
        ) { [weak self] player, _ in
            let status = player.timeControlStatus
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
                    self.adoptPreloadedItem(currentItem, at: nextIndex, autoplay: self.isPlaying)
                } else if currentItem == nil, self.isPlaying {
                    self.isBuffering = false
                }
            }
        }
    }

    private func nextQueueIndexMatching(songID: String) -> Int? {
        guard let queueIndex, !queue.isEmpty else { return nil }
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
    }

    private func clearItemObservers() {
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
    }

    /// Prebuffers the upcoming song inside `AVQueuePlayer` once the current track is ready
    /// so natural track transitions are gapless and manual skips start immediately.
    private func syncPreloadedNextItem() {
        guard !isDemoPlayback,
              !isRestoringPlayback,
              let player,
              let currentItem = player.currentItem,
              currentItem.status == .readyToPlay else {
            return
        }

        let desiredNext: NowPlayingSong? = {
            guard let candidate = nextSong,
                  candidate.id != currentSong?.id,
                  candidate.streamURL.scheme != "navi-demo" else {
                return nil
            }
            return candidate
        }()

        if let desiredNext,
           preloadedNextSongID == desiredNext.id,
           let existing = preloadedNextItem,
           player.items().contains(existing) {
            player.actionAtItemEnd = .advance
            return
        }

        for trailingItem in player.items().dropFirst() {
            player.remove(trailingItem)
        }
        preloadedNextItem = nil
        preloadedNextSongID = nil

        guard let desiredNext else {
            player.actionAtItemEnd = .pause
            return
        }
        let nextItem = AVPlayerItem(url: desiredNext.streamURL)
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
        autoplay: Bool
    ) {
        guard queue.indices.contains(index) else { return }
        let song = queue[index]
        isRestoringPlayback = false
        playsAfterRestore = false
        restoreTimeoutTask?.cancel()
        playbackGeneration &+= 1
        let generation = playbackGeneration

        preloadedNextItem = nil
        preloadedNextSongID = nil
        queueIndex = index
        currentSong = song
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
            if player.rate == 0 {
                activateAudioSessionAndStart(player: player, generation: generation)
            }
        }
        updateRemoteCommandAvailability()
        updateNowPlayingInfo(force: true)
        persistPlaybackState(force: true)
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
                        artworkIdentifier: song.artworkIdentifier,
                        suffix: song.suffix, bitRate: song.bitRate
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
            syncPreloadedNextItem()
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
        if let player,
           let preloaded = preloadedNextItem,
           preloadedNextSongID == queue[nextIndex].id {
            if player.currentItem !== preloaded,
               player.items().contains(preloaded) {
                player.advanceToNextItem()
            }
            if player.currentItem === preloaded {
                adoptPreloadedItem(preloaded, at: nextIndex, autoplay: true)
                return
            }
        }
        self.queueIndex = nextIndex
        loadCurrentSong(queue[nextIndex], autoplay: true)
    }

    private func replayCurrentSong() {
        guard let currentSong else { return }
        if isDemoPlayback {
            accumulatedPlaybackTime = 0
            hasQualifiedCurrentPlay = false
            hasCompletedCurrentPlay = false
            seek(to: 0)
            isPlaying = true
            isBuffering = false
            startDemoProgressTask()
            updateNowPlayingInfo(force: true)
            persistPlaybackState(force: true)
        } else {
            // Reload a fresh AVPlayerItem at 0:00 instead of seeking an ended AVQueuePlayer item;
            // prevents infinite buffering on 1-song queues and FLAC stream seek-offset drift.
            loadCurrentSong(currentSong, autoplay: true)
        }
    }

    private func tearDownPlayer() {
        demoProgressTask?.cancel()
        demoProgressTask = nil
        isDemoPlayback = false
        preloadedNextItem = nil
        preloadedNextSongID = nil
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

    private var commandAvailability: NowPlayingRemoteController.CommandAvailability {
        NowPlayingRemoteController.CommandAvailability(
            canTogglePlayback: canTogglePlayback,
            isPlaying: isPlaying,
            canPlayPrevious: canPlayPrevious,
            canPlayNext: canPlayNext,
            duration: duration,
            repeatMode: repeatMode,
            isShuffleEnabled: isShuffleEnabled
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
                seek: { [weak self] position in self?.seek(to: position) },
                setRepeatMode: { [weak self] mode in self?.setRepeatMode(mode) },
                setShuffleEnabled: { [weak self] enabled in self?.setShuffleEnabled(enabled) }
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
        remoteController.updateNowPlayingInfo(
            song: song,
            elapsed: estimatedProgress(),
            duration: duration,
            isPlaying: isPlaying,
            availability: commandAvailability,
            force: force
        )
    }

    private static func normalizedServerURL(_ value: String) -> String {
        LibraryIdentity.normalizedKey(value)
    }

    isolated deinit {
        restoreTimeoutTask?.cancel()
        audioSessionActivationTask?.cancel()
        demoProgressTask?.cancel()
        tearDownPlayer()
        for observer in audioSessionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}
