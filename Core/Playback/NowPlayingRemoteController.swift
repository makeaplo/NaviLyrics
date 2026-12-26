import Foundation
import MediaPlayer
import UIKit

/// Bridges PlayerStore with iOS lock-screen metadata, artwork loading, and
/// headphone / Control Center remote commands.
@MainActor
final class NowPlayingRemoteController {
    struct CommandHandlers {
        let play: @MainActor () -> Void
        let pause: @MainActor () -> Void
        let togglePlayPause: @MainActor () -> Void
        let previousTrack: @MainActor () -> Void
        let nextTrack: @MainActor () -> Void
        let seek: @MainActor (TimeInterval) -> Void
        let setRepeatMode: @MainActor (RepeatMode) -> Void
        let setShuffleEnabled: @MainActor (Bool) -> Void
        let setFavorite: @MainActor (Bool) -> Void
    }

    struct CommandAvailability {
        let canTogglePlayback: Bool
        let isPlaying: Bool
        let canPlayPrevious: Bool
        let canPlayNext: Bool
        let duration: TimeInterval
        let repeatMode: RepeatMode
        let isShuffleEnabled: Bool
        let canToggleFavorite: Bool
        let isFavorite: Bool
    }

    private var remoteCommandHandlers: [(command: MPRemoteCommand, token: Any)] = []
    private var artworkTask: Task<Void, Never>?
    private var nowPlayingArtwork: MPMediaItemArtwork?
    private var lastReportedProgress: TimeInterval = -.infinity
    private var lastReportedSongID: String?
    private var lastReportedSubtitle: String?

    func configureRemoteCommands(handlers: CommandHandlers) {
        let center = MPRemoteCommandCenter.shared()

        remoteCommandHandlers.append((
            center.playCommand,
            center.playCommand.addTarget { _ in
                Task { @MainActor in handlers.play() }
                return .success
            }
        ))
        remoteCommandHandlers.append((
            center.pauseCommand,
            center.pauseCommand.addTarget { _ in
                Task { @MainActor in handlers.pause() }
                return .success
            }
        ))
        remoteCommandHandlers.append((
            center.togglePlayPauseCommand,
            center.togglePlayPauseCommand.addTarget { _ in
                Task { @MainActor in handlers.togglePlayPause() }
                return .success
            }
        ))
        remoteCommandHandlers.append((
            center.previousTrackCommand,
            center.previousTrackCommand.addTarget { _ in
                Task { @MainActor in handlers.previousTrack() }
                return .success
            }
        ))
        remoteCommandHandlers.append((
            center.nextTrackCommand,
            center.nextTrackCommand.addTarget { _ in
                Task { @MainActor in handlers.nextTrack() }
                return .success
            }
        ))
        remoteCommandHandlers.append((
            center.changePlaybackPositionCommand,
            center.changePlaybackPositionCommand.addTarget { event in
                guard let event = event as? MPChangePlaybackPositionCommandEvent else {
                    return .commandFailed
                }
                let position = event.positionTime
                Task { @MainActor in handlers.seek(position) }
                return .success
            }
        ))
        remoteCommandHandlers.append((
            center.changeRepeatModeCommand,
            center.changeRepeatModeCommand.addTarget { event in
                guard let event = event as? MPChangeRepeatModeCommandEvent else {
                    return .commandFailed
                }
                let mode = RepeatMode(remoteRepeatType: event.repeatType)
                Task { @MainActor in handlers.setRepeatMode(mode) }
                return .success
            }
        ))
        remoteCommandHandlers.append((
            center.changeShuffleModeCommand,
            center.changeShuffleModeCommand.addTarget { event in
                guard let event = event as? MPChangeShuffleModeCommandEvent else {
                    return .commandFailed
                }
                let enabled = event.shuffleType != .off
                Task { @MainActor in handlers.setShuffleEnabled(enabled) }
                return .success
            }
        ))
        center.likeCommand.localizedTitle = "收藏"
        center.likeCommand.localizedShortTitle = "收藏"
        center.dislikeCommand.isEnabled = false
        center.bookmarkCommand.isEnabled = false
        remoteCommandHandlers.append((
            center.likeCommand,
            center.likeCommand.addTarget { event in
                guard let feedbackEvent = event as? MPFeedbackCommandEvent else {
                    return .commandFailed
                }
                let targetFavorite = Self.targetFavoriteState(forIsNegative: feedbackEvent.isNegative)
                Task { @MainActor in handlers.setFavorite(targetFavorite) }
                return .success
            }
        ))
    }

