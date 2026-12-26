import SwiftUI

enum LibraryRoute: Hashable {
    case albums
    case artists
    case favorites
    case playlists
    case history(ListeningHistoryListKind)
}

nonisolated enum MainTab: Hashable, Sendable {
    case home
    case library
    case playlists
    case search
}

enum NowPlayingAnimation {
    // Critically damped springs (bounce: 0) give silky expansion out of the
    // MiniPlayer bar and collapse straight back into it with zero bottom-edge overshoot.
    static let open = Animation.spring(duration: 0.42, bounce: 0)
    static let dismiss = Animation.spring(duration: 0.36, bounce: 0)
    static let snapBack = Animation.spring(duration: 0.34, bounce: 0)
}

struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AppSettings.self) private var settings
    @Environment(PlayerStore.self) private var player
    @Environment(NavidromeSession.self) private var session
    @Environment(ListeningHistoryStore.self) private var history
    @Environment(PlaybackBehaviorStore.self) private var behavior
    @Environment(FavoritesStore.self) private var favorites
    @Environment(PersonalizedRecommendationCache.self)
    private var recommendationCache
    @Environment(LibrarySongCatalogStore.self) private var catalog
    @Environment(SleepTimerController.self) private var sleepTimer
    @Environment(ScrobbleSyncStore.self) private var scrobbleSync
    @Environment(AnalyticsReporter.self) private var analyticsReporter
    @Environment(AIBatchEnrichmentCoordinator.self) private var batchCoordinator
    @State private var isPlayerPresented = false
    @State private var navigationPath = NavigationPath()
    @State private var homePath = NavigationPath()
    @State private var libraryPath = NavigationPath()
    @State private var playlistsPath = NavigationPath()
    @State private var searchPath = NavigationPath()
    @State private var selectedTab: MainTab = .home
    @State private var bottomAccessoryHeight: CGFloat = 0
    @State private var rootSafeAreaInsets = EdgeInsets()
    @State private var miniPlayerFrame: CGRect = .zero
    @State private var isPlayerMounted = false
    @State private var isPlayerExpanded = false
    @State private var showPersonalCenter = false
    @State private var isSearchActive = false
    @State private var playerReturnTracker = PlayerReturnTracker<MainTab>()

    var body: some View {
        Group {
            if session.status == .connected {
                authenticatedContent
                    .id(session.activeLibraryIdentifier)
            } else if session.status == .checking {
                SessionLaunchSurface()
            } else {
                LoginView()
            }
        }
        .animation(statusAnimation, value: session.status)
        .onChange(of: selectedTab) { _, newTab in
            playerReturnTracker.handleTabSwitch(to: newTab)
            navigationPath = NavigationPath()
            AnalyticsEventStore.shared.trackUI("tab_switch", screen: "\(newTab)")
        }
        .alert("收藏操作失败", isPresented: Binding(
            get: { favorites.errorMessage?.hasPrefix("收藏操作失败") == true },
            set: { if !$0 { favorites.dismissError() } }
        )) {
            Button("好") { favorites.dismissError() }
        } message: {
            Text(favorites.errorMessage ?? "请稍后重试。")
        }
        .task {
            guard session.status == .checking else { return }
            await session.restore(using: settings)
        }
        .onOpenURL { url in
            guard url.scheme?.lowercased() == "navilyrics",
                  url.host?.lowercased() == "now-playing",
                  session.status == .connected,
                  player.currentSong != nil else {
                return
            }
            isPlayerPresented = true
        }
        .onChange(of: session.status) { _, status in
            if status == .connected {
                let libraryIdentifier = session.activeLibraryIdentifier
                history.activate(serverURL: libraryIdentifier)
                behavior.activate(serverURL: libraryIdentifier)
                // Automatically merge historical records from the configured LAN URL (if any)
                // Merge any data stored under the alternate LAN route key into the
                // canonical primary account key so switching between LAN Wi-Fi and
                // Tailscale/5G never splits history, behavior, AI archives, or lyrics.
                let trimmedLocal = settings.localServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
                if !session.isDemoMode,
                   !trimmedLocal.isEmpty,
                   let localNormalized = ServerAddress.normalizedURL(from: trimmedLocal) {
                    let localKey = LibraryIdentity.account(
                        serverURL: localNormalized.absoluteString,
                        username: settings.username
                    )
                    history.mergeAlternateAccount(from: localKey, into: libraryIdentifier)
                    behavior.mergeAlternateAccount(from: localKey, into: libraryIdentifier)
                    AIMusicInsightCache.shared.mergeAccount(from: localKey, into: libraryIdentifier)
                    AITranslationRecordStore.shared.mergeAccount(from: localKey, into: libraryIdentifier)
                    LyricsDiskCache.shared.mergeAccount(from: localKey, into: libraryIdentifier)
                    UserLyricsOverrideStore.shared.mergeAccount(from: localKey, into: libraryIdentifier)
                }
                favorites.activate(serverURL: libraryIdentifier)
                recommendationCache.activate(serverURL: libraryIdentifier)
                catalog.activate(serverURL: libraryIdentifier)
                scrobbleSync.activate(accountKey: libraryIdentifier)
                MuseFeatureStore.shared.activate(account: libraryIdentifier)
                AppleReunionStore.shared.activate(account: libraryIdentifier)
                if !session.isDemoMode,
                   let client = session.client {
                    player.restoreLastPlayback(
                        for: session.activeLibraryIdentifier,
                        using: client
                    )
                    Task {
                        await scrobbleSync.flushPending(
                            accountKey: libraryIdentifier,
                            using: client,
                            enabled: settings.scrobbleEnabled
                        )
                        _ = await analyticsReporter.uploadIfEligible(
                            settings: settings,
                            activeServerURL: client.baseURL.absoluteString,
                            isDemoMode: session.isDemoMode,
                            trigger: "auto_launch"
                        )
                        _ = await MuseFeatureStore.shared.syncIfEligible(
                            settings: settings,
                            activeServerURL: client.baseURL.absoluteString,
                            account: libraryIdentifier,
                            isDemoMode: session.isDemoMode
                        )
                        _ = await AppleReunionStore.shared.syncIfEligible(
                            settings: settings,
                            activeServerURL: client.baseURL.absoluteString,
                            account: libraryIdentifier,
                            isDemoMode: session.isDemoMode
                        )
                        await runLaunchVaultSync(
                            accountKey: libraryIdentifier,
                            activeServerURL: client.baseURL.absoluteString
                        )
                    }
                } else {
                    player.reset()
                }
            } else {
                player.reset()
                sleepTimer.cancel()
                scrobbleSync.deactivate()
                ArtworkImageRepository.shared.removeAll()
                ArtworkPaletteCache.shared.removeAll()
                NaviLyricsStore.clearSharedCache()
                LockScreenLyricsCoordinator.shared.reset()
                history.deactivate()
                behavior.deactivate()
                favorites.deactivate()
                recommendationCache.deactivate()
                catalog.deactivate()
                MuseFeatureStore.shared.deactivate()
                AppleReunionStore.shared.deactivate()
                isPlayerPresented = false
                isPlayerMounted = false
                isPlayerExpanded = false
                showPersonalCenter = false
                isSearchActive = false
                playerReturnTracker.cancel()
                navigationPath = NavigationPath()
                homePath = NavigationPath()
                libraryPath = NavigationPath()
                playlistsPath = NavigationPath()
                searchPath = NavigationPath()
                selectedTab = .home
            }
        }
        .onChange(of: batchCoordinator.state) { _, newState in
            handleAIBatchStateChange(newState)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                player.refreshNowPlayingInfo()
                if session.status == .connected {
                    let account = session.activeLibraryIdentifier
                    Task {
                        let switched = await session.preferFastestServerIfConfigured(using: settings)
                        guard let client = session.client else { return }
                        if switched {
                            player.refreshQueueURLs(using: client)
                        }
                        await favorites.refresh(using: client)
                        await scrobbleSync.flushPending(
                            accountKey: account,
                            using: client,
                            enabled: settings.scrobbleEnabled
                        )
                        _ = await analyticsReporter.uploadIfEligible(
                            settings: settings,
                            activeServerURL: client.baseURL.absoluteString,
                            isDemoMode: session.isDemoMode,
                            trigger: "auto_foreground"
                        )
                        _ = await MuseFeatureStore.shared.syncIfEligible(
                            settings: settings,
                            activeServerURL: client.baseURL.absoluteString,
                            account: account,
                            isDemoMode: session.isDemoMode
                        )
                        _ = await AppleReunionStore.shared.syncIfEligible(
                            settings: settings,
                            activeServerURL: client.baseURL.absoluteString,
                            account: account,
                            isDemoMode: session.isDemoMode
                        )
                    }
                }
            } else {
                player.persistPlaybackState(force: true)
                AnalyticsEventStore.shared.persistNow()
                if phase == .background {
                    triggerBackgroundSync()
                }
            }
        }
    }

    private func runLaunchVaultSync(accountKey: String, activeServerURL: String) async {
        if settings.vaultAutoBackupEnabled {
            _ = await PersonalDataVaultStore.shared.syncIfEligible(
                accountKey: accountKey,
                settings: settings,
                activeServerURL: activeServerURL,
                isDemoMode: session.isDemoMode,
                history: history,
                behavior: behavior,
                trigger: "auto_launch"
            )
        } else if settings.analyticsAutoReportEnabled
                    || !settings.analyticsEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = await PersonalDataVaultStore.shared.fetchManifest(
                accountKey: accountKey,
                settings: settings,
                activeServerURL: activeServerURL,
                isDemoMode: session.isDemoMode
            )
        }
    }

    private func handleAIBatchStateChange(_ newState: AIBatchRunState) {
        guard (newState == .completed || newState == .paused),
              batchCoordinator.generatedCount > 0,
              settings.vaultAutoBackupEnabled,
              !session.isDemoMode,
              let client = session.client else {
            return
        }
        PersonalDataVaultStore.shared.scheduleDebouncedSync(
            accountKey: session.activeLibraryIdentifier,
            settings: settings,
            activeServerURL: client.baseURL.absoluteString,
            isDemoMode: session.isDemoMode,
            history: history,
            behavior: behavior,
            trigger: "ai_batch_finish"
        )
    }

    private func triggerBackgroundSync() {
        let account = session.activeLibraryIdentifier
        let activeURL = session.client?.baseURL.absoluteString
        #if canImport(UIKit)
        var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "NaviLyricsBackgroundSync") {
            if backgroundTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTaskID)
                backgroundTaskID = .invalid
            }
        }
        #endif
        Task { @MainActor in
            defer {
                #if canImport(UIKit)
                if backgroundTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(backgroundTaskID)
                    backgroundTaskID = .invalid
                }
                #endif
            }
            _ = await analyticsReporter.uploadIfEligible(
                settings: settings,
                activeServerURL: activeURL,
                isDemoMode: session.isDemoMode,
                trigger: "auto_background"
            )
            _ = await PersonalDataVaultStore.shared.syncIfEligible(
                accountKey: account,
                settings: settings,
                activeServerURL: activeURL,
                isDemoMode: session.isDemoMode,
                history: history,
                behavior: behavior,
                trigger: "auto_background"
            )
        }
    }

    private var authenticatedContent: some View {
        ZStack {
            Group {
                if #available(iOS 26.1, *) {
                    liquidGlassTabShell
                } else {
                    legacyTabShell
                }
            }
            .accessibilityHidden(isPlayerExpanded)
            .allowsHitTesting(!isPlayerExpanded)
        }
        .overlay(alignment: .topTrailing) {
            if shouldShowPinnedPersonalCenterButton {
                PersonalCenterButton()
                    .padding(.top, 5)
                    .padding(.trailing, 16)
                    .opacity(isPlayerExpanded ? 0 : 1)
                    .allowsHitTesting(!isPlayerExpanded)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: isPlayerExpanded)
            }
        }
        .environment(\.openPersonalCenter) {
            showPersonalCenter = true
        }
        .sheet(isPresented: $showPersonalCenter) {
            SettingsView()
        }
        .background {
            Color(uiColor: .systemGroupedBackground)
                .ignoresSafeArea()
            Color.clear
                .onGeometryChange(for: EdgeInsets.self) { proxy in
                    proxy.safeAreaInsets
                } action: { newInsets in
                    if rootSafeAreaInsets != newInsets {
                        rootSafeAreaInsets = newInsets
                    }
                }
        }
        .overlay {
            if isPlayerMounted {
                PlayerMorphOverlay(
                    isExpanded: $isPlayerExpanded,
                    safeAreaInsets: rootSafeAreaInsets,
                    miniPlayerFrame: miniPlayerFrame,
                    onRequestDismiss: {
                        isPlayerPresented = false
                    },
                    onOpenAlbum: { album in
                        playerReturnTracker.recordJumpFromPlayer(
                            tab: selectedTab,
                            depthBeforePush: activeNavigationPathCount
                        )
                        isPlayerPresented = false
                        pushToActiveNavigationPath(album)
                    },
                    onOpenArtist: { artist in
                        playerReturnTracker.recordJumpFromPlayer(
                            tab: selectedTab,
                            depthBeforePush: activeNavigationPathCount
                        )
                        isPlayerPresented = false
                        pushToActiveNavigationPath(artist)
                    }
                )
            }
        }
        .onChange(of: activeNavigationPathCount) { _, newDepth in
            if playerReturnTracker.handleNavigationDepthChange(
                tab: selectedTab,
                newDepth: newDepth,
                hasCurrentSong: player.currentSong != nil,
                isPlayerPresented: isPlayerPresented
            ) {
                isPlayerPresented = true
            }
        }
        .onChange(of: isPlayerPresented) { _, presented in
            if presented {
                playerReturnTracker.handlePlayerPresented()
                AnalyticsEventStore.shared.trackUI("open_player", screen: "\(selectedTab)")
                if !isPlayerMounted {
                    isPlayerExpanded = false
                    isPlayerMounted = true
                }
                Task { @MainActor in
                    guard isPlayerPresented else { return }
                    withAnimation(reduceMotion ? nil : NowPlayingAnimation.open) {
                        isPlayerExpanded = true
                    }
                }
            } else if isPlayerMounted {
                if reduceMotion {
                    isPlayerExpanded = false
                    isPlayerMounted = false
                } else {
                    withAnimation(NowPlayingAnimation.dismiss, completionCriteria: .logicallyComplete) {
                        isPlayerExpanded = false
                    } completion: {
                        if !isPlayerPresented {
                            isPlayerMounted = false
                        }
                    }
                }
            }
        }
        .environment(\.playerPresentation, $isPlayerPresented)
    }

    @available(iOS 26.1, *)
    private var liquidGlassTabShell: some View {
        TabView(selection: $selectedTab) {
            Tab("主页", systemImage: "house.fill", value: MainTab.home) {
                NavigationStack(path: $homePath) {
                    applyNavigationDestinations(to: HomeView())
                }
            }

            Tab("音乐库", systemImage: "music.note.list", value: MainTab.library) {
                NavigationStack(path: $libraryPath) {
                    applyNavigationDestinations(to: ContentView())
                }
            }

            Tab("歌单", systemImage: "rectangle.stack", value: MainTab.playlists) {
                NavigationStack(path: $playlistsPath) {
                    applyNavigationDestinations(to: Group {
                        if let client = session.client {
                            PlaylistsView(client: client)
                        } else {
                            ProgressView("正在连接音乐库…")
                        }
                    })
                }
            }

            Tab("搜索", systemImage: "magnifyingglass", value: MainTab.search, role: .search) {
                NavigationStack(path: $searchPath) {
                    applyNavigationDestinations(to: SearchTabView(isSearchActive: $isSearchActive))
                }
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .tabViewBottomAccessory(isEnabled: player.currentSong != nil) {
            LiquidGlassMiniPlayerAccessory {
                isPlayerPresented = true
            }
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { newFrame in
                if newFrame.width > 40, newFrame.height > 20 {
                    miniPlayerFrame = newFrame
                }
            }
        }
        .environment(\.bottomBarClearance, 0)
    }

    private var legacyTabShell: some View {
        ZStack(alignment: .bottom) {
            NavigationStack(path: $navigationPath) {
                applyNavigationDestinations(to: Group {
                    if let client = session.client {
                        switch selectedTab {
                        case .home:
                            HomeView()
                        case .library:
                            ContentView()
                        case .playlists:
                            PlaylistsView(client: client)
                        case .search:
                            SearchTabView(isSearchActive: $isSearchActive)
                        }
                    } else {
                        ProgressView("正在连接音乐库…")
                    }
                })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.bottomBarClearance, bottomAccessoryHeight)

            BottomAccessory(
                selection: $selectedTab,
                onFrameChange: { newFrame in
                    if newFrame.width > 40, newFrame.height > 20 {
                        miniPlayerFrame = newFrame
                    }
                }
            ) {
                isPlayerPresented = true
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { newHeight in
                if abs(bottomAccessoryHeight - newHeight) > 0.5 {
                    bottomAccessoryHeight = newHeight
                }
            }
        }
    }

    private func applyNavigationDestinations<Content: View>(to root: Content) -> some View {
        root
            .navigationDestination(for: SubsonicAlbum.self) { album in
                if let client = session.client {
                    AlbumView(client: client, album: album)
                        .toolbar(.visible, for: .navigationBar)
                }
            }
            .navigationDestination(for: SubsonicArtist.self) { artist in
                if let client = session.client {
                    ArtistView(client: client, artist: artist)
                        .toolbar(.visible, for: .navigationBar)
                }
            }
            .navigationDestination(for: SubsonicPlaylist.self) { playlist in
                if let client = session.client {
                    PlaylistDetailView(
                        playlist: playlist,
                        client: client
                    )
                    .toolbar(.visible, for: .navigationBar)
                }
            }
            .navigationDestination(for: LibraryRoute.self) { route in
                if let client = session.client {
                    Group {
                        switch route {
                        case .albums:
                            AlbumLibraryView(client: client)
                        case .artists:
                            ArtistLibraryView(client: client)
                        case .favorites:
                            FavoritesView(client: client)
                        case .playlists:
                            PlaylistsView(client: client)
                        case let .history(kind):
                            SmartSongListView(kind: kind, client: client)
                        }
                    }
                    .toolbar(.visible, for: .navigationBar)
                }
            }
    }

    private var shouldShowPinnedPersonalCenterButton: Bool {
        guard activeNavigationPathCount == 0 else { return false }
        if selectedTab == .search {
            if #available(iOS 26.1, *) {
                // iOS 26+ Tab(role: .search) places the active search bar & cancel (×)
                // button in the top-right corner.
                return false
            }
            return !isSearchActive
        }
        return true
    }

    private var activeNavigationPathCount: Int {
        if #available(iOS 26.1, *) {
            switch selectedTab {
            case .home: return homePath.count
            case .library: return libraryPath.count
            case .playlists: return playlistsPath.count
            case .search: return searchPath.count
            }
        } else {
            return navigationPath.count
        }
    }

    private func pushToActiveNavigationPath<Value: Hashable>(_ value: Value) {
        if #available(iOS 26.1, *) {
            switch selectedTab {
            case .home: homePath.append(value)
            case .library: libraryPath.append(value)
            case .playlists: playlistsPath.append(value)
            case .search: searchPath.append(value)
            }
        } else {
            navigationPath.append(value)
        }
    }

    private var statusAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.22)
    }
}

