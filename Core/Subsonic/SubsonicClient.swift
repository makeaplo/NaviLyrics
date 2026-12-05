import Foundation

// MARK: - 模型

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

// MARK: - 本地演示数据

/// A small in-process library used by the hidden development entry point.
/// It never touches the real Navidrome account or network.
@MainActor
private final class DemoClientState {
    let albums: [SubsonicAlbum]
    let artists: [SubsonicArtist]
    var songsByAlbum: [String: [SubsonicSong]]
    var playlists: [SubsonicPlaylist]
    var playlistSongs: [String: [SubsonicSong]]
    var favorites: [SubsonicSong]

    init() {
        let firstAlbum = SubsonicAlbum(
            id: "demo-album-midnight",
            title: "Midnight Signals",
            artist: "NaviLyrics Studio",
            coverArt: "demo-cover-midnight",
            year: 2024
        )
        let secondAlbum = SubsonicAlbum(
            id: "demo-album-afterglow",
            title: "Afterglow Letters",
            artist: "NaviLyrics Studio",
            coverArt: "demo-cover-afterglow",
            year: 2023
        )

        let midnightSongs = [
            SubsonicSong(
                id: "demo-song-first-light",
                title: "First Light",
                artist: firstAlbum.artist,
                album: firstAlbum.title,
                duration: 214,
                suffix: "aac",
                bitRate: 256,
                coverArt: firstAlbum.coverArt,
                isStarred: true
            ),
            SubsonicSong(
                id: "demo-song-city-rain",
                title: "City Rain",
                artist: firstAlbum.artist,
                album: firstAlbum.title,
                duration: 187,
                suffix: "flac",
                bitRate: 960,
                coverArt: firstAlbum.coverArt,
                isStarred: false
            ),
            SubsonicSong(
                id: "demo-song-slow-orbit",
                title: "Slow Orbit",
                artist: firstAlbum.artist,
                album: firstAlbum.title,
                duration: 246,
                suffix: "mp3",
                bitRate: 320,
                coverArt: firstAlbum.coverArt,
                isStarred: true
            ),
        ]
        let afterglowSongs = [
            SubsonicSong(
                id: "demo-song-paper-moon",
                title: "Paper Moon",
                artist: secondAlbum.artist,
                album: secondAlbum.title,
                duration: 201,
                suffix: "flac",
                bitRate: 960,
                coverArt: secondAlbum.coverArt,
                isStarred: false
            ),
            SubsonicSong(
                id: "demo-song-soft-static",
                title: "Soft Static",
                artist: secondAlbum.artist,
                album: secondAlbum.title,
                duration: 173,
                suffix: "aac",
                bitRate: 256,
                coverArt: secondAlbum.coverArt,
                isStarred: false
            ),
            SubsonicSong(
                id: "demo-song-homeward",
                title: "Homeward",
                artist: secondAlbum.artist,
                album: secondAlbum.title,
                duration: 229,
                suffix: "mp3",
                bitRate: 320,
                coverArt: secondAlbum.coverArt,
                isStarred: true
            ),
        ]

        albums = [firstAlbum, secondAlbum]
        artists = [
            SubsonicArtist(
                id: "demo-artist-studio",
                name: "NaviLyrics Studio",
                albumCount: albums.count
            )
        ]
        songsByAlbum = [
            firstAlbum.id: midnightSongs,
            secondAlbum.id: afterglowSongs,
        ]

        let playlistID = "demo-playlist-late-night"
        playlists = [
            SubsonicPlaylist(
                id: playlistID,
                name: "深夜漫游",
                songCount: 3,
                coverArt: firstAlbum.coverArt
            )
        ]
        playlistSongs = [
            playlistID: [
                midnightSongs[0],
                afterglowSongs[0],
                afterglowSongs[2],
            ]
        ]
        favorites = [midnightSongs[0], midnightSongs[2], afterglowSongs[2]]
    }

    var allSongs: [SubsonicSong] {
        albums.flatMap { songsByAlbum[$0.id] ?? [] }
    }

    func song(withID id: String) -> SubsonicSong? {
        allSongs.first { $0.id == id }
    }

