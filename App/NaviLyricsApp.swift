import SwiftUI

@main
struct NaviLyricsApp: App {
    @State private var settings: AppSettings
    @State private var player: PlayerStore
    @State private var session: NavidromeSession
    @State private var history: ListeningHistoryStore
    @State private var behavior: PlaybackBehaviorStore
    @State private var favorites: FavoritesStore
    @State private var recommendationCache = PersonalizedRecommendationCache()
    @State private var catalog: LibrarySongCatalogStore
    @State private var sleepTimer: SleepTimerController
    @State private var scrobbleSync: ScrobbleSyncStore
    @State private var analyticsReporter: AnalyticsReporter

    init() {
        let settings = AppSettings()
        let player = PlayerStore()
        let session = NavidromeSession()
        let history = ListeningHistoryStore()
        let behavior = PlaybackBehaviorStore()
        let favorites = FavoritesStore()
        let catalog = LibrarySongCatalogStore()
        let sleepTimer = SleepTimerController()
        let scrobbleSync = ScrobbleSyncStore()
        let analyticsReporter = AnalyticsReporter()

        sleepTimer.onTimerExpired = { [weak player] in
            player?.pause()
        }
        player.shouldPauseOnTrackEnd = { [weak sleepTimer] in
            sleepTimer?.consumeEndOfTrackStopIfNeeded() ?? false
        }
        player.isEndOfTrackSleepTimerActive = { [weak sleepTimer] in
            sleepTimer?.isEndOfCurrentTrack ?? false
        }
        player.streamingPolicyProvider = { [weak settings] in
            let isCellular = NetworkPathMonitor.shared.isCellular
            let quality = settings?.cellularStreamingQuality ?? .originalLossless
            let pausePrefetch = settings?.pauseFLACPrefetchOnCellular ?? true
            return (isCellular, quality, pausePrefetch)
        }
        player.crossfadePolicyProvider = { [weak settings] in
            (
                settings?.crossfadeOption ?? .off,
                settings?.skipCrossfadeForSameAlbum ?? true
            )
        }
        player.onListeningSessionFinished = { [weak session, weak settings, weak analyticsReporter] record in
            AnalyticsEventStore.shared.recordListeningSession(record)
            guard let settings, let analyticsReporter else { return }
            let activeURL = session?.client?.baseURL.absoluteString
            let isDemo = session?.isDemoMode ?? false
            Task { @MainActor in
                _ = await analyticsReporter.uploadIfEligible(
                    settings: settings,
                    activeServerURL: activeURL,
                    isDemoMode: isDemo,
                    trigger: "auto_session"
                )
            }
        }
        player.onPlaybackErrorReported = { [weak session, weak settings, weak analyticsReporter] message in
            AnalyticsEventStore.shared.trackUI(
                "playback_error",
                screen: "player",
                properties: ["summary": String(message.prefix(120))]
            )
            guard let settings, let analyticsReporter else { return }
            let activeURL = session?.client?.baseURL.absoluteString
            let isDemo = session?.isDemoMode ?? false
            Task { @MainActor in
                _ = await analyticsReporter.uploadIfEligible(
                    settings: settings,
                    activeServerURL: activeURL,
                    isDemoMode: isDemo,
                    trigger: "error_auto",
                    includeAllDiagnostics: true
                )
            }
        }
        player.onNowPlayingStarted = { [weak session, weak settings, weak scrobbleSync] song in
            guard let session,
                  session.status == .connected,
                  let client = session.client,
                  let settings else { return }
            scrobbleSync?.reportNowPlaying(
                songID: song.id,
                using: client,
                enabled: settings.scrobbleEnabled
            )
        }
        player.onPlaybackEvent = { [weak session, weak history, weak behavior, weak settings, weak scrobbleSync] event in
            guard let session, session.status == .connected else { return }
            let account = session.activeLibraryIdentifier
            history?.record(event, for: account)
            behavior?.record(event, for: account)
            if event.kind == .qualified,
               let client = session.client,
               let settings,
               let scrobbleSync {
                Task { @MainActor in
                    await scrobbleSync.submitPlay(
                        songID: event.song.id,
                        playedAt: event.playedAt,
                        accountKey: account,
                        using: client,
                        enabled: settings.scrobbleEnabled
                    )
                }
            }
        }
        player.onHeartbeatReplenishNeeded = { [weak session, weak catalog, weak settings, weak favorites] seed, recent, excludedIDs in
            guard let session,
                  session.status == .connected,
                  let client = session.client,
                  let catalog else {
                return []
            }
            let allSongs: [SubsonicSong]
            if session.isDemoMode {
                allSongs = client.demoPreviewSongs()
            } else {
                do {
                    allSongs = try await catalog.songs(for: session.albums, using: client)
                } catch {
                    return []
                }
            }
            guard !allSongs.isEmpty else { return [] }

            var selected: [SubsonicSong] = []
            var engine = "local_fallback"
            if !session.isDemoMode,
               let config = settings?.aiConfiguration {
                let service = DeepSeekCreativeService()
                if let aiPicked = try? await service.generateSmartRadio(
                    seedSong: seed,
                    recentSongs: recent,
                    excludingIDs: excludedIDs,
                    catalog: allSongs,
                    configuration: config,
                    count: 10
                ), !aiPicked.isEmpty {
                    selected = aiPicked
                    engine = "deepseek"
                }
            }

            if selected.isEmpty {
                let favoriteIDs = Set(favorites?.songs.map(\.id) ?? [])
                selected = HeartbeatFallbackSelector.selectNextSongs(
                    seedSong: seed,
                    recentSongs: recent,
                    excludingIDs: excludedIDs,
                    catalog: allSongs,
                    favoriteIDs: favoriteIDs,
                    count: 10
                )
            }

            AnalyticsEventStore.shared.trackUI(
                "heartbeat_mode_replenish",
                screen: "player",
                properties: [
                    "engine": engine,
                    "count": "\(selected.count)",
                    "seedSongID": seed.id,
                ]
            )
            return selected.map { client.makeNowPlayingSong(from: $0) }
        }
        NetworkPathMonitor.shared.onNetworkRouteChanged = { [weak session, weak player, weak settings, weak scrobbleSync, weak analyticsReporter] in
            guard let session,
                  session.status == .connected,
                  let settings else { return }
            let account = session.activeLibraryIdentifier
            Task { @MainActor in
                let switched = await session.preferFastestServerIfConfigured(using: settings)
                if let client = session.client {
                    if switched {
                        player?.refreshQueueURLs(using: client)
                    }
                    if let scrobbleSync {
                        await scrobbleSync.flushPending(
                            accountKey: account,
                            using: client,
                            enabled: settings.scrobbleEnabled
                        )
                    }
                }
                if let analyticsReporter {
                    _ = await analyticsReporter.uploadIfEligible(
                        settings: settings,
                        activeServerURL: session.client?.baseURL.absoluteString,
                        isDemoMode: session.isDemoMode,
                        trigger: switched ? "network_route_switched" : "network_restored"
                    )
                }
            }
        }

        _settings = State(initialValue: settings)
        _player = State(initialValue: player)
        _session = State(initialValue: session)
        _history = State(initialValue: history)
        _behavior = State(initialValue: behavior)
        _favorites = State(initialValue: favorites)
        _catalog = State(initialValue: catalog)
        _sleepTimer = State(initialValue: sleepTimer)
        _scrobbleSync = State(initialValue: scrobbleSync)
        _analyticsReporter = State(initialValue: analyticsReporter)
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
                .environment(sleepTimer)
                .environment(scrobbleSync)
                .environment(analyticsReporter)
        }
    }
}