/// Seamless, zero-delay launch transition matching `LaunchBackground` (`UILaunchScreen`).
/// Keeps the canvas completely clean for fast Wi-Fi launches (< 350ms), and gently fades in
/// a restrained brand emblem + status note only if network handshake takes longer.
private struct SessionLaunchSurface: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showDelayedIndicator = false

    var body: some View {
        ZStack {
            NaviTheme.canvasBackground(for: colorScheme)
                .ignoresSafeArea()

            VStack(spacing: 18) {
                Image("BrandIcon")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 58, height: 58)
                    .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                    .shadow(
                        color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.12),
                        radius: 14,
                        y: 6
                    )

                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在连接音乐库…")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            .opacity(showDelayedIndicator ? 1 : 0)
            .scaleEffect(showDelayedIndicator ? 1 : 0.96)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.26), value: showDelayedIndicator)
        }
        .task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            showDelayedIndicator = true
        }
    }
}

@available(iOS 26.1, *)
private struct LiquidGlassMiniPlayerAccessory: View {
    @Environment(PlayerStore.self) private var player
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let onOpenPlayer: () -> Void
    @State private var swipeOffset: CGFloat = 0
    @State private var skipHapticTrigger = 0
    @State private var toggleHapticTrigger = 0

    private var isInline: Bool {
        placement == .inline
    }

