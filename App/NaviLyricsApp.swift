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
    @State private var aiBatchCoordinator = AIBatchEnrichmentCoordinator()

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
        player.isRemoteRouteProvider = { [weak session] in
            session?.isUsingRemoteRoute ?? false
        }
        player.onTransientNetworkFailure = { [weak session, weak settings] in
            guard let session,
                  session.status == .connected,
                  !session.isDemoMode,
                  let settings else { return nil }
            _ = await session.preferFastestServerIfConfigured(using: settings)
            return session.client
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
        let lockScreenLyrics = LockScreenLyricsCoordinator.shared
        lockScreenLyrics.onLyricsReady = { [weak player] in
            player?.refreshNowPlayingInfo()
        }
        NaviLyricsStore.onLyricsLoaded = { songID, lines in
            lockScreenLyrics.applyExternalLyricsUpdate(songID: songID, lines: lines)
        }
        favorites.onChange = { [weak player] in
            player?.syncFavoriteRemoteState()
        }
        player.isFavoriteProvider = { [weak favorites] songID in
            favorites?.isFavorite(songID: songID) ?? false
        }
        player.onSetFavoriteRequested = { [weak player, weak session, weak favorites] song, shouldFavorite in
            guard let session,
                  session.status == .connected,
                  let client = session.client,
                  let favorites else {
                player?.syncFavoriteRemoteState()
                return
            }
            let wasFavorite = favorites.isFavorite(songID: song.id)
            Task { @MainActor in
                let result = await favorites.setFavorite(
                    nowPlayingSong: song,
                    isFavorite: shouldFavorite,
                    using: client
                )
                // Always sync remote state back (reverts lock-screen button if network failed).
                player?.syncFavoriteRemoteState()
                if let liked = result, liked != wasFavorite, !session.isDemoMode, let player {
                    AnalyticsEventStore.shared.trackUI(
                        "recommendation_feedback",
                        screen: "lock_screen",
                        properties: player.recommendationFeedbackProperties(
                            songID: song.id,
                            action: liked ? "favorite" : "unfavorite"
                        )
                    )
                }
            }
        }
        player.lockScreenLyricSubtitleProvider = { [weak settings] song, elapsed in
            lockScreenLyrics.subtitle(
                for: song.id,
                at: elapsed,
                enabled: settings?.lockScreenLyricsEnabled ?? false,
                advanceTime: settings?.effectiveLyricsAdvanceTime ?? 0
            )
        }
        player.onCurrentSongChanged = { [weak session, weak settings, weak player] song in
            player?.syncFavoriteRemoteState()
            lockScreenLyrics.updateTrack(
                song,
                client: session?.client,
                enabled: settings?.lockScreenLyricsEnabled ?? false,
                allowsExternalFallback: settings?.onlineLyricsFallbackEnabled ?? true
            )
        }
        settings.onLockScreenLyricsChanged = { [weak session, weak settings, weak player] in
            lockScreenLyrics.updateTrack(
                player?.currentSong,
                client: session?.client,
                enabled: settings?.lockScreenLyricsEnabled ?? false,
                allowsExternalFallback: settings?.onlineLyricsFallbackEnabled ?? true
            )
            player?.refreshNowPlayingInfo()
        }
        player.onNowPlayingStarted = { [weak session, weak settings, weak scrobbleSync] song in
            guard let session,
                  session.status == .connected,
                  let client = session.client,
                  let settings else { return }
            lockScreenLyrics.updateTrack(
                song,
                client: client,
                enabled: settings.lockScreenLyricsEnabled,
                allowsExternalFallback: settings.onlineLyricsFallbackEnabled
            )
            scrobbleSync?.reportNowPlaying(
                songID: song.id,
                using: client,
                enabled: settings.scrobbleEnabled
            )
        }
        player.onPlaybackEvent = { [weak player, weak session, weak history, weak behavior, weak settings, weak scrobbleSync] event in
            guard let session, session.status == .connected else { return }
            let account = session.activeLibraryIdentifier
            history?.record(event, for: account)
            behavior?.record(event, for: account)
            if !session.isDemoMode, var fields = player?.recommendationAttribution {
                fields["songID"] = event.song.id
                fields["outcome"] = event.kind.rawValue
                if fields["engine"] == nil {
                    fields["engine"] = player?.activeRecommendationEngine ?? RadioContext.version
                }
                AnalyticsEventStore.shared.trackUI("recommendation_outcome", screen: "player", properties: fields)
            }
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
        player.onHeartbeatReplenishNeeded = { [weak player, weak session, weak catalog, weak settings, weak favorites, weak behavior] seed, recent, excludedIDs in
            guard let session, session.status == .connected, let client = session.client,
                  let catalog, let behavior, let settings else { return [] }
            let account = session.activeLibraryIdentifier
            let starred = favorites?.activeServerURL == account ? (favorites?.songs ?? []) : []
            var songs = session.isDemoMode ? client.demoPreviewSongs() : catalog.availableSongs(for: account)
            if songs.isEmpty {
                songs = (try? await catalog.songs(for: session.albums, using: client)) ?? []
            }
            guard !Task.isCancelled, session.activeLibraryIdentifier == account else { return [] }
            let steerMode = player?.heartbeatSteerMode ?? .flow
            let selection = await RadioPlanner.chooseWithMetadata(
                from: songs.isEmpty ? starred : songs, seed: seed, recent: recent, avoiding: excludedIDs,
                behavior: behavior, favorites: starred, settings: settings, session: session,
                limit: 12, steerMode: steerMode
            )
            guard !Task.isCancelled, session.activeLibraryIdentifier == account,
                  let currentClient = session.client else { return [] }
            player?.activeRecommendationEngine = selection.engine
            player?.updateHeartbeatSelectionMetadata(
                reasonsBySongID: selection.reasonsBySongID,
                averageBPM: selection.averageBPM
            )
            if !session.isDemoMode {
                AnalyticsEventStore.shared.trackUI(
                    "heartbeat_mode_replenish", screen: "player",
                    properties: ["engine": selection.engine, "steer": steerMode.rawValue,
                                 "count": "\(selection.songs.count)",
                                 "seedSongID": seed.id, "candidateCount": "\(songs.isEmpty ? starred.count : songs.count)"]
                )
            }
            return selection.songs.map { currentClient.makeNowPlayingSong(from: $0) }
        }
        NetworkPathMonitor.shared.onReachabilityRestored = { [weak player] in
            Task { @MainActor in
                player?.recoverAfterNetworkRestored()
            }
        }
        NetworkPathMonitor.shared.onNetworkRouteChanged = { [weak session, weak player, weak settings, weak scrobbleSync, weak analyticsReporter] in
            NASRouteManager.shared.invalidateCachedCompanionRoute()
            guard let session,
                  session.status == .connected,
                  let settings else { return }
            let account = session.activeLibraryIdentifier
            Task { @MainActor in
                let switched = await session.preferFastestServerIfConfigured(using: settings)
                if let client = session.client {
                    if switched {
                        player?.refreshQueueURLs(using: client)
                    } else {
                        player?.refreshTransitionPreload()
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
                .environment(aiBatchCoordinator)
                .tint(NaviTheme.brandAccent)
                .preferredColorScheme(settings.appearancePreference.preferredColorScheme)
                .onChange(of: settings.crossfadeOption) { _, _ in player.refreshTransitionPreload() }
                .onChange(of: settings.skipCrossfadeForSameAlbum) { _, _ in player.refreshTransitionPreload() }
                .onChange(of: settings.cellularStreamingQuality) { _, _ in player.refreshTransitionPreload() }
                .onChange(of: settings.pauseFLACPrefetchOnCellular) { _, _ in player.refreshTransitionPreload() }
                .onChange(of: settings.aiRadioAnalysis) { _, _ in RadioTagStore.shared.cancel() }
                .onChange(of: settings.aiConfiguration) { _, _ in RadioTagStore.shared.cancel() }
                .onChange(of: session.activeLibraryIdentifier) { _, _ in
                    RadioTagStore.shared.cancel()
                    aiBatchCoordinator.resetForAccountSwitch()
                }
        }
    }
}
