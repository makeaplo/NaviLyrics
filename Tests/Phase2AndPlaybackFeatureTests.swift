import XCTest
@testable import NaviLyrics

final class Phase2AndPlaybackFeatureTests: XCTestCase {
    // MARK: - 推荐目录索引与 search3 批量拉曲

    @MainActor
    func testBulkLibrarySongsPaginatesEmptySearch3AndDeduplicates() async throws {
        let transport = StubSubsonicTransport { request in
            XCTAssertTrue(request.url!.path.contains("search3"))
            XCTAssertEqual(StubSubsonicTransport.parameter("query", in: request), "")
            let offset = Int(StubSubsonicTransport.parameter("songOffset", in: request)!)!
            let count = Int(StubSubsonicTransport.parameter("songCount", in: request)!)!
            let total = 5
            let entries = (min(offset, total)..<min(offset + count, total)).map {
                ["id": "song-\($0)", "title": "Song \($0)"]
            }
            return ["status": "ok", "searchResult3": ["song": entries]]
        }
        let client = makeClient(transport)
        var progressCounts: [Int] = []
        let fetched = try await client.bulkLibrarySongs(pageSize: 2) { progressCounts.append($0) }
        let songs = try XCTUnwrap(fetched)
        XCTAssertEqual(songs.map(\.id), ["song-0", "song-1", "song-2", "song-3", "song-4"])
        XCTAssertEqual(progressCounts, [2, 4, 5])
        XCTAssertEqual(transport.requests.count, 3)
    }

    @MainActor
    func testCatalogStoreCachesOnDiskAndFetchesIncrementalDelta() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatalogStoreTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var searchCalls = 0
        var albumCalls: [String] = []
        let transport = StubSubsonicTransport { request in
            if request.url!.path.contains("search3") {
                searchCalls += 1
                // Simulate a server that returns empty for empty query so fallback runs.
                return ["status": "ok", "searchResult3": ["song": []]]
            }
            let id = StubSubsonicTransport.parameter("id", in: request)!
            albumCalls.append(id)
            return ["status": "ok", "album": ["song": [
                ["id": "\(id)-track", "title": "Track \(id)", "album": id]
            ]]]
        }
        let client = makeClient(transport)
        let account = LibraryIdentity.account(serverURL: "https://music.example", username: "alice")
        let initialAlbums = [
            SubsonicAlbum(id: "a1", title: "A1", artist: "Artist", coverArt: nil, year: 2024),
            SubsonicAlbum(id: "a2", title: "A2", artist: "Artist", coverArt: nil, year: 2024),
        ]

        let store = LibrarySongCatalogStore(directory: directory)
        store.activate(serverURL: account)
        let first = try await store.songs(for: initialAlbums, using: client)
        XCTAssertEqual(first.map(\.id), ["a1-track", "a2-track"])
        XCTAssertEqual(searchCalls, 1)
        XCTAssertEqual(Set(albumCalls), Set(["a1", "a2"]))

        // Wait briefly for opportunistic background disk save.
        try await Task.sleep(for: .milliseconds(80))

        // Cold store instance hits disk cache with 0 network requests.
        albumCalls.removeAll()
        searchCalls = 0
        let restoredStore = LibrarySongCatalogStore(directory: directory)
        restoredStore.activate(serverURL: account)
        let cached = try await restoredStore.songs(for: initialAlbums, using: client)
        XCTAssertEqual(cached.map(\.id), ["a1-track", "a2-track"])
        XCTAssertEqual(searchCalls, 0)
        XCTAssertTrue(albumCalls.isEmpty)