    var body: some View {
        HStack(spacing: isInline ? 8 : 10) {
            Button(action: onOpenPlayer) {
                HStack(spacing: isInline ? 8 : 10) {
                    LibraryArtwork(
                        url: player.currentSong?.artworkURL,
                        size: isInline ? 28 : 34
                    )

                    VStack(alignment: .leading, spacing: 1) {
                        Text(player.currentSong?.title ?? "")
                            .font(isInline ? .footnote.weight(.semibold) : .subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if !isInline {
                            Text(player.playbackErrorMessage != nil
                                 ? "播放失败 · 右侧重试"
                                 : (player.isRestoringPlayback ? "正在恢复播放位置…"
                                    : (player.currentSong?.artist ?? "")))
                                .font(.caption2)
                                .foregroundStyle(player.playbackErrorMessage == nil ? Color.secondary : .orange)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .offset(x: swipeOffset)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .accessibilityLabel("正在播放：\(player.currentSong?.title ?? "")")
            .accessibilityHint("打开全屏播放器；左右轻滑可切歌")

            HStack(spacing: 2) {
                MiniPlayerPlayProgressButton(isInline: isInline) {
                    toggleHapticTrigger &+= 1
                    if player.playbackErrorMessage != nil { player.retryPlayback() }
                    else { player.togglePlayPause() }
                }

                if !isInline {
                    Button {
                        skipHapticTrigger &+= 1
                        player.playNext()
                    } label: {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .disabled(!player.canPlayNext)
                    .accessibilityLabel("下一首")
                }
            }
        }
        .padding(.horizontal, isInline ? 12 : 14)
        .padding(.vertical, isInline ? 4 : 6)
        .simultaneousGesture(horizontalSkipGesture)
        .sensoryFeedback(.impact(flexibility: .rigid, intensity: 0.65), trigger: skipHapticTrigger)
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.7), trigger: toggleHapticTrigger)
    }

    private var horizontalSkipGesture: some Gesture {
        DragGesture(minimumDistance: 18)
            .onChanged { value in
                guard abs(value.translation.width) > abs(value.translation.height) * 1.4 else { return }
                swipeOffset = max(min(value.translation.width * 0.35, 24), -24)
            }
            .onEnded { value in
                let width = value.translation.width
                let isHorizontal = abs(width) > abs(value.translation.height) * 1.4
                if isHorizontal, width < -48, player.canPlayNext {
                    skipHapticTrigger &+= 1
                    player.playNext()
                } else if isHorizontal, width > 48, player.canPlayPrevious {
                    skipHapticTrigger &+= 1
                    player.playPrevious()
                }
                withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)) {
                    swipeOffset = 0
                }
            }
    }
}

/// Precision circular progress ring integrated directly around the Play/Pause
/// control so progress reads clearly inside Apple's Liquid Glass pill without
/// cramping vertical centering or introducing detached horizontal bars.
/// Isolated so 5Hz playback ticks only redraw this 30pt ring.
private struct MiniPlayerPlayProgressButton: View {
    @Environment(PlayerStore.self) private var player
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let isInline: Bool
    let onTap: () -> Void

    @State private var bufferingRotation: Double = 0

    private var fraction: Double {
        guard player.duration > 0 else { return 0 }
        return min(max(player.progress / player.duration, 0), 1)
    }

    private var isBusy: Bool {
        player.isBuffering || (player.isRestoringPlayback && player.playbackErrorMessage == nil)
    }

    private var ringSize: CGFloat { isInline ? 28 : 31 }
    private var lineWidth: CGFloat { isInline ? 1.8 : 2.1 }

    var body: some View {
        Button(action: onTap) {
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.15), lineWidth: lineWidth)

                if isBusy {
                    Circle()
                        .trim(from: 0.08, to: 0.36)
                        .stroke(
                            Color.primary.opacity(0.86),
                            style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                        )
                        .rotationEffect(.degrees(bufferingRotation))
                        .onAppear {
                            guard !reduceMotion else { return }
                            bufferingRotation = 0
                            withAnimation(.linear(duration: 0.95).repeatForever(autoreverses: false)) {
                                bufferingRotation = 360
                            }
                        }
                        .onDisappear {
                            bufferingRotation = 0
                        }
                } else if fraction > 0.002 {
                    Circle()
                        .trim(from: 0, to: fraction)
                        .stroke(
                            player.playbackErrorMessage != nil
                                ? Color.orange.opacity(0.92)
                                : Color.primary.opacity(0.9),
                            style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                        .animation(reduceMotion ? nil : .linear(duration: 0.2), value: fraction)
                }

                Image(
                    systemName: player.playbackErrorMessage != nil
                        ? "arrow.clockwise"
                        : (player.isPlaying ? "pause.fill" : "play.fill")
                )
                .font(.system(size: isInline ? 11 : 12.5, weight: .bold))
                .foregroundStyle(player.playbackErrorMessage != nil ? Color.orange : Color.primary)
                .offset(x: (!player.isPlaying && player.playbackErrorMessage == nil) ? 0.8 : 0)
            }
            .frame(width: ringSize, height: ringSize)
            .frame(width: 34, height: 34)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!player.canTogglePlayback && player.playbackErrorMessage == nil)
        .accessibilityLabel(
            player.playbackErrorMessage != nil
                ? "重试播放"
                : (player.isPlaying ? "暂停" : "播放")
        )
        .accessibilityValue("\(Int((fraction * 100).rounded()))%")
    }
}