    func updateFavorite(songID: String, isFavorite: Bool) {
        guard let original = song(withID: songID) else { return }
        var updated = original
        updated.isStarred = isFavorite
        favorites.removeAll { $0.id == songID }
        if isFavorite {
            favorites.insert(updated, at: 0)
        }

        for albumID in Array(songsByAlbum.keys) {
            songsByAlbum[albumID] = songsByAlbum[albumID]?.map { song in
                guard song.id == songID else { return song }
                var song = song
                song.isStarred = isFavorite
                return song
            }
        }
        for playlistID in Array(playlistSongs.keys) {
            playlistSongs[playlistID] = playlistSongs[playlistID]?.map {
                song in
                guard song.id == songID else { return song }
                var song = song
                song.isStarred = isFavorite
                return song
            }
        }
    }

    func refreshPlaylist(_ playlistID: String) {
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else {
            return
        }
        let playlist = playlists[index]
        playlists[index] = SubsonicPlaylist(
            id: playlist.id,
            name: playlist.name,
            songCount: playlistSongs[playlistID]?.count ?? 0,
            coverArt: playlist.coverArt
        )
    }
}

// MARK: - 客户端

/// Navidrome 实现了标准 Subsonic API（v1.16+），使用 REST + 密码盐加密认证。
@MainActor
struct SubsonicClient: Sendable {
    let connectionID = UUID()
    private static let maximumResponseSize = 20 * 1_024 * 1_024
    let baseURL: URL
    let username: String
    let password: String

    private let authenticationSalt: String
    private let authenticationToken: String
    private let clientName = "navilyrics"
    private let apiVersion = "1.16.1"
    private let demoState: DemoClientState?
    private let transport: any SubsonicTransport

    init(
        baseURL: URL, username: String, password: String,
        transport: any SubsonicTransport = URLSessionSubsonicTransport()
    ) {
        self.transport = transport
        let salt = String(
            UUID().uuidString
                .replacingOccurrences(of: "-", with: "")
                .prefix(12)
        )
        self.baseURL = baseURL
        self.username = username
        self.password = password
        authenticationSalt = salt
        authenticationToken = (password + salt).md5
        demoState = nil
    }

    @MainActor
    private init(demoState: DemoClientState) {
        baseURL = URL(string: "navi-demo://local-library")!
        username = "演示用户"
        password = ""
        authenticationSalt = ""
        authenticationToken = ""
        self.demoState = demoState
        transport = URLSessionSubsonicTransport()
    }

    @MainActor
    static func demo() -> SubsonicClient {
        SubsonicClient(demoState: DemoClientState())
    }

    @MainActor
    var isDemoMode: Bool {
        demoState != nil
    }

    @MainActor
    func demoPreviewSongs() -> [SubsonicSong] {
        demoState?.allSongs ?? []
    }

    func demoAlbums() -> [SubsonicAlbum] {
        demoState?.albums ?? []
    }

    func makeNowPlayingSong(from song: SubsonicSong) -> NowPlayingSong {
        NowPlayingSong(
            id: song.id,
            title: song.title,
            artist: song.artist,
            album: song.album,
            duration: song.duration,
            streamURL: streamURL(songID: song.id),
            artworkURL: coverURL(coverArt: song.coverArt, size: 900),
            artworkIdentifier: song.coverArt
        )
    }

    // MARK: 认证

    func ping() async throws -> Bool {
        if demoState != nil { return true }
        let resp: SubsonicResponse = try await request("ping", params: [:])
        return resp.status == "ok"
    }

    // MARK: 音乐库

    /// 专辑列表（newest / random / alphabetical / recent / frequent / highest）
    func albumList(type: String = "newest", size: Int = 200, offset: Int = 0) async throws -> [SubsonicAlbum] {
        if let demoState { return Array(demoState.albums.dropFirst(max(offset, 0)).prefix(max(size, 0))) }
        let resp: SubsonicResponse = try await request(
            "getAlbumList2",
            params: ["type": type, "size": "\(min(max(size, 1), 500))", "offset": "\(max(offset, 0))"]
        )
        let albums = resp.albumList2?.album ?? []
        return albums.map { a in
            SubsonicAlbum(
                id: a.id,
                title: a.title ?? a.name ?? "未命名专辑",
                artist: a.artist ?? "",
                coverArt: a.coverArt, year: a.year
            )
        }
    }

