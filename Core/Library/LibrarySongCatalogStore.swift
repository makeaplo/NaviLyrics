import Foundation
import Observation

/// Persistent per-account song catalog cache for local recommendations.
/// Reads and writes run off the main actor under Caches/ so switching tabs or
/// relaunching does not re-fetch every album from Navidrome.
@MainActor
@Observable
final class LibrarySongCatalogStore {
    static let maximumAge: TimeInterval = 24 * 60 * 60
    static let maximumIncrementalAlbumDelta = 20

    private nonisolated struct PersistedCatalog: Codable, Sendable {
        let account: String
        let albumsSignature: String
        let songs: [SubsonicSong]
        let songsByAlbumID: [String: [SubsonicSong]]
        let updatedAt: Date
    }

    private actor DiskPersistence {
        private let directory: URL

        init(directory: URL) {
            self.directory = directory
        }

        func load(for account: String) -> PersistedCatalog? {
            let url = fileURL(for: account)
            guard let data = try? Data(contentsOf: url),
                  let catalog = try? JSONDecoder().decode(PersistedCatalog.self, from: data),
                  catalog.account == account else {
                return nil
            }
            return catalog
        }

        func save(_ catalog: PersistedCatalog) {
            let url = fileURL(for: catalog.account)
            do {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true
                )
                let data = try JSONEncoder().encode(catalog)
                try data.write(to: url, options: .atomic)
            } catch {
                // Caches are opportunistic; disk write failure degrades gracefully.
            }
        }

        func remove(for account: String) {
            let url = fileURL(for: account)
            try? FileManager.default.removeItem(at: url)
        }

        func exists(for account: String) -> Bool {
            FileManager.default.fileExists(atPath: fileURL(for: account).path)
        }

