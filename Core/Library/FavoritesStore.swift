import Foundation
import Observation

@MainActor
@Observable
final class FavoritesStore {
    private(set) var activeServerURL = ""
    private(set) var songs: [SubsonicSong] = []
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    private(set) var errorMessage: String?
    private(set) var updatingSongIDs: Set<String> = []

    private var revision = UUID()
    private struct Mutation {
        let song: SubsonicSong
        let version: Int
    }
    private var mutationVersion = 0
    private var mutations: [String: Mutation] = [:]
    private var favoriteIDs: Set<String> = []

    func activate(serverURL: String) {
        let normalizedURL = Self.normalizedServerURL(serverURL)
        guard activeServerURL != normalizedURL else { return }

        revision = UUID()
        isLoading = false
        activeServerURL = normalizedURL
        songs = []
        hasLoaded = false
        errorMessage = nil
        updatingSongIDs = []
        mutations = [:]
        favoriteIDs = []
        mutationVersion = 0
    }

    func deactivate() {
        revision = UUID()
        activeServerURL = ""
        songs = []
        isLoading = false
        hasLoaded = false
        errorMessage = nil
        updatingSongIDs = []
        mutations = [:]
        favoriteIDs = []
        mutationVersion = 0
    }

    func refresh(using client: SubsonicClient) async {
        guard !isLoading, activeServerURL == LibraryIdentity.account(
            serverURL: client.baseURL.absoluteString, username: client.username
        ) else { return }
        let requestRevision = revision
        let snapshotVersion = mutationVersion

        isLoading = true
        errorMessage = nil
        defer { if revision == requestRevision { isLoading = false } }

        do {
            let loadedSongs = try await client.starredSongs()
            try Task.checkCancellation()
            guard revision == requestRevision else { return }
            var snapshot = loadedSongs.map { song in
                var song = song
                song.isStarred = true
                return song
            }
            // A read started before a successful write must not undo it.
            let newerMutations = mutations.filter { $0.value.version > snapshotVersion }
            for mutation in newerMutations.values.sorted(by: { $0.version < $1.version }) {
                snapshot.removeAll { $0.id == mutation.song.id }
                if mutation.song.isStarred { snapshot.insert(mutation.song, at: 0) }
            }
            songs = snapshot
            favoriteIDs = Set(snapshot.map(\.id))
            mutations = newerMutations
            hasLoaded = true
        } catch is CancellationError {
            return
        } catch {
            guard revision == requestRevision else { return }
            errorMessage = "收藏加载失败：\(error.localizedDescription)"
        }
    }

    func isFavorite(songID: String, fallback: Bool = false) -> Bool {
        if let mutation = mutations[songID] { return mutation.song.isStarred }
        if hasLoaded {
            return favoriteIDs.contains(songID)
        }
        return fallback
    }

    func isUpdating(songID: String) -> Bool {
        updatingSongIDs.contains(songID)
    }

    func dismissError() { errorMessage = nil }

    @discardableResult
    func toggle(
        song: SubsonicSong,
        using client: SubsonicClient
    ) async -> Bool? {
        guard activeServerURL == LibraryIdentity.account(
            serverURL: client.baseURL.absoluteString, username: client.username
        ), updatingSongIDs.insert(song.id).inserted else {
            return nil
        }
        let requestRevision = revision
        defer {
            if revision == requestRevision { updatingSongIDs.remove(song.id) }
        }

        let currentlyFavorite = isFavorite(
            songID: song.id,
            fallback: song.isStarred
        )
        let shouldFavorite = !currentlyFavorite

        do {
            try await client.setFavorite(
                songID: song.id,
                isFavorite: shouldFavorite
            )
            try Task.checkCancellation()
            guard revision == requestRevision else { return nil }
            var updatedSong = song
            updatedSong.isStarred = shouldFavorite
            mutationVersion += 1
            mutations[song.id] = Mutation(song: updatedSong, version: mutationVersion)
            if shouldFavorite {
                replaceOrAppend(updatedSong)
                favoriteIDs.insert(song.id)
            } else {
                songs.removeAll { $0.id == song.id }
                favoriteIDs.remove(song.id)
            }
            errorMessage = nil
            return shouldFavorite
        } catch is CancellationError {
            return nil
        } catch {
            guard revision == requestRevision else { return nil }
            errorMessage = "收藏操作失败：\(error.localizedDescription)"
            return nil
        }
    }

    private func replaceOrAppend(_ song: SubsonicSong) {
        if let index = songs.firstIndex(where: { $0.id == song.id }) {
            songs[index] = song
        } else {
            songs.insert(song, at: 0)
        }
    }

    private static func normalizedServerURL(_ value: String) -> String {
        LibraryIdentity.normalizedKey(value)
    }
}