    /// Publish only a complete snapshot; callers retain their previous library on failure.
    func allAlbums(
        pageSize: Int = 300,
        onProgress: @MainActor (Int) -> Void = { _ in }
    ) async throws -> [SubsonicAlbum] {
        let size = min(max(pageSize, 1), 500)
        var albums: [SubsonicAlbum] = []
        var seen: Set<String> = []
        var offset = 0
        while true {
            try Task.checkCancellation()
            let page = try await albumList(size: size, offset: offset)
            try Task.checkCancellation()
            if page.isEmpty { return albums }
            let additions = page.filter { seen.insert($0.id).inserted }
            guard !additions.isEmpty else { throw SubsonicError.paginationStalled }
            albums.append(contentsOf: additions)
            onProgress(albums.count)
            if page.count < size { return albums }
            offset += page.count
        }
    }

    /// 艺人目录，按 Navidrome 返回的首字母索引展开。
    func artists() async throws -> [SubsonicArtist] {
        if let demoState { return demoState.artists }
        let resp: SubsonicResponse = try await request(
            "getArtists",
            params: [:]
        )
        return resp.artists?.index?.flatMap { index in
            (index.artist ?? []).map { artist in
                SubsonicArtist(
                    id: artist.id,
                    name: artist.name,
                    albumCount: max(artist.albumCount ?? 0, 0)
                )
            }
        } ?? []
    }

    /// 播放列表目录。
    func playlists() async throws -> [SubsonicPlaylist] {
        if let demoState { return demoState.playlists }
        let resp: SubsonicResponse = try await request(
            "getPlaylists",
            params: [:]
        )
        return (resp.playlists?.playlist ?? []).map { playlist in
            SubsonicPlaylist(
                id: playlist.id,
                name: playlist.name,
                songCount: max(playlist.songCount ?? 0, 0),
                coverArt: playlist.coverArt
            )
        }
    }

    /// 播放列表内歌曲。
    func songs(inPlaylist playlistID: String) async throws -> [SubsonicSong] {
        if let demoState { return demoState.playlistSongs[playlistID] ?? [] }
        let resp: SubsonicResponse = try await request(
            "getPlaylist",
            params: ["id": playlistID]
        )
        return (resp.playlist?.entry ?? []).map(makeSong(from:))
    }

    /// 创建播放列表，可选地一次加入歌曲。
    func createPlaylist(
        name: String,
        songIDs: [String] = []
    ) async throws {
        if let demoState {
            let id = "demo-playlist-\(UUID().uuidString)"
            let songs = songIDs.compactMap { demoState.song(withID: $0) }
            demoState.playlists.insert(
                SubsonicPlaylist(
                    id: id,
                    name: name,
                    songCount: songs.count,
                    coverArt: songs.first?.coverArt
                ),
                at: 0
            )
            demoState.playlistSongs[id] = songs
            return
        }
        let songItems = songIDs.map {
            URLQueryItem(name: "songId", value: $0)
        }
        _ = try await request(
            "createPlaylist",
            params: ["name": name],
            additionalItems: songItems
        )
    }

    /// 修改播放列表名称，或加入、移除其中的歌曲。
    func updatePlaylist(
        id: String,
        name: String? = nil,
        songIDsToAdd: [String] = [],
        songIndicesToRemove: [Int] = []
    ) async throws {
        if let demoState {
            guard let index = demoState.playlists.firstIndex(
                where: { $0.id == id }
            ) else { return }
            if let name {
                let playlist = demoState.playlists[index]
                demoState.playlists[index] = SubsonicPlaylist(
                    id: playlist.id,
                    name: name,
                    songCount: playlist.songCount,
                    coverArt: playlist.coverArt
                )
            }
            var songs = demoState.playlistSongs[id] ?? []
            for songIndex in songIndicesToRemove.sorted(by: >)
                where songs.indices.contains(songIndex) {
                songs.remove(at: songIndex)
            }
            for songID in songIDsToAdd {
                if let song = demoState.song(withID: songID),
                   !songs.contains(where: { $0.id == songID }) {
                    songs.append(song)
                }
            }
            demoState.playlistSongs[id] = songs
            demoState.refreshPlaylist(id)
            return
        }
        var params = ["playlistId": id]
        if let name {
            params["name"] = name
        }
        let addItems = songIDsToAdd.map {
            URLQueryItem(name: "songIdToAdd", value: $0)
        }
        let removeItems = songIndicesToRemove.map {
            URLQueryItem(name: "songIndexToRemove", value: "\($0)")
        }
        _ = try await request(
            "updatePlaylist",
            params: params,
            additionalItems: addItems + removeItems
        )
    }

