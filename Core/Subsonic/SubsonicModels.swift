import Foundation

// MARK: - 领域模型

nonisolated struct SubsonicAlbum: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let artist: String
    let coverArt: String?
    let year: Int?
}

nonisolated struct SubsonicPlaylist: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let songCount: Int
    let coverArt: String?
}

nonisolated struct SubsonicArtist: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let albumCount: Int
}

nonisolated struct SubsonicArtistInfo: Sendable, Equatable {
    let biography: String?
    let smallImageURL: URL?
    let mediumImageURL: URL?
    let largeImageURL: URL?

    static let empty = SubsonicArtistInfo(
        biography: nil,
        smallImageURL: nil,
        mediumImageURL: nil,
        largeImageURL: nil
    )

    /// Returns the highest-resolution genuine artist portrait URL from Navidrome,
    /// filtering out blank Last.fm default star placeholders so the UI can cleanly
    /// fall back to an atmospheric album-art hero when no portrait is available.
    var preferredPortraitURL: URL? {
        for candidate in [largeImageURL, mediumImageURL, smallImageURL] {
            if let url = candidate, Self.isUsablePortraitURL(url) {
                return url
            }
        }
        return nil
    }

    static func isUsablePortraitURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return false
        }
        let lower = url.absoluteString.lowercased()
        // Known Last.fm default placeholder star image hash
        if lower.contains("2a96cbd8b46e442fc41c2b86b821562f") {
            return false
        }
        return true
    }

    static func cleanedBiography(_ raw: String?) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        // Strip Last.fm trailing HTML attribution link ("<a href=...>...</a>") and tags
        text = text.replacingOccurrences(
            of: #"<a\b[^>]*>.*?</a>"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        text = text.replacingOccurrences(
            of: #"<[^>]+>"#,
            with: "",
            options: .regularExpression
        )
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

nonisolated struct SubsonicSong: Identifiable, Hashable, Sendable, Codable {
    let id: String
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval
    let suffix: String?      // 文件格式 flac/mp3
    let bitRate: Int?
    let coverArt: String?
    var isStarred: Bool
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
        suffix: String?,
        bitRate: Int?,
        coverArt: String?,
        isStarred: Bool,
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
        self.duration = duration
        self.suffix = suffix
        self.bitRate = bitRate
        self.coverArt = coverArt
        self.isStarred = isStarred
        self.bpm = bpm.flatMap { $0 > 0 ? $0 : nil }
        let trimmedGenre = genre?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.genre = trimmedGenre?.isEmpty == false ? trimmedGenre : nil
        self.year = year.flatMap { $0 > 0 ? $0 : nil }
        self.samplingRate = samplingRate.flatMap { $0 > 0 ? $0 : nil }
        self.bitDepth = bitDepth.flatMap { $0 > 0 ? $0 : nil }
        self.channelCount = channelCount.flatMap { $0 > 0 ? $0 : nil }
    }
}

nonisolated struct SubsonicSearchResults: Sendable {
    let songs: [SubsonicSong]
    let albums: [SubsonicAlbum]
    let artists: [SubsonicArtist]
    let playlists: [SubsonicPlaylist]
    let warningMessage: String?
    let hasMoreSongs: Bool
    let hasMoreAlbums: Bool
    let hasMoreArtists: Bool
    let nextSongOffset: Int
    let nextAlbumOffset: Int
    let nextArtistOffset: Int

    init(
        songs: [SubsonicSong] = [],
        albums: [SubsonicAlbum] = [],
        artists: [SubsonicArtist] = [],
        playlists: [SubsonicPlaylist] = [],
        warningMessage: String? = nil,
        hasMoreSongs: Bool = false,
        hasMoreAlbums: Bool = false,
        hasMoreArtists: Bool = false,
        nextSongOffset: Int = 0,
        nextAlbumOffset: Int = 0,
        nextArtistOffset: Int = 0
    ) {
        self.songs = songs
        self.albums = albums
        self.artists = artists
        self.playlists = playlists
        self.warningMessage = warningMessage
        self.hasMoreSongs = hasMoreSongs
        self.hasMoreAlbums = hasMoreAlbums
        self.hasMoreArtists = hasMoreArtists
        self.nextSongOffset = nextSongOffset
        self.nextAlbumOffset = nextAlbumOffset
        self.nextArtistOffset = nextArtistOffset
    }

    var hasMore: Bool { hasMoreSongs || hasMoreAlbums || hasMoreArtists }

    var isEmpty: Bool {
        songs.isEmpty
            && albums.isEmpty
            && artists.isEmpty
            && playlists.isEmpty
    }
}

nonisolated enum SubsonicLyricsResult: Sendable {
    case structured([SubsonicStructuredLyrics])
    case text(String)
}

// MARK: - 错误类型

