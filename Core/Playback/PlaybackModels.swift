import Foundation
import MediaPlayer

// MARK: - 播放状态模型（对应 MeloX PlayerStore 的歌词渲染所需接口）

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