    /// 使用 OpenSubsonic / Subsonic 的 `createPlaylist(playlistId:songId:)` 原子更新歌单曲目顺序。
    /// 当曲目较多且服务端声明支持 `formPost` 扩展（或 GET 返回 HTTP 414）时，自动改用表单 POST。
    func reorderPlaylist(
        id: String,
        name: String,
        songIDs: [String]
    ) async throws {
        if let demoState {
            guard demoState.playlists.contains(where: { $0.id == id }) else { return }
            let currentSongs = demoState.playlistSongs[id] ?? []
            var lookup: [String: SubsonicSong] = [:]
            for song in demoState.allSongs {
                lookup[song.id] = song
            }
            for song in currentSongs {
                lookup[song.id] = song
            }
            demoState.playlistSongs[id] = songIDs.compactMap { lookup[$0] }
            demoState.refreshPlaylist(id)
            return
        }
        let params = [
            "playlistId": id,
            "name": name,
        ]
        let songItems = songIDs.map {
            URLQueryItem(name: "songId", value: $0)
        }
        let useFormPost: Bool
        if songIDs.count > 50 {
            useFormPost = await supportsFormPost()
        } else {
            useFormPost = false
        }
        do {
            _ = try await request(
                "createPlaylist",
                params: params,
                additionalItems: songItems,
                useFormPost: useFormPost
            )
        } catch SubsonicError.http(statusCode: 414) where !useFormPost {
            _ = try await request(
                "createPlaylist",
                params: params,
                additionalItems: songItems,
                useFormPost: true
            )
        }
    }

    /// 探测服务端是否声明支持 OpenSubsonic `formPost` 扩展。
    func supportsFormPost() async -> Bool {
        if demoState != nil { return true }
        do {
            let resp = try await request("getOpenSubsonicExtensions", params: [:])
            return resp.openSubsonicExtensions?.contains {
                $0.name.caseInsensitiveCompare("formPost") == .orderedSame
            } ?? false
        } catch {
            return false
        }
    }

    /// 删除播放列表。
    func deletePlaylist(id: String) async throws {
        if let demoState {
            demoState.playlists.removeAll { $0.id == id }
            demoState.playlistSongs.removeValue(forKey: id)
            return
        }
        _ = try await request("deletePlaylist", params: ["id": id])
    }

    /// 专辑内歌曲
    func songs(inAlbum albumID: String) async throws -> [SubsonicSong] {
        if let demoState { return demoState.songsByAlbum[albumID] ?? [] }
        let resp: SubsonicResponse = try await request(
            "getAlbum",
            params: ["id": albumID]
        )
        let songs = resp.album?.song ?? []
        return songs.map(makeSong(from:))
    }

