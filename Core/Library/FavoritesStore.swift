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
    @ObservationIgnored var onChange: (() -> Void)?

    private var revision = UUID()
    private var refreshTask: Task<Void, Never>?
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
        refreshTask?.cancel()
        refreshTask = nil
        isLoading = false
        activeServerURL = normalizedURL
        songs = []
        hasLoaded = false
        errorMessage = nil
        updatingSongIDs = []
        mutations = [:]
        favoriteIDs = []
        mutationVersion = 0
        onChange?()
    }

    func deactivate() {
        revision = UUID()
        refreshTask?.cancel()
        refreshTask = nil
        activeServerURL = ""
        songs = []
        isLoading = false
        hasLoaded = false
        errorMessage = nil
        updatingSongIDs = []
        mutations = [:]
        favoriteIDs = []
        mutationVersion = 0
        onChange?()
    }

    func refresh(using client: SubsonicClient) async {
        guard activeServerURL == client.accountIdentity else { return }

        if let existing = refreshTask {
            await existing.value
            return
        }

        let requestRevision = revision
        let snapshotVersion = mutationVersion

        isLoading = true
        errorMessage = nil

        // Run the fetch in a store-owned task so rapid tab switches do not abort an
        // in-flight favorites sync or surface transient URLError(.cancelled) banners.
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.revision == requestRevision {
                    self.isLoading = false
                    self.refreshTask = nil
                }
            }

            do {
                let loadedSongs = try await client.starredSongs()
                try Task.checkCancellation()
                guard self.revision == requestRevision else { return }
                var snapshot = loadedSongs.map { song in
                    var song = song
                    song.isStarred = true
                    return song
                }
                // A read started before a successful write must not undo it.
                let newerMutations = self.mutations.filter { $0.value.version > snapshotVersion }
                for mutation in newerMutations.values.sorted(by: { $0.version < $1.version }) {
                    snapshot.removeAll { $0.id == mutation.song.id }
                    if mutation.song.isStarred { snapshot.insert(mutation.song, at: 0) }
                }
                self.songs = snapshot
                self.favoriteIDs = Set(snapshot.map(\.id))
                self.mutations = newerMutations
                self.hasLoaded = true
                self.onChange?()
            } catch {
                if error.isRequestCancellation {
                    return
                }
                guard self.revision == requestRevision else { return }
                self.errorMessage = "收藏加载失败：\(error.localizedDescription)"
            }
        }
        refreshTask = task
        await task.value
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
        nowPlayingSong song: NowPlayingSong,
        using client: SubsonicClient
    ) async -> Bool? {
        let shouldFavorite = !isFavorite(songID: song.id)
        return await setFavorite(
            nowPlayingSong: song,
            isFavorite: shouldFavorite,
            using: client
        )
    }

    @discardableResult
    func setFavorite(
        nowPlayingSong song: NowPlayingSong,
        isFavorite shouldFavorite: Bool,
        using client: SubsonicClient
    ) async -> Bool? {
        let subsonicSong = SubsonicSong(
            id: song.id,
            title: song.title,
            artist: song.artist,
            album: song.album,
            duration: song.duration,
            suffix: song.suffix,
            bitRate: song.bitRate,
            coverArt: song.artworkIdentifier,
            isStarred: isFavorite(songID: song.id),
            bpm: song.bpm,
            genre: song.genre,
            year: song.year,
            samplingRate: song.samplingRate,
            bitDepth: song.bitDepth,
            channelCount: song.channelCount
        )
        return await setFavorite(song: subsonicSong, isFavorite: shouldFavorite, using: client)
    }

    @discardableResult
    func toggle(
        song: SubsonicSong,
        using client: SubsonicClient
    ) async -> Bool? {
        let currentlyFavorite = isFavorite(
            songID: song.id,
            fallback: song.isStarred
        )
        return await setFavorite(song: song, isFavorite: !currentlyFavorite, using: client)
    }

    @discardableResult
    func setFavorite(
        song: SubsonicSong,
        isFavorite shouldFavorite: Bool,
        using client: SubsonicClient
    ) async -> Bool? {
        guard activeServerURL == client.accountIdentity,
              updatingSongIDs.insert(song.id).inserted else {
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
        // Idempotent guard: an explicit remote command (e.g. Lock Screen / CarPlay / Siri
        // requesting "favorite" when already favorited) must never accidentally unfavorite.
        if currentlyFavorite == shouldFavorite {
            onChange?()
            return shouldFavorite
        }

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
            onChange?()
            return shouldFavorite
        } catch {
            if error.isRequestCancellation {
                onChange?()
                return nil
            }
            guard revision == requestRevision else { return nil }
            errorMessage = "收藏操作失败：\(error.localizedDescription)"
            onChange?()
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