nonisolated enum SubsonicError: LocalizedError {
    case invalidURL
    case invalidResponse
    case http(statusCode: Int)
    case api(code: Int?, message: String)
    case decoding(endpoint: String, detail: String)
    case paginationStalled
    case responseTooLarge

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            "服务器地址无效"
        case .invalidResponse:
            "服务器返回了无法识别的响应"
        case let .http(statusCode):
            "服务器请求失败（HTTP \(statusCode)）"
        case let .api(code, message):
            code.map { "\(message)（错误码 \($0)）" } ?? message
        case let .decoding(endpoint, detail):
            "\(endpoint) 响应格式不兼容：\(detail)"
        case .paginationStalled:
            "服务器返回了重复分页，请刷新重试"
        case .responseTooLarge:
            "服务器响应过大，已停止处理以保护设备内存"
        }
    }
}

// MARK: - 响应结构

nonisolated struct SubsonicResponseEnvelope: Decodable, Sendable {
    let response: SubsonicResponse

    private enum CodingKeys: String, CodingKey {
        case response = "subsonic-response"
    }
}

nonisolated struct SubsonicResponse: Decodable, Sendable {
    let status: String
    let version: String?
    let albumList2: AlbumList2?
    let album: AlbumDetail?
    let artists: Artists?
    let artist: ArtistDetail?
    let artistInfo2: ArtistInfo2?
    let playlists: Playlists?
    let playlist: PlaylistDetail?
    let searchResult3: SearchResult3?
    let starred2: Starred2?
    let lyrics: LyricWrapper?
    let lyricsList: LyricsList?
    let openSubsonicExtensions: [OpenSubsonicExtension]?
    let error: SubsonicAPIError?
}

nonisolated struct OpenSubsonicExtension: Decodable, Sendable {
    let name: String
    let versions: [Int]?
}

nonisolated struct SubsonicAPIError: Decodable, Sendable {
    let code: Int?
    let message: String?
}

nonisolated struct AlbumList2: Decodable, Sendable {
    let album: [AlbumEntry]?
}

nonisolated struct AlbumEntry: Decodable, Sendable {
    let id: String
    let title: String?
    let name: String?
    let artist: String?
    let coverArt: String?
    let year: Int?
}

nonisolated struct AlbumDetail: Decodable, Sendable {
    let song: [SongEntry]?
}

nonisolated struct ArtistDetail: Decodable, Sendable {
    let album: [AlbumEntry]?
}

nonisolated struct ArtistInfo2: Decodable, Sendable {
    let biography: String?
    let smallImageUrl: String?
    let mediumImageUrl: String?
    let largeImageUrl: String?
}

nonisolated struct Artists: Decodable, Sendable {
    let index: [ArtistIndex]?
}

nonisolated struct ArtistIndex: Decodable, Sendable {
    let name: String
    let artist: [ArtistEntry]?
}

nonisolated struct Playlists: Decodable, Sendable {
    let playlist: [PlaylistEntry]?
}

nonisolated struct PlaylistEntry: Decodable, Sendable {
    let id: String
    let name: String
    let songCount: Int?
    let coverArt: String?
}

nonisolated struct PlaylistDetail: Decodable, Sendable {
    let entry: [SongEntry]?
}

nonisolated struct SearchResult3: Decodable, Sendable {
    let song: [SongEntry]?
    let album: [AlbumEntry]?
    let artist: [ArtistEntry]?
}

nonisolated struct ArtistEntry: Decodable, Sendable {
    let id: String
    let name: String
    let albumCount: Int?
}

nonisolated struct Starred2: Decodable, Sendable {
    let song: [SongEntry]?
}

nonisolated struct SongEntry: Decodable, Sendable {
    let id: String
    let title: String
    let artist: String?
    let album: String?
    let duration: Int?
    let suffix: String?
    let bitRate: Int?
    let coverArt: String?
    let starred: String?
    let bpm: Int?
    let genre: String?
    let year: Int?
    let samplingRate: Int?
    let bitDepth: Int?
    let channelCount: Int?
}

nonisolated struct LyricWrapper: Decodable, Sendable {
    let value: String?
}

nonisolated struct LyricsList: Decodable, Sendable {
    let structuredLyrics: [SubsonicStructuredLyrics]?
}

nonisolated struct SubsonicStructuredLyrics: Codable, Sendable {
    let displayArtist: String?
    let displayTitle: String?
    let lang: String?
    let kind: String?
    let synced: Bool?
    let line: [SubsonicStructuredLyricLine]?
    let cueLine: [SubsonicStructuredCueLine]?
}

nonisolated struct SubsonicStructuredLyricLine: Codable, Sendable {
    let start: Int?
    let value: String
}

nonisolated struct SubsonicStructuredCueLine: Codable, Sendable {
    let start: Int
    let end: Int?
    let value: String
    let cue: [SubsonicStructuredCue]?
}

nonisolated struct SubsonicStructuredCue: Codable, Sendable {
    let start: Int
    let end: Int
    let value: String
}
