import Foundation
import MediaPlayer

// MARK: - 播放状态模型（对应 MeloX PlayerStore 的歌词渲染所需接口）

nonisolated struct AudioQualityBadge: Equatable, Hashable, Sendable {
    let label: String
    let isLossless: Bool
    let detail: String?

    init(label: String, isLossless: Bool, detail: String? = nil) {
        self.label = label
        self.isLossless = isLossless
        self.detail = detail
    }
}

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
    let suffix: String?
    let bitRate: Int?
    let bpm: Int?
    let genre: String?
    let year: Int?
    let samplingRate: Int?
    let bitDepth: Int?
    let channelCount: Int?

    init(
        id: String,
        title: String,
        artist: String,
        album: String,
        duration: TimeInterval,
        streamURL: URL,
        artworkURL: URL?,
        artworkIdentifier: String? = nil,
        suffix: String? = nil,
        bitRate: Int? = nil,
        bpm: Int? = nil,
        genre: String? = nil,
        year: Int? = nil,
        samplingRate: Int? = nil,
        bitDepth: Int? = nil,
        channelCount: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration.isFinite ? max(duration, 0) : 0
        self.streamURL = streamURL
        self.artworkURL = artworkURL
        self.artworkIdentifier = artworkIdentifier
        let trimmedSuffix = suffix?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.suffix = trimmedSuffix?.isEmpty == false ? trimmedSuffix : nil
        self.bitRate = bitRate.flatMap { $0 > 0 ? $0 : nil }
        self.bpm = bpm.flatMap { $0 > 0 ? $0 : nil }
        let trimmedGenre = genre?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.genre = trimmedGenre?.isEmpty == false ? trimmedGenre : nil
        self.year = year.flatMap { $0 > 0 ? $0 : nil }
        self.samplingRate = samplingRate.flatMap { $0 > 0 ? $0 : nil }
        self.bitDepth = bitDepth.flatMap { $0 > 0 ? $0 : nil }
        self.channelCount = channelCount.flatMap { $0 > 0 ? $0 : nil }
    }

    // 兼容 MeloX 歌词分享代码的命名
    var name: String { title }
    var artistText: String { artist }

    var audioQualityBadge: AudioQualityBadge? {
        guard let suffix else {
            if let bitRate {
                return AudioQualityBadge(label: "\(bitRate) kbps", isLossless: false)
            }
            return nil
        }
        let upper = suffix.uppercased()
        let losslessFormats: Set<String> = ["FLAC", "ALAC", "WAV", "AIFF", "AIF", "APE", "DSF", "DFF", "WV"]
        let isLossless = losslessFormats.contains(upper)
        let prefix = isLossless ? "无损 · \(upper)" : upper
        if let bitRate {
            return AudioQualityBadge(label: "\(prefix) · \(bitRate) kbps", isLossless: isLossless)
        }
        return AudioQualityBadge(label: prefix, isLossless: isLossless)
    }

    func asSubsonicSong(isStarred: Bool = false) -> SubsonicSong {
        SubsonicSong(
            id: id,
            title: title,
            artist: artist,
            album: album,
            duration: duration,
            suffix: suffix,
            bitRate: bitRate,
            coverArt: artworkIdentifier,
            isStarred: isStarred,
            bpm: bpm,
            genre: genre,
            year: year,
            samplingRate: samplingRate,
            bitDepth: bitDepth,
            channelCount: channelCount
        )
    }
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
