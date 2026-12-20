import Foundation

nonisolated struct RadioSelectionResult: Sendable {
    let songs: [SubsonicSong]
    let engine: String
    let reasonsBySongID: [String: String]
    let averageBPM: Int?

    init(
        songs: [SubsonicSong],
        engine: String,
        reasonsBySongID: [String: String] = [:],
        averageBPM: Int? = nil
    ) {
        self.songs = songs
        self.engine = engine
        self.reasonsBySongID = reasonsBySongID
        self.averageBPM = averageBPM
    }
}

@MainActor
enum RadioPlanner {
    static func choose(
        from catalog: [SubsonicSong], seed: NowPlayingSong?, recent: [NowPlayingSong],
        avoiding: Set<String>, behavior: PlaybackBehaviorStore, favorites: [SubsonicSong],
        settings: AppSettings, session: NavidromeSession, limit: Int,
        steerMode: HeartbeatSteerMode = .flow
    ) async -> [SubsonicSong] {
        await chooseWithMetadata(
            from: catalog, seed: seed, recent: recent, avoiding: avoiding,
            behavior: behavior, favorites: favorites, settings: settings, session: session,
            limit: limit, steerMode: steerMode
        ).songs
    }

    static func chooseWithMetadata(
        from catalog: [SubsonicSong], seed: NowPlayingSong?, recent: [NowPlayingSong],
        avoiding: Set<String>, behavior: PlaybackBehaviorStore, favorites: [SubsonicSong],
        settings: AppSettings, session: NavidromeSession, limit: Int,
        steerMode: HeartbeatSteerMode = .flow,
        museStore: MuseFeatureStore = .shared
    ) async -> RadioSelectionResult {
        let account = session.activeLibraryIdentifier
        guard !catalog.isEmpty, !account.isEmpty, behavior.activeServerURL == account else {
            return RadioSelectionResult(songs: [], engine: RadioContext.version)
        }
        let configuration = settings.aiRadioAnalysis && !session.isDemoMode ? settings.aiConfiguration : nil
        let cache = RadioTagStore.shared
        cache.activate(account: account, configuration: configuration)

        let rawMuseSnapshot: MuseFeatureSnapshot? = (settings.museAcousticRadioEnabled && !session.isDemoMode)
            ? museStore.currentSnapshot(for: account)
            : nil
        let hasUsableMuse = rawMuseSnapshot.map { snap in
            catalog.contains { snap.trustedFeature(for: $0) != nil }
        } ?? false
        let museSnapshot = hasUsableMuse ? rawMuseSnapshot : nil
        let usedEngine = museSnapshot != nil ? RadioContext.acousticVersion : RadioContext.version

        let context = RadioContext(
            seed: seed,
            recent: recent,
            avoidIDs: avoiding,
            tags: cache.tags(),
            museSnapshot: museSnapshot,
            steerMode: steerMode
        )
        let timeProfile = behavior.listeningProfile(
            sessions: AnalyticsEventStore.shared.archivedListeningSessions
        )
        let ranked = try? await PersonalizedRecommendationEngine.recommendInBackground(
            songs: catalog, behavior: behavior.items, favorites: favorites,
            timeOfDayProfile: timeProfile, excludedSongIDs: behavior.mutedIDs(),
            radio: context, limit: limit
        )
        guard !Task.isCancelled, session.activeLibraryIdentifier == account,
              behavior.activeServerURL == account, let ranked else {
            return RadioSelectionResult(songs: [], engine: usedEngine)
        }
        let muted = behavior.mutedIDs()
        let filteredRanked = ranked.filter { !muted.contains($0.song.id) }
        let selected = filteredRanked.map(\.song)

        let now = Date()
        let behaviorByID = Dictionary(uniqueKeysWithValues: behavior.items.map { ($0.id, $0) })
        let favoriteIDs = Set(favorites.map(\.id))
        let seedFeature = seed.flatMap { museSnapshot?.trustedFeature(for: $0) }
        var reasonsBySongID: [String: String] = [:]
        var bpmSamples: [Double] = []
        for rec in filteredRanked {
            let feature = museSnapshot?.trustedFeature(for: rec.song)
            if let bpm = feature?.bpm ?? rec.song.bpm.map(Double.init), (30...260).contains(bpm) {
                bpmSamples.append(bpm)
            }
            let sim: Double? = {
                guard let seedFeature, let feature, let museSnapshot else { return nil }
                return museSnapshot.cosineSimilarity(from: seedFeature, to: feature)
            }()
            reasonsBySongID[rec.song.id] = RadioContext.acousticReasonBadge(
                for: rec.song,
                feature: feature,
                similarity: sim,
                steerMode: steerMode,
                summary: behaviorByID[rec.song.id],
                isFavorite: favoriteIDs.contains(rec.song.id),
                fallbackReason: rec.reason,
                now: now
            )
        }
        let avgBPM: Int? = bpmSamples.isEmpty
            ? nil
            : Int((bpmSamples.reduce(0, +) / Double(bpmSamples.count)).rounded())

        // local-v3 uses local AudioMuse embeddings and never consumes RadioTagStore tags;
        // only schedule background DeepSeek tagging as a fallback when AudioMuse is unavailable.
        if museSnapshot == nil, let configuration, !selected.isEmpty {
            cache.schedule(songs: selected, configuration: configuration) { [weak settings, weak session] in
                guard let settings, let session else { return false }
                return session.activeLibraryIdentifier == account && !session.isDemoMode
                    && settings.aiRadioAnalysis && settings.aiConfiguration == configuration
                    && NetworkPathMonitor.shared.isWiFi
            }
        }
        return RadioSelectionResult(
            songs: selected,
            engine: usedEngine,
            reasonsBySongID: reasonsBySongID,
            averageBPM: avgBPM
        )
    }
}