private struct BottomAccessory: View {
    @Environment(PlayerStore.self) private var player
    @Binding var selection: MainTab
    let onFrameChange: (CGRect) -> Void
    let onOpenPlayer: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if player.currentSong != nil {
                MiniPlayerBar(
                    onOpenPlayer: onOpenPlayer
                )
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .global)
                } action: { newFrame in
                    onFrameChange(newFrame)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }

            MainTabBar(selection: $selection)
                .overlay(alignment: .top) {
                    Divider().opacity(0.28)
                }
                .background {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                        .ignoresSafeArea(edges: .bottom)
                }
        }
    }
}

private struct MainTabBar: View {
    @Binding var selection: MainTab

    var body: some View {
        HStack(spacing: 0) {
            tabButton(
                .home,
                title: "主页",
                systemImage: "house.fill"
            )
            tabButton(
                .library,
                title: "音乐库",
                systemImage: "music.note.list"
            )
            tabButton(
                .playlists,
                title: "歌单",
                systemImage: "rectangle.stack"
            )
            tabButton(
                .search,
                title: "搜索",
                systemImage: "magnifyingglass"
            )
        }
        .padding(.top, 6)
        .padding(.bottom, 6)
    }

    private func tabButton(
        _ tab: MainTab,
        title: String,
        systemImage: String
    ) -> some View {
        Button {
            selection = tab
        } label: {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 19, weight: .semibold))
                Text(title)
                    .font(.caption2.weight(.medium))
            }
            .frame(maxWidth: .infinity)
            .foregroundStyle(
                selection == tab ? Color.accentColor : Color.secondary
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selection == tab ? .isSelected : [])
    }
}

