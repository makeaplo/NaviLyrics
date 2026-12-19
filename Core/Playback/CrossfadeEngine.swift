import AVFoundation
import Foundation

/// Configurable crossfade duration choices (Apple Music / Spotify style).
nonisolated enum CrossfadeOption: Int, CaseIterable, Identifiable, Sendable {
    case off = 0
    case twoSeconds = 2
    case fourSeconds = 4
    case sixSeconds = 6
    case eightSeconds = 8
    case twelveSeconds = 12

    var id: Int { rawValue }

    var seconds: TimeInterval {
        TimeInterval(rawValue)
    }

    var title: String {
        switch self {
        case .off: "关闭"
        case .twoSeconds: "2 秒"
        case .fourSeconds: "4 秒（推荐）"
        case .sixSeconds: "6 秒"
        case .eightSeconds: "8 秒"
        case .twelveSeconds: "12 秒"
        }
    }

    var shortSummary: String {
        switch self {
        case .off: "关闭"
        default: "\(rawValue) 秒渐入渐出"
        }
    }
}

/// Pure mathematical & policy helpers for Equal-Power Crossfade (fully unit-testable).
nonisolated enum CrossfadePolicy {
    /// Equal-power cosine/sine crossfade volumes for normalized progress `p` in `0...1`.
    /// Satisfies `outgoing^2 + incoming^2 == 1` across the entire fade so loudness never dips.
    static func equalPowerVolumes(progress: Double) -> (outgoing: Float, incoming: Float) {
        let clamped = min(max(progress, 0), 1)
        let angle = clamped * (.pi / 2.0)
        return (
            outgoing: Float(cos(angle)),
            incoming: Float(sin(angle))
        )
    }

    /// Determines the effective crossfade duration for transitioning from `current` to `next`.
    /// Returns `0` when crossfade should be skipped (e.g., disabled, repeat-one, sleep timer
    /// end-of-track, very short tracks, or consecutive tracks in the same album when protected).
    static func effectiveDuration(
        option: CrossfadeOption,
        current: NowPlayingSong,
        next: NowPlayingSong?,
        repeatMode: RepeatMode,
        isSleepTimerEndOfTrack: Bool,
        skipSameAlbum: Bool
    ) -> TimeInterval {
        let configured = option.seconds
        guard configured > 0 else { return 0 }
        guard repeatMode != .one, !isSleepTimerEndOfTrack else { return 0 }
        guard let next, next.id != current.id else { return 0 }
        guard current.streamURL.scheme != "navi-demo",
              next.streamURL.scheme != "navi-demo" else {
            return 0
        }
        // Skip short skits/interludes where crossfading would swallow half the track.
        let minTrackLength = max(configured * 2.2, 14)
        guard current.duration >= minTrackLength else { return 0 }
        if next.duration > 0, next.duration < minTrackLength {
            return 0
        }
        if skipSameAlbum,
           !current.album.isEmpty,
           current.album.caseInsensitiveCompare(next.album) == .orderedSame,
           current.artist.caseInsensitiveCompare(next.artist) == .orderedSame {
            return 0
        }
        return configured
    }
}

/// Manages smooth 30Hz equal-power volume ramps between an outgoing `AVQueuePlayer`
/// deck and the newly active incoming `AVQueuePlayer` deck.
@MainActor
final class CrossfadeDeckController {
    private var outgoingPlayer: AVQueuePlayer?
    private var fadeTask: Task<Void, Never>?

    var isCrossfading: Bool {
        fadeTask != nil && outgoingPlayer != nil
    }

    private var incomingPlayer: AVQueuePlayer?
    private var transitionID: String?
    private var endObserver: NSObjectProtocol?

    /// Retire the outgoing item permanently at the first end/stop/discontinuity.
    /// Never seek, restart or restore the volume of a retired item.
    func startCrossfade(
        outgoing: AVQueuePlayer,
        incoming: AVQueuePlayer,
        duration: TimeInterval,
        transitionID: String? = nil
    ) {
        cancelAll()
        guard outgoing !== incoming else { return }
        self.transitionID = transitionID
        outgoingPlayer = outgoing
        incomingPlayer = incoming
        outgoing.actionAtItemEnd = .pause
        guard let item = outgoing.currentItem,
              outgoing.timeControlStatus == .playing, outgoing.rate > 0 else {
            retire(reason: "alreadyStopped")
            return
        }
        let startTime = item.currentTime().seconds
        guard startTime.isFinite, duration.isFinite, duration > 0 else {
            retire(reason: "invalidTime")
            return
        }
        let remaining = item.duration.seconds - startTime
        let window = remaining.isFinite ? min(remaining, duration) : duration
        guard window > 0 else {
            retire(reason: "alreadyEnded")
            return
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor [weak self, weak item] in
                guard let self, let item, self.outgoingPlayer?.currentItem === item else { return }
                self.retire(reason: "ended")
            }
        }
        let clock = ContinuousClock()
        let start = clock.now
        let before = outgoing.volume
        incoming.volume = 0
        fadeTask = Task { @MainActor [weak self, weak outgoing, weak incoming, weak item] in
            var highWater = startTime
            var lastProgress = start
            while !Task.isCancelled {
                guard let self, let outgoing, let incoming,
                      self.outgoingPlayer === outgoing else { return }
                guard let item, outgoing.currentItem === item, item.status == .readyToPlay,
                      outgoing.timeControlStatus == .playing, outgoing.rate > 0 else {
                    self.retire(reason: "endedOrStopped")
                    return
                }
                let now = clock.now
                let position = item.currentTime().seconds
                guard position.isFinite, position >= highWater - 0.05 else {
                    self.retire(reason: "backwardJump")
                    return
                }
                if position > highWater {
                    highWater = position
                    lastProgress = now
                }
                guard lastProgress.duration(to: now) < .milliseconds(250) else {
                    self.retire(reason: "stalled")
                    return
                }
                let elapsed = start.duration(to: now).components
                let wall = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                let progress = max(wall, highWater - startTime) / window
                guard progress < 1 else {
                    self.retire(reason: "complete")
                    return
                }
                let levels = CrossfadePolicy.equalPowerVolumes(progress: progress)
                outgoing.volume = min(outgoing.volume, before * levels.outgoing)
                incoming.volume = levels.incoming
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }

    private func retire(reason: String) {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        fadeTask?.cancel()
        fadeTask = nil
        let finalTime = outgoingPlayer?.currentItem?.currentTime().seconds
        outgoingPlayer?.isMuted = true
        outgoingPlayer?.volume = 0
        outgoingPlayer?.pause()
        outgoingPlayer?.removeAllItems()
        outgoingPlayer = nil
        incomingPlayer?.volume = 1
        incomingPlayer = nil
        if let transitionID {
            PlaybackDiagnosticsLog.shared.record(
                category: "Crossfade", event: "finish",
                fields: ["transitionID": transitionID, "reason": reason,
                         "outgoingTime": finalTime.map(PlaybackDiagnosticsLog.fmtSeconds) ?? "none"]
            )
            self.transitionID = nil
        }
    }


    /// Short micro-fade (`~0.22s`) when manually skipping tracks so audio never pops/clicks.
    func startManualSkipMicroFade(
        outgoing: AVQueuePlayer,
        incoming: AVQueuePlayer
    ) {
        startCrossfade(outgoing: outgoing, incoming: incoming, duration: 0.22)
    }

    func cancelAll(restoreVolumeOn activePlayer: AVQueuePlayer? = nil) {
        retire(reason: "cancelled")
        activePlayer?.volume = 1
    }
}
