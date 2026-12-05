import XCTest
@testable import NaviLyrics

final class SessionAndSearchRegressionTests: XCTestCase {
    @MainActor
    func testAddressDefaultsAndRejectsEmbeddedCredentials() {
        XCTAssertEqual(ServerAddress.normalizedURL(from: " music.example/navi/ ")?.absoluteString,
                       "https://music.example/navi/")
        XCTAssertEqual(ServerAddress.normalizedURL(from: "192.168.1.5:4533")?.scheme, "http")
        XCTAssertEqual(ServerAddress.normalizedURL(from: "nas.local:4533")?.scheme, "http")
        XCTAssertEqual(ServerAddress.normalizedURL(from: "nas:4533")?.scheme, "http")
        XCTAssertEqual(ServerAddress.normalizedURL(from: "[::1]:4533")?.scheme, "http")
        XCTAssertEqual(ServerAddress.normalizedURL(from: "https://nas.local")?.scheme, "https")
        XCTAssertNil(ServerAddress.normalizedURL(from: "ftp://music.example"))
        XCTAssertNil(ServerAddress.normalizedURL(from: "https://alice:secret@music.example"))
        XCTAssertNil(ServerAddress.normalizedURL(from: "http://"))
        XCTAssertFalse(ServerAddress.allowsPlainHTTP(URL(string: "http://music.example")!))
        XCTAssertFalse(ServerAddress.allowsPlainHTTP(URL(string: "http://999.1.1.1")!))
    }

    @MainActor
    func testUnsupportedDomainHTTPFailsBeforeSendingCredentials() async {
        let transport = StubSubsonicTransport { _ in XCTFail("Must fail before networking"); return [:] }
        let session = NavidromeSession(transport: transport)
        let connected = await session.signIn(serverURL: "http://music.example", username: "alice",
                                             password: "test", settings: AppSettings(), savesCredentials: false)
        XCTAssertFalse(connected)
        XCTAssertTrue(transport.requests.isEmpty)
        XCTAssertTrue(session.errorMessage?.contains("HTTPS") == true)
    }

    @MainActor
    func testAlbumActionRejectsOldConnectionAfterLogoutOrSameAccountReconnect() async throws {
        for reconnect in [false, true] {
            var pending: CheckedContinuation<Void, Never>?
            let transport = StubSubsonicTransport { request in
                if request.url!.path.contains("getAlbum.view") {
                    await withCheckedContinuation { pending = $0 }
                    return ["status": "ok", "album": ["song": [["id": "old", "title": "Old"]]]]
                }
                return ["status": "ok", "albumList2": ["album": []]]
            }
            let session = NavidromeSession(transport: transport)
            let settings = AppSettings()
            let signedIn = await session.signIn(serverURL: "https://music.example", username: "alice",
                                                password: "test", settings: settings, savesCredentials: false)
            XCTAssertTrue(signedIn)
            let client = try XCTUnwrap(session.client)
            let result = Task { try await session.songsForCurrentConnection(inAlbum: "album", using: client) }
            for _ in 0..<10_000 where pending == nil { await Task.yield() }
            let continuation = try XCTUnwrap(pending)
            session.requireSignIn()
            if reconnect {
                let signedInAgain = await session.signIn(serverURL: "https://music.example", username: "alice",
                                                         password: "test", settings: settings, savesCredentials: false)
                XCTAssertTrue(signedInAgain)
                XCTAssertNotEqual(session.client?.connectionID, client.connectionID)
            }
            continuation.resume()
            do {
                _ = try await result.value
                XCTFail("The old connection must not deliver a playable queue")
            } catch is CancellationError {
                XCTAssertFalse(session.isCurrentClient(client))
            }
        }
    }

