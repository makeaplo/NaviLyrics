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
        default: "\(rawValue)s 羽化"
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

    /// Runs an equal-power crossfade from `outgoing` (`1 -> 0`) into `incoming` (`0 -> 1`)
    /// over `duration` seconds. Automatically tears down `outgoing` when finished.
    func startCrossfade(
        outgoing: AVQueuePlayer,
        incoming: AVQueuePlayer,
        duration: TimeInterval
    ) {
        cancelAll()
        let safeDuration = max(duration, 0.15)
        outgoingPlayer = outgoing
        incoming.volume = 0

        let steps = max(Int((safeDuration * 30).rounded()), 6)
        let stepInterval = safeDuration / Double(steps)

        fadeTask = Task { @MainActor [weak self, weak outgoing, weak incoming] in
            let start = Date()
            while !Task.isCancelled {
                let elapsed = Date().timeIntervalSince(start)
                let progress = min(max(elapsed / safeDuration, 0), 1)
                let volumes = CrossfadePolicy.equalPowerVolumes(progress: progress)
                outgoing?.volume = volumes.outgoing
                incoming?.volume = volumes.incoming
                if progress >= 1 {
                    break
                }
                try? await Task.sleep(for: .seconds(stepInterval))
            }
            guard !Task.isCancelled else { return }
            outgoing?.pause()
            outgoing?.removeAllItems()
            incoming?.volume = 1
            self?.outgoingPlayer = nil
            self?.fadeTask = nil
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
        fadeTask?.cancel()
        fadeTask = nil
        outgoingPlayer?.pause()
        outgoingPlayer?.removeAllItems()
        outgoingPlayer = nil
        activePlayer?.volume = 1
    }
}