    nonisolated static func targetFavoriteState(forIsNegative isNegative: Bool) -> Bool {
        !isNegative
    }

    func updateAvailability(_ state: CommandAvailability) {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = state.canTogglePlayback && !state.isPlaying
        center.pauseCommand.isEnabled = state.canTogglePlayback && state.isPlaying
        center.togglePlayPauseCommand.isEnabled = state.canTogglePlayback
        center.previousTrackCommand.isEnabled = state.canPlayPrevious
        center.nextTrackCommand.isEnabled = state.canPlayNext
        center.changePlaybackPositionCommand.isEnabled =
            state.canTogglePlayback && state.duration > 0
        center.changeRepeatModeCommand.isEnabled = true
        center.changeRepeatModeCommand.currentRepeatType =
            state.repeatMode.remoteRepeatType
        center.changeShuffleModeCommand.isEnabled = true
        center.changeShuffleModeCommand.currentShuffleType =
            state.isShuffleEnabled ? .items : .off
        center.likeCommand.isEnabled = state.canToggleFavorite
        center.likeCommand.isActive = state.isFavorite
        center.dislikeCommand.isEnabled = false
        center.bookmarkCommand.isEnabled = false
    }

    func prepareArtwork(
        for song: NowPlayingSong,
        shouldLoadRemote: Bool,
        onArtworkLoaded: @escaping @MainActor () -> Void
    ) {
        artworkTask?.cancel()
        artworkTask = nil
        nowPlayingArtwork = song.artworkURL.flatMap {
            ArtworkImageRepository.shared.cachedImage(for: $0)
        }.map(Self.makeMediaArtwork(from:))

        guard shouldLoadRemote,
              nowPlayingArtwork == nil,
              let artworkURL = song.artworkURL else {
            return
        }

        artworkTask = Task { [weak self] in
            guard let image = await ArtworkImageRepository.shared.image(
                for: artworkURL
            ), !Task.isCancelled, let self else {
                return
            }
            self.nowPlayingArtwork = Self.makeMediaArtwork(from: image)
            onArtworkLoaded()
        }
    }

    func updateNowPlayingInfo(
        song: NowPlayingSong,
        elapsed: TimeInterval,
        duration: TimeInterval,
        isPlaying: Bool,
        availability: CommandAvailability,
        lyricSubtitle: String? = nil,
        force: Bool
    ) {
        let effectiveSubtitle = (lyricSubtitle?.isEmpty == false) ? lyricSubtitle! : song.artist
        let subtitleChanged = (lastReportedSongID != song.id) || (lastReportedSubtitle != effectiveSubtitle)

        guard force || subtitleChanged || abs(elapsed - lastReportedProgress) >= 1 else {
            return
        }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: song.title,
            MPMediaItemPropertyArtist: effectiveSubtitle,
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
        lastReportedProgress = elapsed
        lastReportedSongID = song.id
        lastReportedSubtitle = effectiveSubtitle
        updateAvailability(availability)
    }

    func reset(availability: CommandAvailability) {
        artworkTask?.cancel()
        artworkTask = nil
        nowPlayingArtwork = nil
        lastReportedProgress = -.infinity
        lastReportedSongID = nil
        lastReportedSubtitle = nil
        updateAvailability(availability)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }

    private nonisolated static func makeMediaArtwork(
        from image: UIImage
    ) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    isolated deinit {
        artworkTask?.cancel()
        for handler in remoteCommandHandlers {
            handler.command.removeTarget(handler.token)
        }
    }
}
