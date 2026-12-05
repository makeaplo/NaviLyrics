import AVFoundation
import Foundation

/// Serializes AVAudioSession category and activation calls off the main thread
/// so playback transitions do not block UI rendering.
final class AudioSessionCoordinator: Sendable {
    static let shared = AudioSessionCoordinator()

    private let queue = DispatchQueue(
        label: "com.makeapp.NaviLyrics.audio-session",
        qos: .userInitiated
    )

    func preparePlaybackCategory() {
        queue.async {
            try? AVAudioSession.sharedInstance().setCategory(
                .playback,
                mode: .default
            )
        }
    }

    func activatePlayback() async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let session = AVAudioSession.sharedInstance()
                do {
                    try session.setCategory(.playback, mode: .default)
                    try session.setActive(true)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func deactivatePlayback() {
        queue.async {
            try? AVAudioSession.sharedInstance().setActive(
                false,
                options: .notifyOthersOnDeactivation
            )
        }
    }
}
