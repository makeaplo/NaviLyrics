import Foundation

/// Persists playback modes, credential-free queue snapshots, and lightweight
/// background progress cursors scoped by account identity.
@MainActor
final class PlaybackPersistenceStore {
    struct RestoredSnapshot {
        let queue: [NowPlayingSong]
        let queueEntryIDs: [UUID]
        let originalQueue: [(entryID: UUID, song: NowPlayingSong)]
        let queueIndex: Int
        let progress: TimeInterval
        let queueRevision: String
        let source: PlaybackSourceContext
        let recommendedEntryIDs: Set<UUID>
        let explicitManualEntryIDs: Set<UUID>
        let entryAttributionByID: [UUID: QueueEntryAttribution]
        let heartbeatPausedAfterClear: Bool
    }

    private nonisolated struct PersistedSong: Codable, Sendable {
        let id: String
        let title: String
        let artist: String
        let album: String
        let duration: TimeInterval
        let artworkIdentifier: String?
        let suffix: String?
        let bitRate: Int?
        let bpm: Int?
        let genre: String?
        let year: Int?
        let samplingRate: Int?
        let bitDepth: Int?
        let channelCount: Int?

        init(song: NowPlayingSong, resolvedDuration: TimeInterval? = nil) {
            id = song.id
            title = song.title
            artist = song.artist
            album = song.album
            let value = resolvedDuration ?? song.duration
            duration = value.isFinite ? max(value, 0) : 0
            artworkIdentifier = song.artworkIdentifier
            suffix = song.suffix
            bitRate = song.bitRate
            bpm = song.bpm
            genre = song.genre
            year = song.year
            samplingRate = song.samplingRate
            bitDepth = song.bitDepth
            channelCount = song.channelCount
        }

        @MainActor
        func makeNowPlayingSong(
            using client: SubsonicClient
        ) -> NowPlayingSong {
            NowPlayingSong(
                id: id,
                title: title,
                artist: artist,
                album: album,
                duration: duration,
                streamURL: client.streamURL(songID: id),
                artworkURL: client.coverURL(
                    coverArt: artworkIdentifier,
                    size: 900
                ),
                artworkIdentifier: artworkIdentifier,
                suffix: suffix,
                bitRate: bitRate,
                bpm: bpm,
                genre: genre,
                year: year,
                samplingRate: samplingRate,
                bitDepth: bitDepth,
                channelCount: channelCount
            )
        }
    }

    private nonisolated struct PersistedPlaybackState: Codable, Sendable {
        let serverURL: String
        let queue: [PersistedSong]
        let queueIndex: Int
        let progress: TimeInterval
        let queueRevision: String?
        let queueEntryIDs: [UUID]?
        let originalQueue: [PersistedSong]?
        let originalQueueEntryIDs: [UUID]?
        // Optional for snapshots saved before queue provenance was tracked.
        let source: String?
        let recommendedEntryIDs: Set<UUID>?
        let explicitManualEntryIDs: Set<UUID>?
        let entryAttributionByID: [String: QueueEntryAttribution]?
        let heartbeatPausedAfterClear: Bool?
    }

    private nonisolated struct PersistedPlaybackCursor: Codable, Sendable {
        let serverURL: String
        let queueRevision: String
        let queueIndex: Int
        let progress: TimeInterval
    }

    private nonisolated struct ThreadSafeDefaults: @unchecked Sendable {
        let value: UserDefaults
    }

    private static let playbackStateKey = "lastPlaybackState.v3."
    private static let playbackCursorKey = "lastPlaybackCursor.v1."
    private static let repeatModeKey = "playback.repeatMode"
    private static let shuffleEnabledKey = "playback.isShuffleEnabled"
    private static let heartbeatModeKey = "playback.isHeartbeatModeEnabled"
    private static let cursorPersistenceQueue = DispatchQueue(
        label: "com.makeapp.NaviLyrics.playback-cursor",
        qos: .utility
    )

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func loadRepeatMode() -> RepeatMode {
        guard let raw = defaults.string(forKey: Self.repeatModeKey),
              let mode = RepeatMode(rawValue: raw) else {
            return .off
        }
        return mode
    }

    func saveRepeatMode(_ mode: RepeatMode) {
        defaults.set(mode.rawValue, forKey: Self.repeatModeKey)
    }

    func loadShuffleEnabled() -> Bool {
        defaults.bool(forKey: Self.shuffleEnabledKey)
    }

