import SwiftUI

@main
struct NaviLyricsApp: App {
    @State private var settings: AppSettings
    @State private var player: PlayerStore
    @State private var session: NavidromeSession
    @State private var history: ListeningHistoryStore
    @State private var behavior: PlaybackBehaviorStore
    @State private var favorites = FavoritesStore()
    @State private var recommendationCache = PersonalizedRecommendationCache()
    @State private var catalog = LibrarySongCatalogStore()

    init() {
        let settings = AppSettings()
        let player = PlayerStore()
        let session = NavidromeSession()
        let history = ListeningHistoryStore()
        let behavior = PlaybackBehaviorStore()
        player.onPlaybackEvent = { [weak session, weak history, weak behavior] event in
            guard let session, session.status == .connected else { return }
            let account = session.activeLibraryIdentifier
            history?.record(event, for: account)
            behavior?.record(event, for: account)
        }
        _settings = State(initialValue: settings)
        _player = State(initialValue: player)
        _session = State(initialValue: session)
        _history = State(initialValue: history)
        _behavior = State(initialValue: behavior)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(settings)
                .environment(player)
                .environment(session)
                .environment(history)
                .environment(behavior)
                .environment(favorites)
                .environment(recommendationCache)
                .environment(catalog)
        }
    }
}
