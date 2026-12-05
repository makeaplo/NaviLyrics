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
    @State private var liveActivity: LiveActivityManager

    init() {
        let settings = AppSettings()
        let player = PlayerStore()
        let session = NavidromeSession()
        let history = ListeningHistoryStore()
        let behavior = PlaybackBehaviorStore()
        let liveActivity = LiveActivityManager()
        player.onPlaybackEvent = { [weak session, weak history, weak behavior] event in
            guard let session, session.status == .connected else { return }
            let account = session.activeLibraryIdentifier
            history?.record(event, for: account)
            behavior?.record(event, for: account)
        }
        player.onPlaybackStateTick = { [weak player, weak session, weak settings, weak liveActivity] in
            guard let player, let session, let settings, let liveActivity else { return }
            liveActivity.sync(player: player, session: session, settings: settings)
        }
        LiveActivityActionBridge.shared.handler = { [weak player] command in
            guard let player else { return }
            switch command {
            case .togglePlayPause:
                player.togglePlayPause()
            case .previousTrack:
                player.playPrevious()
            case .nextTrack:
                player.playNext()
            }
        }
        _settings = State(initialValue: settings)
        _player = State(initialValue: player)
        _session = State(initialValue: session)
        _history = State(initialValue: history)
        _behavior = State(initialValue: behavior)
        _liveActivity = State(initialValue: liveActivity)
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
                .environment(liveActivity)
        }
    }
}