        private func fileURL(for account: String) -> URL {
            let safeName = account.replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: ":", with: "_")
            return directory.appendingPathComponent("library-catalog-\(safeName).json")
        }
    }

    private let persistence: DiskPersistence
    let storageRootDirectory: URL
    private(set) var activeAccount = ""
    private(set) var hasCachedCatalog = false
    private var memoryCatalog: PersistedCatalog?

    init(directory: URL? = nil) {
        let baseDirectory: URL
        if let directory {
            baseDirectory = directory
        } else {
            let durable = PersistentStoragePaths.durableDirectory(
                subpath: "LibraryCatalog",
                excludeFromBackup: true
            )
            PersistentStoragePaths.migrateMatchingFiles(
                prefix: "library-catalog-",
                to: durable,
                excludeFromBackup: true
            )
            baseDirectory = durable
        }
        storageRootDirectory = baseDirectory
        persistence = DiskPersistence(directory: baseDirectory)
    }

    func activate(serverURL: String) {
        let normalized = LibraryIdentity.normalizedKey(serverURL)
        guard activeAccount != normalized else { return }
        activeAccount = normalized
        memoryCatalog = nil
        hasCachedCatalog = false
        let persistence = persistence
        Task { [weak self] in
            let exists = await persistence.exists(for: normalized)
            guard let self, self.activeAccount == normalized else { return }
            self.hasCachedCatalog = exists || self.memoryCatalog != nil
        }
    }

    func availableSongs(for account: String) -> [SubsonicSong] {
        guard !account.isEmpty, activeAccount == account, memoryCatalog?.account == account else { return [] }
        return memoryCatalog?.songs ?? []
    }

    func deactivate() {
        activeAccount = ""
        memoryCatalog = nil
        hasCachedCatalog = false
    }

    func clearCurrentAccount() {
        let account = activeAccount
        memoryCatalog = nil
        hasCachedCatalog = false
        guard !account.isEmpty else { return }
        let persistence = persistence
        Task {
            await persistence.remove(for: account)
        }
    }

    /// Resolves candidate library songs for recommendations:
    /// 1. Fresh full cache hit -> 0 network requests.
    /// 2. Small album delta against per-album cache -> incremental `getAlbum` for missing albums only.
    /// 3. Cold load / large delta / forced refresh -> `search3(query: "")` bulk fast path,
    ///    falling back to bounded-concurrency `getAlbum`.
    func songs(
        for albums: [SubsonicAlbum],
        using client: SubsonicClient,
        force: Bool = false,
        now: Date = Date(),
        onProgress: @MainActor (Int, Int) -> Void = { _, _ in }
    ) async throws -> [SubsonicSong] {
        var seenAlbumIDs: Set<String> = []
        let uniqueAlbums = albums.filter { seenAlbumIDs.insert($0.id).inserted }
        guard !uniqueAlbums.isEmpty else { return [] }

        let account = activeAccount
        let signature = Self.signature(for: uniqueAlbums)

        var existingCatalog: PersistedCatalog?
        if !force, !account.isEmpty {
            if let memoryCatalog, memoryCatalog.account == account {
                existingCatalog = memoryCatalog
            } else if let diskCatalog = await persistence.load(for: account) {
                try Task.checkCancellation()
                if activeAccount == account {
                    memoryCatalog = diskCatalog
                    hasCachedCatalog = true
                }
                existingCatalog = diskCatalog
            }
        }

        if !force,
           let cached = existingCatalog,
           cached.albumsSignature == signature,
           Self.isFresh(cached.updatedAt, relativeTo: now),
           !cached.songs.isEmpty {
            return cached.songs
        }

        // Incremental path: if we already have a per-album map and only a few new albums arrived,
        // fetch just those albums instead of scanning the entire library again.
        if !force,
           let cached = existingCatalog,
           !cached.songsByAlbumID.isEmpty,
           Self.isFresh(cached.updatedAt, relativeTo: now) {
            let missingAlbums = uniqueAlbums.filter { cached.songsByAlbumID[$0.id] == nil }
            if missingAlbums.isEmpty {
                let merged = Self.orderedUniqueSongs(
                    for: uniqueAlbums,
                    from: cached.songsByAlbumID
                )
                if !merged.isEmpty {
                    let updated = PersistedCatalog(
                        account: account,
                        albumsSignature: signature,
                        songs: merged,
                        songsByAlbumID: Self.pruned(
                            cached.songsByAlbumID,
                            keeping: uniqueAlbums
                        ),
                        updatedAt: now
                    )
                    store(updated, for: account)
                    return merged
                }
            } else if missingAlbums.count <= Self.maximumIncrementalAlbumDelta {
                let fetchedByAlbum = try await fetchSongsByAlbum(
                    missingAlbums,
                    using: client,
                    onProgress: onProgress
                )
                try Task.checkCancellation()
                var mergedMap = Self.pruned(cached.songsByAlbumID, keeping: uniqueAlbums)
                for (albumID, albumSongs) in fetchedByAlbum {
                    mergedMap[albumID] = albumSongs
                }
                let mergedSongs = Self.orderedUniqueSongs(
                    for: uniqueAlbums,
                    from: mergedMap
                )
                let updated = PersistedCatalog(
                    account: account,
                    albumsSignature: signature,
                    songs: mergedSongs,
                    songsByAlbumID: mergedMap,
                    updatedAt: now
                )
                store(updated, for: account)
                return mergedSongs
            }
        }

        // Fast path: OpenSubsonic / Navidrome bulk song listing via `search3(query: "")`.
        if let bulkSongs = try await client.bulkLibrarySongs(onProgress: { loadedCount in
            onProgress(loadedCount, 0)
        }), !bulkSongs.isEmpty {
            try Task.checkCancellation()
            let updated = PersistedCatalog(
                account: account,
                albumsSignature: signature,
                songs: bulkSongs,
                songsByAlbumID: [:],
                updatedAt: now
            )
            store(updated, for: account)
            return bulkSongs
        }

        // Fallback: bounded-concurrency `getAlbum` aggregation, cached per album for future deltas.
        let fetchedByAlbum = try await fetchSongsByAlbum(
            uniqueAlbums,
            using: client,
            onProgress: onProgress
        )
        try Task.checkCancellation()
        let orderedSongs = Self.orderedUniqueSongs(
            for: uniqueAlbums,
            from: fetchedByAlbum
        )
        let updated = PersistedCatalog(
            account: account,
            albumsSignature: signature,
            songs: orderedSongs,
            songsByAlbumID: fetchedByAlbum,
            updatedAt: now
        )
        store(updated, for: account)
        return orderedSongs
    }

    private func fetchSongsByAlbum(
        _ albums: [SubsonicAlbum],
        using client: SubsonicClient,
        onProgress: @MainActor (Int, Int) -> Void
    ) async throws -> [String: [SubsonicSong]] {
        guard !albums.isEmpty else { return [:] }
        if client.isDemoMode {
            let allSongs = try await client.librarySongs(from: albums, onProgress: onProgress)
            var grouped: [String: [SubsonicSong]] = [:]
            for album in albums {
                grouped[album.id] = allSongs.filter { $0.album == album.title }
            }
            return grouped
        }
        return try await withThrowingTaskGroup(of: (String, [SubsonicSong]).self) { group in
            var next = 0
            var completed = 0
            var results: [String: [SubsonicSong]] = [:]
            for index in 0..<min(4, albums.count) {
                let id = albums[index].id
                group.addTask {
                    try Task.checkCancellation()
                    return (id, try await client.songs(inAlbum: id))
                }
                next += 1
            }
            while let (albumID, songs) = try await group.next() {
                try Task.checkCancellation()
                results[albumID] = songs
                completed += 1
                onProgress(completed, albums.count)
                if next < albums.count {
                    let id = albums[next].id
                    group.addTask {
                        try Task.checkCancellation()
                        return (id, try await client.songs(inAlbum: id))
                    }
                    next += 1
                }
            }
            return results
        }
    }

    private func store(_ catalog: PersistedCatalog, for account: String) {
        guard !account.isEmpty, activeAccount == account else { return }
        memoryCatalog = catalog
        hasCachedCatalog = true
        let persistence = persistence
        Task {
            await persistence.save(catalog)
        }
    }

    private static func signature(for albums: [SubsonicAlbum]) -> String {
        albums.map(\.id).joined(separator: ",")
    }

    private static func isFresh(_ updatedAt: Date, relativeTo now: Date) -> Bool {
        let age = now.timeIntervalSince(updatedAt)
        return age >= 0 && age < maximumAge
    }

    private static func pruned(
        _ map: [String: [SubsonicSong]],
        keeping albums: [SubsonicAlbum]
    ) -> [String: [SubsonicSong]] {
        let validIDs = Set(albums.map(\.id))
        return map.filter { validIDs.contains($0.key) }
    }

    private static func orderedUniqueSongs(
        for albums: [SubsonicAlbum],
        from map: [String: [SubsonicSong]]
    ) -> [SubsonicSong] {
        var seenSongIDs: Set<String> = []
        var result: [SubsonicSong] = []
        for album in albums {
            for song in map[album.id] ?? [] where seenSongIDs.insert(song.id).inserted {
                result.append(song)
            }
        }
        return result
    }
}
