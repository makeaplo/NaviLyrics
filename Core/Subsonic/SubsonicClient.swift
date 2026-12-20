import Foundation

// MARK: - 客户端

/// Navidrome 实现了标准 Subsonic API（v1.16+），使用 REST + 密码盐加密认证。
@MainActor
struct SubsonicClient: Sendable {
    let connectionID = UUID()
    private static let maximumResponseSize = 20 * 1_024 * 1_024
    let baseURL: URL
    let username: String
    let password: String
    /// Canonical account identity shared across primary (e.g. Tailscale) and LAN mirror routes
    /// so stores like FavoritesStore and NaviLyricsStore stay aligned during dual-server switching.
    let accountIdentity: String

    private let authenticationSalt: String
    private let authenticationToken: String
    private let clientName = "navilyrics"
    private let apiVersion = "1.16.1"
    private let demoState: SubsonicDemoState?
    private let transport: any SubsonicTransport

    init(
        baseURL: URL, username: String, password: String,
        canonicalServerURL: URL? = nil,
        accountIdentity: String? = nil,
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
        if let explicit = accountIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            self.accountIdentity = explicit
        } else {
            self.accountIdentity = LibraryIdentity.account(
                serverURL: (canonicalServerURL ?? baseURL).absoluteString,
                username: username
            )
        }
        authenticationSalt = salt
        authenticationToken = (password + salt).md5
        demoState = nil
    }

    @MainActor
    private init(demoState: SubsonicDemoState) {
        let demoURL = URL(string: "navi-demo://local-library")!
        baseURL = demoURL
        username = "演示用户"
        password = ""
        accountIdentity = LibraryIdentity.account(
            serverURL: demoURL.absoluteString,
            username: "演示用户"
        )
        authenticationSalt = ""
        authenticationToken = ""
        self.demoState = demoState
        transport = URLSessionSubsonicTransport()
    }

    @MainActor
    static func demo() -> SubsonicClient {
        SubsonicClient(demoState: SubsonicDemoState())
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

    func makeNowPlayingSong(
        from song: SubsonicSong,
        fallbackCoverArt: String? = nil
    ) -> NowPlayingSong {
        let artworkIdentifier = song.coverArt ?? fallbackCoverArt
        return NowPlayingSong(
            id: song.id,
            title: song.title,
            artist: song.artist,
            album: song.album,
            duration: song.duration,
            streamURL: streamURL(songID: song.id),
            artworkURL: coverURL(coverArt: artworkIdentifier, size: 900),
            artworkIdentifier: artworkIdentifier,
            suffix: song.suffix,
            bitRate: song.bitRate,
            bpm: song.bpm,
            genre: song.genre,
            year: song.year,
            samplingRate: song.samplingRate,
            bitDepth: song.bitDepth,
            channelCount: song.channelCount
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

    /// 获取艺人扩展资料与原生写真图（OpenSubsonic / Navidrome `getArtistInfo2`）。
    func artistInfo(id: String) async throws -> SubsonicArtistInfo {
        if demoState != nil { return .empty }
        let resp: SubsonicResponse = try await request(
            "getArtistInfo2",
            params: [
                "id": id,
                "count": "0",
            ]
        )
        guard let info = resp.artistInfo2 else { return .empty }
        func resolvedURL(_ raw: String?) -> URL? {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else {
                return nil
            }
            if let absolute = URL(string: trimmed), absolute.scheme != nil {
                return absolute
            }
            return URL(string: trimmed, relativeTo: baseURL)?.absoluteURL
        }
        return SubsonicArtistInfo(
            biography: SubsonicArtistInfo.cleanedBiography(info.biography),
            smallImageURL: resolvedURL(info.smallImageUrl),
            mediumImageURL: resolvedURL(info.mediumImageUrl),
            largeImageURL: resolvedURL(info.largeImageUrl)
        )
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
            return SubsonicDemoState.sampleLyrics(artist: artist, title: title)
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

    /// 歌曲流 URL（播放用），默认原样传输，按需支持蜂窝转码参数。
    func streamURL(
        songID: String,
        format: String = "raw",
        maxBitRate: Int? = nil
    ) -> URL {
        if demoState != nil {
            return URL(string: "navi-demo://stream/\(songID)")!
        }
        guard var comps = URLComponents(
            url: baseURL.appendingPathComponent("rest/stream.view"),
            resolvingAgainstBaseURL: false
        ) else {
            return baseURL
        }
        var items = makeAuthItems() + [
            URLQueryItem(name: "id", value: songID),
            URLQueryItem(name: "format", value: format),
        ]
        if let maxBitRate, maxBitRate > 0, format != "raw" {
            items.append(URLQueryItem(name: "maxBitRate", value: "\(maxBitRate)"))
        }
        comps.queryItems = items
        return comps.url ?? baseURL
    }

    /// Rewrites an existing stream URL's `format` and `maxBitRate` query parameters
    /// so queued tracks dynamically adapt to Wi-Fi vs cellular streaming settings.
    nonisolated static func applyStreamingQuality(
        to url: URL,
        format: String,
        maxBitRate: Int?
    ) -> URL {
        guard url.scheme != "navi-demo",
              !url.isFileURL,
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        var items = (comps.queryItems ?? []).filter {
            $0.name != "format" && $0.name != "maxBitRate"
        }
        items.append(URLQueryItem(name: "format", value: format))
        if let maxBitRate, maxBitRate > 0, format != "raw" {
            items.append(URLQueryItem(name: "maxBitRate", value: "\(maxBitRate)"))
        }
        comps.queryItems = items
        return comps.url ?? url
    }

    /// OpenSubsonic `scrobble.view`：登记当前正在播放（submission=false）或有效听歌记录（submission=true）。
    func scrobble(
        songID: String,
        timeMilliseconds: Int64? = nil,
        submission: Bool
    ) async throws {
        if demoState != nil { return }
        var params = [
            "id": songID,
            "submission": submission ? "true" : "false",
        ]
        if let timeMilliseconds, timeMilliseconds > 0 {
            params["time"] = "\(timeMilliseconds)"
        }
        _ = try await request("scrobble", params: params)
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
            isStarred: entry.starred != nil,
            bpm: entry.bpm,
            genre: entry.genre,
            year: entry.year,
            samplingRate: entry.samplingRate,
            bitDepth: entry.bitDepth,
            channelCount: entry.channelCount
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

        let (data, resp): (Data, URLResponse)
        do {
            (data, resp) = try await transport.data(for: req)
        } catch {
            if error.isRequestCancellation || Task.isCancelled {
                throw CancellationError()
            }
            throw error
        }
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