    @MainActor
    func testSearchLoadsAllPagesAndRequestsPlaylistsOnlyOnce() async throws {
        let transport = StubSubsonicTransport { request in
            if request.url!.path.contains("getPlaylists") {
                return ["status": "ok", "playlists": ["playlist": [["id": "list", "name": "music list"]]]]
            }
            @MainActor func page(_ kind: String, total: Int, label: String) -> [[String: Any]] {
                let offset = Int(StubSubsonicTransport.parameter(kind + "Offset", in: request)!)!
                let count = Int(StubSubsonicTransport.parameter(kind + "Count", in: request)!)!
                return (min(offset, total)..<min(offset + count, total)).map {
                    ["id": "\(kind)-\($0)", label: "music \($0)"]
                }
            }
            return ["status": "ok", "searchResult3": [
                "song": page("song", total: 213, label: "title"),
                "album": page("album", total: 62, label: "name"),
                "artist": page("artist", total: 58, label: "name"),
            ]]
        }
        let client = makeClient(transport)
        var results = try await client.search(query: "music")
        for _ in 0..<10 where results.hasMore {
            results = try await client.search(query: "music", after: results)
        }
        XCTAssertFalse(results.hasMore)
        XCTAssertEqual(results.songs.count, 213)
        XCTAssertEqual(Set(results.songs.map(\.id)).count, 213)
        XCTAssertEqual(results.albums.count, 62)
        XCTAssertEqual(results.artists.count, 58)
        XCTAssertEqual(results.playlists.count, 1)
        XCTAssertEqual(transport.requests.filter { $0.url!.path.contains("getPlaylists") }.count, 1)
        let searches = transport.requests.filter { $0.url!.path.contains("search3") }
        XCTAssertEqual(searches.map { StubSubsonicTransport.parameter("songOffset", in: $0) }, ["0", "100", "200"])
        XCTAssertEqual(StubSubsonicTransport.parameter("albumCount", in: searches.last!), "0")
        let requestCount = transport.requests.count
        _ = try await client.search(query: "music", after: results)
        XCTAssertEqual(transport.requests.count, requestCount)
    }

    @MainActor
    func testPlaylistFailureIsReportedWithoutDiscardingMusicResults() async throws {
        let transport = StubSubsonicTransport { request in
            if request.url!.path.contains("getPlaylists") { throw URLError(.networkConnectionLost) }
            return ["status": "ok", "searchResult3": ["song": [["id": "a", "title": "A"]]]]
        }
        let results = try await makeClient(transport).search(query: "a")
        XCTAssertEqual(results.songs.map(\.id), ["a"])
        XCTAssertNotNil(results.warningMessage)
        XCTAssertFalse(results.isEmpty)
    }

    @MainActor
    func testSearchCancellationIsNotConvertedIntoPartialSuccess() async throws {
        let transport = StubSubsonicTransport { request in
            if request.url!.path.contains("getPlaylists") { throw CancellationError() }
            return ["status": "ok", "searchResult3": ["song": [["id": "a", "title": "A"]]]]
        }
        do {
            _ = try await makeClient(transport).search(query: "a")
            XCTFail("Cancellation must propagate")
        } catch is CancellationError { }
    }

    @MainActor
    func testSongPickerSearchAvoidsUnrelatedEndpoints() async throws {
        let transport = StubSubsonicTransport { _ in ["status": "ok", "searchResult3": [:]] }
        _ = try await makeClient(transport).search(query: "a", songsOnly: true)
        XCTAssertEqual(transport.requests.count, 1)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(StubSubsonicTransport.parameter("albumCount", in: request), "0")
        XCTAssertEqual(StubSubsonicTransport.parameter("artistCount", in: request), "0")
    }

    @MainActor
    func testRepeatedFullSearchPageStopsWithActionableError() async throws {
        let transport = StubSubsonicTransport { _ in
            ["status": "ok", "searchResult3": ["song": (0..<100).map { ["id": "\($0)", "title": "Song"] }]]
        }
        let client = makeClient(transport)
        let first = try await client.search(query: "song", songsOnly: true)
        do {
            _ = try await client.search(query: "song", after: first, songsOnly: true)
            XCTFail("Repeated page must not create duplicate rows or loop")
        } catch SubsonicError.paginationStalled {
            XCTAssertEqual(transport.requests.count, 2)
        }
    }

    @MainActor private func makeClient(_ transport: StubSubsonicTransport) -> SubsonicClient {
        SubsonicClient(baseURL: URL(string: "https://music.example")!, username: "alice",
                       password: "test", transport: transport)
    }
}