        // Adding 1 album performs incremental fetch for only the missing album.
        let expandedAlbums = initialAlbums + [
            SubsonicAlbum(id: "a3", title: "A3", artist: "Artist", coverArt: nil, year: 2025)
        ]
        let incremental = try await restoredStore.songs(for: expandedAlbums, using: client)
        XCTAssertEqual(incremental.map(\.id), ["a1-track", "a2-track", "a3-track"])
        XCTAssertEqual(searchCalls, 0)
        XCTAssertEqual(albumCalls, ["a3"])
    }

    // MARK: - 后台歌词解析上限与预取缓存

    @MainActor
    func testParserEnforcesMaxLinesLimitEarly() {
        let source = (0..<500).map { index in
            String(format: "[%02d:%02d.00]Line %d", index / 60, index % 60, index)
        }.joined(separator: "\n")
        let parsed = LyricParser.parseLRC(source, maxLines: 50)
        XCTAssertEqual(parsed.count, 50)
        XCTAssertEqual(parsed.first?.text, "Line 0")
        XCTAssertEqual(parsed.last?.text, "Line 49")
    }

    @MainActor
    func testLyricsPrefetchServesInstantCacheHitWithoutDuplicateRequest() async throws {
        NaviLyricsStore.clearSharedCache()
        defer { NaviLyricsStore.clearSharedCache() }

        var lyricsRequests = 0
        let transport = StubSubsonicTransport { request in
            if request.url!.path.contains("getLyricsBySongId") {
                lyricsRequests += 1
                return ["status": "ok", "lyricsList": ["structuredLyrics": [[
                    "kind": "main",
                    "synced": true,
                    "line": [
                        ["start": 0, "value": "Prefetched line 1"],
                        ["start": 5000, "value": "Prefetched line 2"],
                    ]
                ]]]]
            }
            return ["status": "ok"]
        }
        let client = makeClient(transport)
        let store = NaviLyricsStore(
            client: client,
            allowsExternalFallback: false,
            externalProvider: nil,
            diskCache: nil
        )
        let nextSong = makeDemoSong("song-next")

        store.prefetch(for: nextSong)
        for _ in 0..<200 where store.cachedLyrics(for: nextSong.id) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(lyricsRequests, 1)

        await store.load(for: nextSong)
        XCTAssertEqual(store.lyrics.map(\.text), ["Prefetched line 1", "Prefetched line 2"])
        XCTAssertEqual(lyricsRequests, 1)

        await store.load(for: nextSong, forceReload: true)
        XCTAssertEqual(lyricsRequests, 2)
    }

    // MARK: - 播放模式、持久化与拆分游标

    @MainActor
    func testPlaybackModesPersistAcrossStoreInstances() throws {
        let suite = "PlaybackModes.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = PlayerStore(defaults: defaults)
        defer { first.reset() }
        XCTAssertEqual(first.repeatMode, .off)
        XCTAssertFalse(first.isShuffleEnabled)

        first.cycleRepeatMode()
        XCTAssertEqual(first.repeatMode, .all)
        first.cycleRepeatMode()
        XCTAssertEqual(first.repeatMode, .one)
        first.toggleShuffle()
        XCTAssertTrue(first.isShuffleEnabled)

        let restored = PlayerStore(defaults: defaults)
        defer { restored.reset() }
        XCTAssertEqual(restored.repeatMode, .one)
        XCTAssertTrue(restored.isShuffleEnabled)
    }

    @MainActor
    func testRepeatOneReplaysCurrentSongAndDisablesNextSongPrefetch() throws {
        let suite = "RepeatOne.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let player = PlayerStore(defaults: defaults)
        defer { player.reset() }
        var events: [PlaybackHistoryEvent] = []
        player.onPlaybackEvent = { events.append($0) }

        player.setRepeatMode(.one)
        player.load(queue: [makeDemoSong("a", duration: 4), makeDemoSong("b", duration: 4)], startingAt: 0)
        XCTAssertNil(player.nextSong)

        for _ in 0..<4 { player.advanceDemoPlayback(by: 1) }
        XCTAssertEqual(player.currentSong?.id, "a")
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(events.map(\.kind), [.qualified, .completed])

        for _ in 0..<4 { player.advanceDemoPlayback(by: 1) }
        XCTAssertEqual(player.currentSong?.id, "a")
        XCTAssertEqual(events.map(\.kind), [.qualified, .completed, .qualified, .completed])
    }

    @MainActor
    func testRepeatAllWrapsNextPreviousAndNextSong() throws {
        let suite = "RepeatAll.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let player = PlayerStore(defaults: defaults)
        defer { player.reset() }
        player.setRepeatMode(.all)
        player.load(queue: [makeDemoSong("a"), makeDemoSong("b"), makeDemoSong("c")], startingAt: 2)

        XCTAssertTrue(player.canPlayNext)
        XCTAssertEqual(player.nextSong?.id, "a")
        player.playNext()
        XCTAssertEqual(player.currentSong?.id, "a")
        XCTAssertEqual(player.queueIndex, 0)

        XCTAssertTrue(player.canPlayPrevious)
        player.playPrevious()
        XCTAssertEqual(player.currentSong?.id, "c")
        XCTAssertEqual(player.queueIndex, 2)
    }

    @MainActor
    func testShuffleKeepsCurrentSongAndRestoresOriginalOrderWhenDisabled() throws {
        let suite = "ShuffleRestore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let player = PlayerStore(defaults: defaults)
        defer { player.reset() }
        let songs = ["a", "b", "c", "d", "e"].map { makeDemoSong($0) }
        player.load(queue: songs, startingAt: 2, autoplay: false)

        player.setShuffleEnabled(true)
        XCTAssertEqual(player.currentSong?.id, "c")
        XCTAssertEqual(player.queueIndex, 0)
        XCTAssertEqual(Set(player.queue.map(\.id)), Set(["a", "b", "c", "d", "e"]))

        player.setShuffleEnabled(false)
        XCTAssertEqual(player.queue.map(\.id), ["a", "b", "c", "d", "e"])
        XCTAssertEqual(player.currentSong?.id, "c")
        XCTAssertEqual(player.queueIndex, 2)
    }

    @MainActor
    func testSplitCursorPersistenceRestoresUpdatedProgressWithoutRewritingSnapshot() async throws {
        let suite = "SplitCursor.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let account = LibraryIdentity.account(serverURL: "https://music.example", username: "alice")
        let player = PlayerStore(defaults: defaults)
        defer { player.reset() }

        _ = player.restoreLastPlayback(for: account, using: .demo())
        let song = NowPlayingSong(
            id: "track-1", title: "Track", artist: "Artist", album: "Album",
            duration: 180, streamURL: URL(fileURLWithPath: "/nonexistent-cursor-test.m4a"),
            artworkURL: nil
        )
        player.load(song: song, autoplay: false)
        player.persistPlaybackState(force: true)

        let snapshotBefore = try XCTUnwrap(defaults.data(forKey: "lastPlaybackState.v3." + account))
        // Seek sets progress and persists; wait, simulate periodic non-force cursor persistence.
        let cursorKey = "lastPlaybackCursor.v1." + account
        let stateDict = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshotBefore) as? [String: Any])
        let revision = try XCTUnwrap(stateDict["queueRevision"] as? String)
        let cursorData = try JSONSerialization.data(withJSONObject: [
            "serverURL": account,
            "queueRevision": revision,
            "queueIndex": 0,
            "progress": 42.5,
        ])
        defaults.set(cursorData, forKey: cursorKey)

        let restored = PlayerStore(defaults: defaults)
        defer { restored.reset() }
        XCTAssertTrue(restored.restoreLastPlayback(for: account, using: .demo()))
        XCTAssertEqual(restored.progress, 42.5, accuracy: 0.01)
    }

    // MARK: - OpenSubsonic 歌单排序

    @MainActor
    func testReorderPlaylistSendsCreatePlaylistWithExactOrder() async throws {
        let transport = StubSubsonicTransport { request in
            XCTAssertTrue(request.url!.path.contains("createPlaylist"))
            XCTAssertEqual(request.httpMethod ?? "GET", "GET")
            XCTAssertEqual(StubSubsonicTransport.parameter("playlistId", in: request), "pl-1")
            XCTAssertEqual(StubSubsonicTransport.parameter("name", in: request), "Favorites Mix")
            let songIDs = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?
                .filter { $0.name == "songId" }
                .compactMap(\.value)
            XCTAssertEqual(songIDs, ["s3", "s1", "s2"])
            return ["status": "ok"]
        }
        let client = makeClient(transport)
        try await client.reorderPlaylist(id: "pl-1", name: "Favorites Mix", songIDs: ["s3", "s1", "s2"])
        XCTAssertEqual(transport.requests.count, 1)
    }

    @MainActor
    func testReorderLargePlaylistUsesOpenSubsonicFormPostWhenSupported() async throws {
        let transport = StubSubsonicTransport { request in
            if request.url!.path.contains("getOpenSubsonicExtensions") {
                return ["status": "ok", "openSubsonicExtensions": [["name": "formPost", "versions": [1]]]]
            }
            XCTAssertTrue(request.url!.path.contains("createPlaylist"))
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Content-Type"),
                "application/x-www-form-urlencoded; charset=utf-8"
            )
            let body = try XCTUnwrap(request.httpBody.flatMap { String(data: $0, encoding: .utf8) })
            XCTAssertTrue(body.contains("playlistId=pl-large"))
            XCTAssertTrue(body.contains("songId=song-54"))
            return ["status": "ok"]
        }
        let client = makeClient(transport)
        let songIDs = (0..<55).map { "song-\($0)" }
        try await client.reorderPlaylist(id: "pl-large", name: "Large", songIDs: songIDs)
        XCTAssertEqual(transport.requests.count, 2)
    }

    @MainActor
    func testDemoReorderPlaylistUpdatesOrderInPlace() async throws {
        let client = SubsonicClient.demo()
        let playlists = try await client.playlists()
        let playlist = try XCTUnwrap(playlists.first)
        let original = try await client.songs(inPlaylist: playlist.id)
        let reversedIDs = Array(original.map(\.id).reversed())
        try await client.reorderPlaylist(id: playlist.id, name: playlist.name, songIDs: reversedIDs)
        let updated = try await client.songs(inPlaylist: playlist.id)
        XCTAssertEqual(updated.map(\.id), reversedIDs)
    }

    // MARK: - Helpers

    @MainActor
    private func makeClient(_ transport: StubSubsonicTransport) -> SubsonicClient {
        SubsonicClient(
            baseURL: URL(string: "https://music.example")!,
            username: "alice",
            password: "test",
            transport: transport
        )
    }

    @MainActor
    private func makeDemoSong(_ id: String, duration: TimeInterval = 180) -> NowPlayingSong {
        NowPlayingSong(
            id: id,
            title: id,
            artist: "Artist",
            album: "Album",
            duration: duration,
            streamURL: URL(string: "navi-demo://song/\(id)")!,
            artworkURL: nil
        )
    }
}
