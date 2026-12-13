import Foundation

nonisolated struct RadioSelectionResult: Sendable {
    let songs: [SubsonicSong]
    let engine: String
}

@MainActor
enum RadioPlanner {
    static func choose(
        from catalog: [SubsonicSong], seed: NowPlayingSong?, recent: [NowPlayingSong],
        avoiding: Set<String>, behavior: PlaybackBehaviorStore, favorites: [SubsonicSong],
        settings: AppSettings, session: NavidromeSession, limit: Int
    ) async -> [SubsonicSong] {
        await chooseWithMetadata(
            from: catalog, seed: seed, recent: recent, avoiding: avoiding,
            behavior: behavior, favorites: favorites, settings: settings, session: session, limit: limit
        ).songs
    }

    static func chooseWithMetadata(
        from catalog: [SubsonicSong], seed: NowPlayingSong?, recent: [NowPlayingSong],
        avoiding: Set<String>, behavior: PlaybackBehaviorStore, favorites: [SubsonicSong],
        settings: AppSettings, session: NavidromeSession, limit: Int,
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
            museSnapshot: museSnapshot
        )
        let ranked = try? await PersonalizedRecommendationEngine.recommendInBackground(
            songs: catalog, behavior: behavior.items, favorites: favorites,
            timeOfDayProfile: behavior.listeningProfile(), excludedSongIDs: behavior.mutedIDs(),
            radio: context, limit: limit
        )
        guard !Task.isCancelled, session.activeLibraryIdentifier == account,
              behavior.activeServerURL == account, let ranked else {
            return RadioSelectionResult(songs: [], engine: usedEngine)
        }
        let muted = behavior.mutedIDs()
        let selected = ranked.map(\.song).filter { !muted.contains($0.id) }
        if let configuration, !selected.isEmpty {
            cache.schedule(songs: selected, configuration: configuration) { [weak settings, weak session] in
                guard let settings, let session else { return false }
                return session.activeLibraryIdentifier == account && !session.isDemoMode
                    && settings.aiRadioAnalysis && settings.aiConfiguration == configuration
                    && NetworkPathMonitor.shared.isWiFi
            }
        }
        return RadioSelectionResult(songs: selected, engine: usedEngine)
    }
}