    func saveShuffleEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.shuffleEnabledKey)
    }

    func loadHeartbeatModeEnabled() -> Bool {
        defaults.bool(forKey: Self.heartbeatModeKey)
    }

    func saveHeartbeatModeEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.heartbeatModeKey)
    }

    func loadRestoredState(
        for normalizedAccount: String,
        using client: SubsonicClient
    ) -> RestoredSnapshot? {
        guard let data = defaults.data(forKey: Self.playbackStateKey + normalizedAccount),
              let state = try? JSONDecoder().decode(PersistedPlaybackState.self, from: data),
              state.serverURL == normalizedAccount,
              state.queue.indices.contains(state.queueIndex) else {
            return nil
        }

        var resolvedIndex = state.queueIndex
        var resolvedProgress = state.progress
        if let stateRevision = state.queueRevision,
           let cursorData = defaults.data(forKey: Self.playbackCursorKey + normalizedAccount),
           let cursor = try? JSONDecoder().decode(PersistedPlaybackCursor.self, from: cursorData),
           cursor.serverURL == normalizedAccount,
           cursor.queueRevision == stateRevision,
           state.queue.indices.contains(cursor.queueIndex) {
            resolvedIndex = cursor.queueIndex
            resolvedProgress = cursor.progress
        }

        let restoredQueue = state.queue.map { $0.makeNowPlayingSong(using: client) }
        guard restoredQueue.indices.contains(resolvedIndex) else { return nil }
        let restoredEntryIDs: [UUID] = {
            if let ids = state.queueEntryIDs, ids.count == restoredQueue.count {
                return ids
            }
            return restoredQueue.map { _ in UUID() }
        }()
        let restoredOriginalQueue: [(entryID: UUID, song: NowPlayingSong)] = {
            guard let persistedOriginal = state.originalQueue,
                  !persistedOriginal.isEmpty else {
                return []
            }
            let songs = persistedOriginal.map { $0.makeNowPlayingSong(using: client) }
            let ids: [UUID]
            if let persistedIDs = state.originalQueueEntryIDs,
               persistedIDs.count == songs.count {
                ids = persistedIDs
            } else {
                ids = songs.map { _ in UUID() }
            }
            return zip(ids, songs).map { (entryID: $0, song: $1) }
        }()
        let resolvedSource = state.source.flatMap(PlaybackSourceContext.init(rawValue:)) ?? .restore
        let restoredRecommended = (state.recommendedEntryIDs ?? []).intersection(restoredEntryIDs)
        let restoredExplicitManual: Set<UUID> = {
            if let saved = state.explicitManualEntryIDs {
                return saved.intersection(restoredEntryIDs)
            }
            // Legacy snapshots saved before explicitManualEntryIDs existed:
            // in a Heartbeat queue, any non-recommended entry was manually inserted/moved.
            if resolvedSource == .heartbeatMode, !restoredRecommended.isEmpty {
                return Set(restoredEntryIDs).subtracting(restoredRecommended)
            }
            return []
        }()
        let restoredEntrySet = Set(restoredEntryIDs)
        var restoredAttribution: [UUID: QueueEntryAttribution] = [:]
        if let rawAttr = state.entryAttributionByID {
            for (key, value) in rawAttr {
                if let uuid = UUID(uuidString: key), restoredEntrySet.contains(uuid) {
                    restoredAttribution[uuid] = value
                }
            }
        }
        return RestoredSnapshot(
            queue: restoredQueue,
            queueEntryIDs: restoredEntryIDs,
            originalQueue: restoredOriginalQueue,
            queueIndex: resolvedIndex,
            progress: resolvedProgress.isFinite ? resolvedProgress : 0,
            queueRevision: state.queueRevision ?? UUID().uuidString,
            source: resolvedSource,
            recommendedEntryIDs: restoredRecommended,
            explicitManualEntryIDs: restoredExplicitManual,
            entryAttributionByID: restoredAttribution,
            heartbeatPausedAfterClear: state.heartbeatPausedAfterClear ?? false
        )
    }

    func saveSnapshot(
        account: String,
        queue: [NowPlayingSong],
        queueEntryIDs: [UUID] = [],
        originalQueue: [(entryID: UUID, song: NowPlayingSong)] = [],
        queueIndex: Int,
        resolvedDuration: TimeInterval,
        progress: TimeInterval,
        queueRevision: String,
        source: PlaybackSourceContext = .restore,
        recommendedEntryIDs: Set<UUID> = [],
        explicitManualEntryIDs: Set<UUID> = [],
        entryAttributionByID: [UUID: QueueEntryAttribution] = [:],
        heartbeatPausedAfterClear: Bool = false
    ) {
        let persistedOriginal: [PersistedSong]? = originalQueue.isEmpty
            ? nil
            : originalQueue.map { PersistedSong(song: $0.song) }
        let persistedOriginalIDs: [UUID]? = originalQueue.isEmpty
            ? nil
            : originalQueue.map(\.entryID)
        let persistedAttribution: [String: QueueEntryAttribution]? = entryAttributionByID.isEmpty
            ? nil
            : Dictionary(
                uniqueKeysWithValues: entryAttributionByID.map { ($0.key.uuidString, $0.value) }
            )
        let state = PersistedPlaybackState(
            serverURL: account,
            queue: queue.enumerated().map { index, song in
                PersistedSong(
                    song: song,
                    resolvedDuration: index == queueIndex ? resolvedDuration : nil
                )
            },
            queueIndex: queueIndex,
            progress: progress,
            queueRevision: queueRevision,
            queueEntryIDs: queueEntryIDs.count == queue.count ? queueEntryIDs : nil,
            originalQueue: persistedOriginal,
            originalQueueEntryIDs: persistedOriginalIDs,
            source: source.rawValue,
            recommendedEntryIDs: recommendedEntryIDs,
            explicitManualEntryIDs: explicitManualEntryIDs,
            entryAttributionByID: persistedAttribution,
            heartbeatPausedAfterClear: heartbeatPausedAfterClear
        )
        guard let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: Self.playbackStateKey + account)
        defaults.removeObject(forKey: Self.playbackCursorKey + account)
    }

    func saveCursorAsync(
        account: String,
        queueRevision: String,
        queueIndex: Int,
        progress: TimeInterval
    ) {
        let cursor = PersistedPlaybackCursor(
            serverURL: account,
            queueRevision: queueRevision,
            queueIndex: queueIndex,
            progress: progress
        )
        let cursorKey = Self.playbackCursorKey + account
        let defaultsBox = ThreadSafeDefaults(value: defaults)
        Self.cursorPersistenceQueue.async {
            guard let data = try? JSONEncoder().encode(cursor) else { return }
            defaultsBox.value.set(data, forKey: cursorKey)
        }
    }

    func clear(for account: String) {
        defaults.removeObject(forKey: Self.playbackStateKey + account)
        defaults.removeObject(forKey: Self.playbackCursorKey + account)
    }
}
