import Foundation

@MainActor
enum RadioPlanner {
    static func choose(
        from catalog: [SubsonicSong], seed: NowPlayingSong?, recent: [NowPlayingSong],
        avoiding: Set<String>, behavior: PlaybackBehaviorStore, favorites: [SubsonicSong],
        settings: AppSettings, session: NavidromeSession, limit: Int
    ) async -> [SubsonicSong] {
        let account = session.activeLibraryIdentifier
        guard !catalog.isEmpty, !account.isEmpty, behavior.activeServerURL == account else { return [] }
        let configuration = settings.aiRadioAnalysis && !session.isDemoMode ? settings.aiConfiguration : nil
        let cache = RadioTagStore.shared
        cache.activate(account: account, configuration: configuration)
        let context = RadioContext(seed: seed, recent: recent, avoidIDs: avoiding, tags: cache.tags())
        let ranked = try? await PersonalizedRecommendationEngine.recommendInBackground(
            songs: catalog, behavior: behavior.items, favorites: favorites,
            timeOfDayProfile: behavior.listeningProfile(), excludedSongIDs: behavior.mutedIDs(),
            radio: context, limit: limit
        )
        guard !Task.isCancelled, session.activeLibraryIdentifier == account,
              behavior.activeServerURL == account, let ranked else { return [] }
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
        return selected
    }
}