private struct MiniPlayerBar: View {
    @Environment(PlayerStore.self) private var player
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let onOpenPlayer: () -> Void
    @State private var swipeOffset: CGFloat = 0
    @State private var skipHapticTrigger = 0
    @State private var toggleHapticTrigger = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: onOpenPlayer) {
                    HStack(spacing: 10) {
                        LibraryArtwork(
                            url: player.currentSong?.artworkURL,
                            size: 42
                        )

                        VStack(alignment: .leading, spacing: 2) {
                            Text(player.currentSong?.title ?? "")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.9)
                            Text(player.playbackErrorMessage != nil
                                 ? "播放失败 · 右侧重试"
                                 : (player.isRestoringPlayback ? "正在恢复播放位置…"
                                    : (player.currentSong?.artist ?? "")))
                                .font(.caption)
                                .foregroundStyle(player.playbackErrorMessage == nil ? Color.secondary : .orange)
                                .lineLimit(1)
                                .minimumScaleFactor(0.9)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .offset(x: swipeOffset)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .layoutPriority(1)
                .accessibilityLabel("正在播放：\(player.currentSong?.title ?? "")")
                .accessibilityHint("打开全屏播放器；左右轻滑可切歌")

                HStack(spacing: 2) {
                    Button {
                        toggleHapticTrigger &+= 1
                        if player.playbackErrorMessage != nil { player.retryPlayback() }
                        else { player.togglePlayPause() }
                    } label: {
                        ZStack {
                            Image(
                                systemName: player.playbackErrorMessage != nil ? "arrow.clockwise"
                                    : (player.isPlaying ? "pause.fill" : "play.fill")
                            )
                            if player.isBuffering || (player.isRestoringPlayback && player.playbackErrorMessage == nil) {
                                ProgressView()
                                    .controlSize(.small)
                                    .background(.regularMaterial, in: Circle())
                            }
                        }
                        .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .disabled(!player.canTogglePlayback && player.playbackErrorMessage == nil)
                    .accessibilityLabel(player.playbackErrorMessage != nil ? "重试播放" : (player.isPlaying ? "暂停" : "播放"))

                    Button {
                        skipHapticTrigger &+= 1
                        player.playNext()
                    } label: {
                        Image(systemName: "forward.end.fill")
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .disabled(!player.canPlayNext)
                    .accessibilityLabel("下一首")
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 6)
            .padding(.vertical, 8)

            ProgressView(
                value: min(player.progress, max(player.duration, 1)),
                total: max(player.duration, 1)
            )
            .accessibilityHidden(true)
            .progressViewStyle(.linear)
            .tint(.accentColor)
            .frame(height: 2)
            .opacity(0.72)
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08),
                    lineWidth: 0.5
                )
        }
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.12),
            radius: 14,
            y: 6
        )
        .simultaneousGesture(horizontalSkipGesture)
        .sensoryFeedback(.impact(flexibility: .rigid, intensity: 0.65), trigger: skipHapticTrigger)
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.7), trigger: toggleHapticTrigger)
    }

    private var horizontalSkipGesture: some Gesture {
        DragGesture(minimumDistance: 18)
            .onChanged { value in
                guard abs(value.translation.width) > abs(value.translation.height) * 1.4 else {
                    return
                }
                let raw = value.translation.width
                swipeOffset = max(min(raw * 0.35, 28), -28)
            }
            .onEnded { value in
                let width = value.translation.width
                let isHorizontal = abs(width) > abs(value.translation.height) * 1.4
                if isHorizontal, width < -48, player.canPlayNext {
                    skipHapticTrigger &+= 1
                    player.playNext()
                } else if isHorizontal, width > 48, player.canPlayPrevious {
                    skipHapticTrigger &+= 1
                    player.playPrevious()
                }
                withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)) {
                    swipeOffset = 0
                }
            }
    }
}

