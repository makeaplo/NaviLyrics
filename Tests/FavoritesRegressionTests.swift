import XCTest
@testable import NaviLyrics

@MainActor
private final class FavoritesRefreshGate {
    var holdsRefresh = false
    var pending: CheckedContinuation<Void, Never>?
}

final class FavoritesRegressionTests: XCTestCase {
    @MainActor
    func testStaleRefreshPreservesConcurrentStarAndUnstar() async throws {
        let gate = FavoritesRefreshGate()
        let transport = StubSubsonicTransport { request in
            if request.url!.path.contains("getStarred2") {
                if gate.holdsRefresh { await withCheckedContinuation { gate.pending = $0 } }
                return ["status": "ok", "starred2": ["song": [["id": "a", "title": "A"]]]]
            }
            return ["status": "ok"]
        }
        let client = makeClient(transport)
        let store = FavoritesStore()
        store.activate(serverURL: account)
        await store.refresh(using: client)
        gate.holdsRefresh = true
        let refresh = Task { await store.refresh(using: client) }
        for _ in 0..<10_000 where gate.pending == nil { await Task.yield() }
        let continuation = try XCTUnwrap(gate.pending)
        defer { store.deactivate() }
        let unstarred = await store.toggle(song: song("a", starred: true), using: client)
        let starred = await store.toggle(song: song("b"), using: client)
        continuation.resume()
        await refresh.value
        XCTAssertEqual(unstarred, false)
        XCTAssertEqual(starred, true)
        XCTAssertFalse(store.isFavorite(songID: "a", fallback: true))
        XCTAssertTrue(store.isFavorite(songID: "b"))
        XCTAssertEqual(store.songs.map(\.id), ["b"])
        XCTAssertTrue(store.hasLoaded)
        XCTAssertFalse(store.isLoading)
    }

    @MainActor
    func testSingleWriteDoesNotClaimCompleteFavoritesSnapshot() async {
        let transport = StubSubsonicTransport { _ in ["status": "ok"] }
        let store = FavoritesStore()
        store.activate(serverURL: account)
        _ = await store.toggle(song: song("a"), using: makeClient(transport))
        XCTAssertFalse(store.hasLoaded)
        XCTAssertTrue(store.isFavorite(songID: "a"))
        XCTAssertTrue(store.isFavorite(songID: "b", fallback: true))
        _ = await store.toggle(song: song("b", starred: true), using: makeClient(transport))
        XCTAssertEqual(transport.requests.last?.url?.lastPathComponent, "unstar.view")
        XCTAssertFalse(store.isFavorite(songID: "b", fallback: true))
    }

    @MainActor
    func testFailedWriteKeepsFavoriteAndCanBeRetried() async {
        let transport = StubSubsonicTransport { _ in throw URLError(.notConnectedToInternet) }
        let store = FavoritesStore()
        store.activate(serverURL: account)
        let client = makeClient(transport)
        let failed = await store.toggle(song: song("a", starred: true), using: client)
        XCTAssertNil(failed)
        XCTAssertTrue(store.isFavorite(songID: "a", fallback: true))
        XCTAssertFalse(store.isUpdating(songID: "a"))
        XCTAssertNotNil(store.errorMessage)
        store.dismissError()
        XCTAssertNil(store.errorMessage)
        transport.handler = { _ in ["status": "ok"] }
        let retried = await store.toggle(song: song("a", starred: true), using: client)
        XCTAssertEqual(retried, false)
    }

    @MainActor
    func testCancelledRefreshReleasesLoadingState() async {
        let transport = StubSubsonicTransport { _ in throw CancellationError() }
        let store = FavoritesStore()
        store.activate(serverURL: account)
        await store.refresh(using: makeClient(transport))
        XCTAssertFalse(store.isLoading)
        XCTAssertFalse(store.hasLoaded)
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testURLErrorCancelledNormalizesToCancellationWithoutShowingError() async {
        let transport = StubSubsonicTransport { _ in throw URLError(.cancelled) }
        let client = makeClient(transport)
        do {
            _ = try await client.starredSongs()
            XCTFail("URLError(.cancelled) must normalize to CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Unexpected non-cancellation error: \(error)")
        }

        let store = FavoritesStore()
        store.activate(serverURL: account)
        await store.refresh(using: client)
        XCTAssertFalse(store.isLoading)
        XCTAssertFalse(store.hasLoaded)
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testRapidTabSwitchCancellingCallerTaskCompletesSharedFavoritesRefresh() async throws {
        let gate = FavoritesRefreshGate()
        gate.holdsRefresh = true
        let transport = StubSubsonicTransport { _ in
            if gate.holdsRefresh {
                await withCheckedContinuation { gate.pending = $0 }
            }
            return ["status": "ok", "starred2": ["song": [["id": "fav-1", "title": "Fav 1"]]]]
        }
        let client = makeClient(transport)
        let store = FavoritesStore()
        store.activate(serverURL: account)
        defer { store.deactivate() }

        let firstTabTask = Task { await store.refresh(using: client) }
        for _ in 0..<10_000 where gate.pending == nil { await Task.yield() }
        let continuation = try XCTUnwrap(gate.pending)

        // Simulate leaving the first tab while the request is in flight, then landing on Favorites.
        firstTabTask.cancel()
        let favoritesTabTask = Task { await store.refresh(using: client) }
        continuation.resume()
        await favoritesTabTask.value

        XCTAssertEqual(store.songs.map(\.id), ["fav-1"])
        XCTAssertTrue(store.hasLoaded)
        XCTAssertFalse(store.isLoading)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(transport.requests.count, 1)
    }

    @MainActor private var account: String {
        LibraryIdentity.account(serverURL: "https://music.example", username: "alice")
    }

    @MainActor private func makeClient(_ transport: StubSubsonicTransport) -> SubsonicClient {
        SubsonicClient(baseURL: URL(string: "https://music.example")!, username: "alice",
                       password: "test", transport: transport)
    }

    @MainActor private func song(_ id: String, starred: Bool = false) -> SubsonicSong {
        SubsonicSong(id: id, title: id, artist: "Artist", album: "Album", duration: 180,
                     suffix: nil, bitRate: nil, coverArt: nil, isStarred: starred)
    }
}
