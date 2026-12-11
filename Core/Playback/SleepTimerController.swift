import Foundation
import Observation

/// Manages playback sleep timers (fixed countdowns or stop-at-end-of-current-track).
@MainActor
@Observable
final class SleepTimerController {
    enum Mode: Equatable {
        case off
        case countdown(targetDate: Date)
        case endOfCurrentTrack
    }

    enum Preset: String, CaseIterable, Identifiable {
        case minutes15
        case minutes30
        case minutes60
        case endOfCurrentTrack

        var id: String { rawValue }

        var title: String {
            switch self {
            case .minutes15: "15 分钟后停止"
            case .minutes30: "30 分钟后停止"
            case .minutes60: "60 分钟后停止"
            case .endOfCurrentTrack: "当前歌曲结束后停止"
            }
        }

        var durationSeconds: TimeInterval? {
            switch self {
            case .minutes15: 15 * 60
            case .minutes30: 30 * 60
            case .minutes60: 60 * 60
            case .endOfCurrentTrack: nil
            }
        }
    }

    private(set) var mode: Mode = .off
    private(set) var remainingSeconds: TimeInterval = 0
    @ObservationIgnored var onTimerExpired: (() -> Void)?
    @ObservationIgnored private var tickTask: Task<Void, Never>?

    var isActive: Bool {
        mode != .off
    }

    var isEndOfCurrentTrack: Bool {
        mode == .endOfCurrentTrack
    }

    var badgeText: String? {
        switch mode {
        case .off:
            return nil
        case .endOfCurrentTrack:
            return "本曲播完停止"
        case .countdown:
            let total = max(Int(ceil(remainingSeconds)), 0)
            let minutes = total / 60
            let seconds = total % 60
            return String(format: "%d:%02d", minutes, seconds)
        }
    }

    func start(preset: Preset, now: Date = Date()) {
        switch preset {
        case .endOfCurrentTrack:
            tickTask?.cancel()
            tickTask = nil
            mode = .endOfCurrentTrack
            remainingSeconds = 0
        case .minutes15, .minutes30, .minutes60:
            guard let duration = preset.durationSeconds else { return }
            startCountdown(seconds: duration, now: now)
        }
    }

    func startCountdown(seconds: TimeInterval, now: Date = Date()) {
        guard seconds > 0 else {
            cancel()
            return
        }
        let target = now.addingTimeInterval(seconds)
        mode = .countdown(targetDate: target)
        remainingSeconds = seconds
        startTickLoop()
    }

    func cancel() {
        tickTask?.cancel()
        tickTask = nil
        mode = .off
        remainingSeconds = 0
    }

    /// Evaluates countdown against a supplied reference date (useful for deterministic testing).
    @discardableResult
    func evaluate(at now: Date = Date()) -> Bool {
        guard case let .countdown(targetDate) = mode else {
            return false
        }
        let remaining = targetDate.timeIntervalSince(now)
        if remaining <= 0 {
            cancel()
            onTimerExpired?()
            return true
        }
        remainingSeconds = remaining
        return false
    }

    /// Called by `PlayerStore` when the active track finishes playing.
    /// Returns `true` if playback should pause immediately instead of advancing.
    func consumeEndOfTrackStopIfNeeded() -> Bool {
        guard mode == .endOfCurrentTrack else { return false }
        cancel()
        return true
    }

    private func startTickLoop() {
        tickTask?.cancel()
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
                guard let self else { return }
                if self.evaluate(at: Date()) || !self.isActive {
                    return
                }
            }
        }
    }
}