/// Full-bleed Apple Music-style morphing player container:
/// - Expands smoothly directly out of `miniPlayerFrame` (whether expanded or inline pill).
/// - Dragging down the top grabber/header stays rock-steady centered like a solid iOS sheet
///   with zero sideways drift, zero blank top forehead, and zero bottom black strip.
/// - Releasing past threshold folds smoothly directly back into `miniPlayerFrame`.
private struct PlayerMorphOverlay: View {
    @Binding var isExpanded: Bool
    let safeAreaInsets: EdgeInsets
    let miniPlayerFrame: CGRect
    let onRequestDismiss: () -> Void
    let onOpenAlbum: (SubsonicAlbum) -> Void
    let onOpenArtist: (SubsonicArtist) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragOffset: CGSize = .zero
    @State private var isDraggingToDismiss = false
    @State private var isCoverFocusMode = false

    var body: some View {
        GeometryReader { fullScreen in
            let screenW = max(fullScreen.size.width, 1)
            let screenH = max(fullScreen.size.height, 1)
            let targetPill = resolvedMiniPlayerFrame(screenW: screenW, screenH: screenH)

            let dy = max(dragOffset.height, 0)
            let dx = dragOffset.width
            let dragProgress = min(max(dy / max(screenH * 0.55, 1), 0), 1)
            let separation = min(max(dy / 90, 0), 1)

            // Centered, wide sheet feel during drag (never shrinks into a tiny off-center photo box)
            let dragWidthTarget = max(targetPill.width, screenW * 0.88)
            let draggedW = screenW - (screenW - dragWidthTarget) * (dragProgress * 0.45)
            let draggedH = max(screenH - dy * 0.32, targetPill.height)
            let draggedTopY = dy * 0.92
            let draggedCenterX = screenW / 2 + max(min(dx * 0.06, 10), -10)
            let draggedRadius: CGFloat = reduceMotion ? 0 : min(dy * 0.52, 42)

            let cardW = isExpanded ? draggedW : targetPill.width
            let cardH = isExpanded ? draggedH : targetPill.height
            let cardCenterX = isExpanded ? draggedCenterX : targetPill.midX
            let cardCenterY = isExpanded ? (draggedTopY + draggedH / 2) : targetPill.midY
            let cardRadius = isExpanded ? draggedRadius : (targetPill.height / 2)

            // Smoothly tighten the top safe-area forehead as the sheet separates from Dynamic Island
            let maxTopShift = max(safeAreaInsets.top - 14, 0)
            let contentTopShift = isExpanded ? (maxTopShift * separation) : maxTopShift
            let contentOpacity = isExpanded ? (1 - dragProgress * 0.12) : 0
            let contentScale: CGFloat = isExpanded ? 1 : 0.92
            let cardOpacity: Double = isExpanded ? 1 : 0
            let dimOpacity: Double = isExpanded ? (0.42 * (1 - dragProgress)) : 0

            ZStack {
                Color.black
                    .opacity(dimOpacity)
                    .allowsHitTesting(false)

                PlayerView(
                    safeAreaInsets: safeAreaInsets,
                    contentTopShift: contentTopShift,
                    contentOpacity: contentOpacity,
                    contentScale: contentScale,
                    onDismiss: onRequestDismiss,
                    onDisplayModeChanged: { isCoverFocus in
                        isCoverFocusMode = isCoverFocus
                    },
                    onOpenAlbum: onOpenAlbum,
                    onOpenArtist: onOpenArtist
                )
                // Keep PlayerView's internal layout fixed at physical screen size so
                // expanding/dragging/collapsing never reflows lyrics or wraps titles.
                .frame(width: screenW, height: screenH, alignment: .top)
                .frame(width: cardW, height: cardH, alignment: .top)
                .clipShape(RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
                .opacity(cardOpacity)
                .shadow(
                    color: .black.opacity(isExpanded && dy > 0 ? 0.34 : 0),
                    radius: 26,
                    y: 10
                )
                .position(x: cardCenterX, y: cardCenterY)
                .simultaneousGesture(dismissGesture(screenH: screenH))
            }
            .frame(width: screenW, height: screenH)
        }
        .ignoresSafeArea()
        .onChange(of: isExpanded) { _, expanded in
            if !expanded {
                dragOffset = .zero
                isDraggingToDismiss = false
            }
        }
    }

    private func resolvedMiniPlayerFrame(screenW: CGFloat, screenH: CGFloat) -> CGRect {
        if miniPlayerFrame.width > 40, miniPlayerFrame.height > 20 {
            return miniPlayerFrame
        }
        let width = max(screenW - 32, 200)
        let height: CGFloat = 48
        return CGRect(
            x: (screenW - width) / 2,
            y: screenH - safeAreaInsets.bottom - 104,
            width: width,
            height: height
        )
    }

    private func dismissGesture(screenH: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .onChanged { value in
                guard isExpanded else { return }
                if !isDraggingToDismiss {
                    // Pull down from top header, bottom transport area, or anywhere on Cover Focus
                    // (excluding the scrub bar band) without interfering with lyric scrolling.
                    let scrubBandTop = screenH - safeAreaInsets.bottom - 170
                    let scrubBandBottom = screenH - safeAreaInsets.bottom - 96
                    let inScrubBand = value.startLocation.y >= scrubBandTop && value.startLocation.y <= scrubBandBottom
                    let inTopPullZone = value.startLocation.y <= safeAreaInsets.top + 148
                    let inBottomPullZone = value.startLocation.y > scrubBandBottom
                    let inCoverFocusBody = isCoverFocusMode && !inScrubBand

                    guard (inTopPullZone || inBottomPullZone || inCoverFocusBody),
                          value.translation.height > 0,
                          value.translation.height > abs(value.translation.width) * 1.25 else {
                        return
                    }
                    isDraggingToDismiss = true
                }
                dragOffset = CGSize(
                    width: value.translation.width,
                    height: max(value.translation.height, 0)
                )
            }
            .onEnded { value in
                guard isDraggingToDismiss else { return }
                isDraggingToDismiss = false
                let translation = max(value.translation.height, 0)
                let predicted = max(value.predictedEndTranslation.height, 0)
                let shouldDismiss = translation > max(108, screenH * 0.14)
                    || predicted > screenH * 0.26

                if shouldDismiss {
                    onRequestDismiss()
                } else {
                    withAnimation(reduceMotion ? nil : NowPlayingAnimation.snapBack) {
                        dragOffset = .zero
                    }
                }
            }
    }
}

private struct PlayerPresentationKey: EnvironmentKey {
    static let defaultValue = Binding<Bool>.constant(false)
}

private struct BottomBarClearanceKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var playerPresentation: Binding<Bool> {
        get { self[PlayerPresentationKey.self] }
        set { self[PlayerPresentationKey.self] = newValue }
    }

    var bottomBarClearance: CGFloat {
        get { self[BottomBarClearanceKey.self] }
        set { self[BottomBarClearanceKey.self] = newValue }
    }
}