    /// 优先通过 OpenSubsonic / Navidrome 的 `search3(query: "")` 批量分页拉取全库歌曲，
    /// 将 N+1 专辑请求压缩为 O(歌曲总数 / pageSize) 次请求。
    /// 若服务端不支持空查询或首屏返回空，返回 `nil` 供调用方回退到按专辑聚合。
    func bulkLibrarySongs(
        pageSize: Int = 500,
        onProgress: @MainActor (Int) -> Void = { _ in }
    ) async throws -> [SubsonicSong]? {
        if let demoState { return demoState.allSongs }
        let safePageSize = min(max(pageSize, 1), 500)
        var songs: [SubsonicSong] = []
        var seenIDs: Set<String> = []
        var offset = 0

        while true {
            try Task.checkCancellation()
            let resp: SubsonicResponse
            do {
                resp = try await request(
                    "search3",
                    params: [
                        "query": "",
                        "songCount": "\(safePageSize)",
                        "albumCount": "0",
                        "artistCount": "0",
                        "songOffset": "\(offset)",
                    ]
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Only fall back when the very first probe fails (server rejects empty query).
                // Mid-pagination network failures must propagate so we never return a partial snapshot.
                if offset == 0 {
                    return nil
                }
                throw error
            }
            try Task.checkCancellation()
            let page = (resp.searchResult3?.song ?? []).map(makeSong(from:))
            if page.isEmpty {
                return offset == 0 ? nil : songs
            }
            let additions = page.filter { seenIDs.insert($0.id).inserted }
            if additions.isEmpty {
                if offset == 0 { return nil }
                throw SubsonicError.paginationStalled
            }
            songs.append(contentsOf: additions)
            onProgress(songs.count)
            if page.count < safePageSize {
                return songs
            }
            offset += page.count
        }
    }

    /// Loads the songs needed by local recommendation scoring.
    func librarySongs(
        from albums: [SubsonicAlbum],
        onProgress: @MainActor (Int, Int) -> Void = { _, _ in }
    ) async throws -> [SubsonicSong] {
        if let demoState { return demoState.allSongs }
        var seen: Set<String> = []
        let uniqueAlbums = albums.filter { seen.insert($0.id).inserted }
        guard !uniqueAlbums.isEmpty else { return [] }

        // Four in-flight requests, independent of library size. Deduplicate album
        // IDs before scheduling, and preserve source order despite response order.
        return try await withThrowingTaskGroup(of: (Int, [SubsonicSong]).self) { group in
            var next = 0
            var completed = 0
            var results = Array(repeating: [SubsonicSong](), count: uniqueAlbums.count)
            for index in 0..<min(4, uniqueAlbums.count) {
                let id = uniqueAlbums[index].id
                group.addTask {
                    try Task.checkCancellation()
                    return (index, try await self.songs(inAlbum: id))
                }
                next += 1
            }
            while let (index, songs) = try await group.next() {
                try Task.checkCancellation()
                results[index] = songs
                completed += 1
                onProgress(completed, uniqueAlbums.count)
                if next < uniqueAlbums.count {
                    let scheduledIndex = next
                    let id = uniqueAlbums[scheduledIndex].id
                    group.addTask {
                        try Task.checkCancellation()
                        return (scheduledIndex, try await self.songs(inAlbum: id))
                    }
                    next += 1
                }
            }
            var songIDs: Set<String> = []
            return results.flatMap { $0 }.filter { songIDs.insert($0.id).inserted }
        }
    }

    /// 歌手详情及其专辑。
    func albums(byArtist artistID: String) async throws -> [SubsonicAlbum] {
        if let demoState {
            let artistName = demoState.artists.first {
                $0.id == artistID
            }?.name
            return demoState.albums.filter { $0.artist == artistName }
        }
        let resp: SubsonicResponse = try await request(
            "getArtist",
            params: ["id": artistID]
        )
        return (resp.artist?.album ?? []).map(makeAlbum(from:))
    }

    /// 搜索
    func search(
        query: String,
        after previous: SubsonicSearchResults? = nil,
        songsOnly: Bool = false
    ) async throws -> SubsonicSearchResults {
        if let previous, !previous.hasMore { return previous }
        if let demoState {
            let normalizedQuery = query.trimmingCharacters(
                in: .whitespacesAndNewlines
            ).lowercased()
            return SubsonicSearchResults(
                songs: demoState.allSongs.filter {
                    [$0.title, $0.artist, $0.album].contains {
                        $0.lowercased().contains(normalizedQuery)
                    }
                },
                albums: songsOnly ? [] : demoState.albums.filter {
                    [$0.title, $0.artist].contains {
                        $0.lowercased().contains(normalizedQuery)
                    }
                },
                artists: songsOnly ? [] : demoState.artists.filter {
                    $0.name.lowercased().contains(normalizedQuery)
                },
                playlists: songsOnly ? [] : demoState.playlists.filter {
                    $0.name.lowercased().contains(normalizedQuery)
                }
            )
        }
        let songCount = previous.map { $0.hasMoreSongs ? 100 : 0 } ?? 100
        let albumCount = songsOnly ? 0 : (previous.map { $0.hasMoreAlbums ? 50 : 0 } ?? 50)
        let artistCount = songsOnly ? 0 : (previous.map { $0.hasMoreArtists ? 50 : 0 } ?? 50)
        let resp: SubsonicResponse = try await request(
            "search3",
            params: [
                "query": query,
                "songCount": "\(songCount)",
                "albumCount": "\(albumCount)",
                "artistCount": "\(artistCount)",
                "songOffset": "\(previous?.nextSongOffset ?? 0)",
                "albumOffset": "\(previous?.nextAlbumOffset ?? 0)",
                "artistOffset": "\(previous?.nextArtistOffset ?? 0)",
            ]
        )
        let result = resp.searchResult3
        var matchingPlaylists = previous?.playlists ?? []
        var warningMessage = previous?.warningMessage
        if previous == nil, !songsOnly {
            do {
                matchingPlaylists = try await playlists().filter {
                    $0.name.localizedCaseInsensitiveContains(query)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                warningMessage = "歌单搜索暂时不可用：\(error.localizedDescription)"
            }
        }
        try Task.checkCancellation()
        func merge<T: Identifiable>(_ existing: [T], _ page: [T], pageSize: Int) throws -> [T] {
            var ids = Set(existing.map(\.id))
            let additions = page.filter { ids.insert($0.id).inserted }
            if previous != nil, pageSize > 0, page.count == pageSize, additions.isEmpty {
                throw SubsonicError.paginationStalled
            }
            return existing + additions
        }
        let songPage = songCount > 0 ? (result?.song ?? []).map(makeSong(from:)) : []
        let albumPage = albumCount > 0 ? (result?.album ?? []).map(makeAlbum(from:)) : []
        let artistPage = artistCount > 0 ? (result?.artist ?? []).map { artist in
            SubsonicArtist(id: artist.id, name: artist.name, albumCount: max(artist.albumCount ?? 0, 0))
        } : []
        return SubsonicSearchResults(
            songs: try merge(previous?.songs ?? [], songPage, pageSize: songCount),
            albums: try merge(previous?.albums ?? [], albumPage, pageSize: albumCount),
            artists: try merge(previous?.artists ?? [], artistPage, pageSize: artistCount),
            playlists: matchingPlaylists,
            warningMessage: warningMessage,
            hasMoreSongs: songCount > 0 && (result?.song?.count ?? 0) == songCount,
            hasMoreAlbums: albumCount > 0 && (result?.album?.count ?? 0) == albumCount,
            hasMoreArtists: artistCount > 0 && (result?.artist?.count ?? 0) == artistCount,
            nextSongOffset: (previous?.nextSongOffset ?? 0) + songPage.count,
            nextAlbumOffset: (previous?.nextAlbumOffset ?? 0) + albumPage.count,
            nextArtistOffset: (previous?.nextArtistOffset ?? 0) + artistPage.count
        )
    }

    /// 返回当前账号标记为喜欢的歌曲。
    func starredSongs() async throws -> [SubsonicSong] {
        if let demoState { return demoState.favorites }
        let resp: SubsonicResponse = try await request(
            "getStarred2",
            params: [:]
        )
        return (resp.starred2?.song ?? []).map(makeSong(from:))
    }

    /// 在 Navidrome 中添加或取消歌曲收藏。
    func setFavorite(songID: String, isFavorite: Bool) async throws {
        if let demoState {
            demoState.updateFavorite(songID: songID, isFavorite: isFavorite)
            return
        }
        _ = try await request(
            isFavorite ? "star" : "unstar",
            params: ["id": songID]
        )
    }

    /// 优先读取 OpenSubsonic 结构化歌词（支持逐字时间），不支持时回退到传统歌词接口。
    func lyrics(
        songID: String,
        artist: String,
        title: String
    ) async throws -> SubsonicLyricsResult? {
        if demoState != nil {
            return .structured([
                SubsonicStructuredLyrics(
                    displayArtist: artist,
                    displayTitle: title,
                    lang: "en",
                    kind: "main",
                    synced: true,
                    line: [
                        SubsonicStructuredLyricLine(start: 0, value: "City lights are waking slowly"),
                        SubsonicStructuredLyricLine(start: 7_000, value: "Footsteps echo through the blue"),
                        SubsonicStructuredLyricLine(start: 14_000, value: "Every quiet road is glowing"),
                        SubsonicStructuredLyricLine(start: 21_000, value: "I keep finding my way to you"),
                    ],
                    cueLine: nil
                ),
                SubsonicStructuredLyrics(
                    displayArtist: artist,
                    displayTitle: title,
                    lang: "zh",
                    kind: "translation",
                    synced: true,
                    line: [
                        SubsonicStructuredLyricLine(start: 0, value: "城市灯火慢慢醒来"),
                        SubsonicStructuredLyricLine(start: 7_000, value: "脚步声穿过蓝色夜幕"),
                        SubsonicStructuredLyricLine(start: 14_000, value: "每条安静的路都在发光"),
                        SubsonicStructuredLyricLine(start: 21_000, value: "我总能找到通往你的方向"),
                    ],
                    cueLine: nil
                ),
            ])
        }
        do {
            let resp = try await request(
                "getLyricsBySongId",
                params: ["id": songID, "enhanced": "true"]
            )
            if let lyrics = resp.lyricsList?.structuredLyrics,
               !lyrics.isEmpty {
                return .structured(lyrics)
            }
        } catch {
            // 旧版服务器可能尚未实现结构化歌词扩展，继续尝试传统接口。
        }

        do {
            let resp = try await request(
                "getLyrics",
                params: ["artist": artist, "title": title]
            )
            guard let value = resp.lyrics?.value,
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return .text(value)
        } catch {
            throw error
        }
    }

    /// 歌曲流 URL（播放用）
    func streamURL(songID: String) -> URL {
        if demoState != nil {
            return URL(string: "navi-demo://stream/\(songID)")!
        }
        guard var comps = URLComponents(
            url: baseURL.appendingPathComponent("rest/stream.view"),
            resolvingAgainstBaseURL: false
        ) else {
            return baseURL
        }
        comps.queryItems = makeAuthItems() + [
            URLQueryItem(name: "id", value: songID),
            URLQueryItem(name: "format", value: "raw"),  // 原样传输，不转码
        ]
        return comps.url ?? baseURL
    }

    /// 封面 URL
    func coverURL(coverArt: String?, size: Int = 600) -> URL? {
        guard let coverArt, !coverArt.isEmpty else { return nil }
        if demoState != nil {
            return URL(string: "navi-demo://cover/\(coverArt)")
        }
        guard var comps = URLComponents(
            url: baseURL.appendingPathComponent("rest/getCoverArt.view"),
            resolvingAgainstBaseURL: false
        ) else {
            return nil
        }
        comps.queryItems = makeAuthItems() + [
            URLQueryItem(name: "id", value: coverArt),
            URLQueryItem(name: "size", value: "\(size)"),
        ]
        return comps.url
    }

    // MARK: 底层

    private func makeAuthItems() -> [URLQueryItem] {
        return [
            URLQueryItem(name: "u", value: username),
            URLQueryItem(name: "t", value: authenticationToken),
            URLQueryItem(name: "s", value: authenticationSalt),
            URLQueryItem(name: "v", value: apiVersion),
            URLQueryItem(name: "c", value: clientName),
            URLQueryItem(name: "f", value: "json"),
        ]
    }

    private func makeSong(from entry: SongEntry) -> SubsonicSong {
        SubsonicSong(
            id: entry.id,
            title: entry.title,
            artist: entry.artist ?? "",
            album: entry.album ?? "",
            duration: TimeInterval(entry.duration ?? 0),
            suffix: entry.suffix,
            bitRate: entry.bitRate,
            coverArt: entry.coverArt,
            isStarred: entry.starred != nil
        )
    }

    private func makeAlbum(from entry: AlbumEntry) -> SubsonicAlbum {
        SubsonicAlbum(
            id: entry.id,
            title: entry.title ?? entry.name ?? "未命名专辑",
            artist: entry.artist ?? "",
            coverArt: entry.coverArt,
            year: entry.year
        )
    }

    private func request(
        _ method: String,
        params: [String: String],
        additionalItems: [URLQueryItem] = [],
        useFormPost: Bool = false
    ) async throws -> SubsonicResponse {
        let endpointURL = baseURL.appendingPathComponent("rest/\(method).view")
        var items = makeAuthItems()
        items.append(contentsOf: params.map { URLQueryItem(name: $0.key, value: $0.value) })
        items.append(contentsOf: additionalItems)

        var req: URLRequest
        if useFormPost {
            var bodyComponents = URLComponents()
            bodyComponents.queryItems = items
            let formBody = bodyComponents.percentEncodedQuery ?? ""
            req = URLRequest(url: endpointURL)
            req.httpMethod = "POST"
            req.setValue(
                "application/x-www-form-urlencoded; charset=utf-8",
                forHTTPHeaderField: "Content-Type"
            )
            req.httpBody = Data(formBody.utf8)
        } else {
            guard var comps = URLComponents(
                url: endpointURL,
                resolvingAgainstBaseURL: false
            ) else {
                throw SubsonicError.invalidURL
            }
            comps.queryItems = items
            guard let url = comps.url else {
                throw SubsonicError.invalidURL
            }
            req = URLRequest(url: url)
        }
        req.timeoutInterval = 20

        let (data, resp) = try await transport.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw SubsonicError.invalidResponse
        }
        guard http.statusCode == 200 else {
            throw SubsonicError.http(statusCode: http.statusCode)
        }
        guard data.count <= Self.maximumResponseSize else {
            throw SubsonicError.responseTooLarge
        }
        let envelope = try await Self.decodeResponse(data, endpoint: method)
        try Task.checkCancellation()
        guard envelope.response.status == "ok" else {
            throw SubsonicError.api(
                code: envelope.response.error?.code,
                message: envelope.response.error?.message
                    ?? "服务器拒绝了请求"
            )
        }
        return envelope.response
    }

    @concurrent
    private static func decodeResponse(_ data: Data, endpoint: String) async throws -> SubsonicResponseEnvelope {
        try Task.checkCancellation()
        let decoder = JSONDecoder()
        let envelope: SubsonicResponseEnvelope
        do {
            envelope = try decoder.decode(SubsonicResponseEnvelope.self, from: data)
        } catch let error as DecodingError {
            throw SubsonicError.decoding(
                endpoint: endpoint,
                detail: Self.decodingDetail(for: error)
            )
        } catch {
            throw SubsonicError.invalidResponse
        }
        try Task.checkCancellation()
        return envelope
    }

    private nonisolated static func decodingDetail(for error: DecodingError) -> String {
        switch error {
        case let .keyNotFound(key, context):
            return "缺少字段 \(codingPath(context.codingPath + [key]))"
        case let .typeMismatch(_, context):
            return "字段类型不兼容 \(codingPath(context.codingPath))"
        case let .valueNotFound(_, context):
            return "字段为空 \(codingPath(context.codingPath))"
        case let .dataCorrupted(context):
            return "数据损坏 \(codingPath(context.codingPath))"
        @unknown default:
            return "未知解码错误"
        }
    }

    private nonisolated static func codingPath(_ path: [CodingKey]) -> String {
        let value = path.map { key in
            key.intValue.map { "[\($0)]" } ?? key.stringValue
        }.joined(separator: ".")
        return value.isEmpty ? "<root>" : value
    }
}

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

private nonisolated struct SubsonicResponseEnvelope: Decodable, Sendable {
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
}
nonisolated struct LyricWrapper: Decodable, Sendable {
    let value: String?
}

nonisolated struct LyricsList: Decodable, Sendable {
    let structuredLyrics: [SubsonicStructuredLyrics]?
}

nonisolated struct SubsonicStructuredLyrics: Decodable, Sendable {
    let displayArtist: String?
    let displayTitle: String?
    let lang: String?
    let kind: String?
    let synced: Bool?
    let line: [SubsonicStructuredLyricLine]?
    let cueLine: [SubsonicStructuredCueLine]?
}

nonisolated struct SubsonicStructuredLyricLine: Decodable, Sendable {
    let start: Int?
    let value: String
}

nonisolated struct SubsonicStructuredCueLine: Decodable, Sendable {
    let start: Int
    let end: Int?
    let value: String
    let cue: [SubsonicStructuredCue]?
}

nonisolated struct SubsonicStructuredCue: Decodable, Sendable {
    let start: Int
    let end: Int
    let value: String
}
