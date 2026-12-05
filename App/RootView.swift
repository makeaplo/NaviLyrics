import SwiftUI

enum LibraryRoute: Hashable {
    case albums
    case artists
    case favorites
    case playlists
    case history(ListeningHistoryListKind)
}

enum MainTab: Hashable {
    case library
    case forYou
    case favorites
    case playlists
}

enum NowPlayingAnimation {
    static let artworkID = "now-playing-artwork"
    static let open = Animation.spring(
        response: 0.46,
        dampingFraction: 0.88
    )
    static let dismiss = Animation.interactiveSpring(
        response: 0.38,
        dampingFraction: 0.86
    )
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
    @Environment(LiveActivityManager.self) private var liveActivity
    @State private var isPlayerPresented = false
    @State private var navigationPath = NavigationPath()
    @State private var selectedTab: MainTab = .library
    @Namespace private var playerNamespace

    var body: some View {
        Group {
            if session.status == .connected {
                authenticatedContent
                    .id(session.activeLibraryIdentifier)
            } else if session.status == .checking {
                VStack(spacing: 16) {
                    ProgressView()
                    Text("正在检查音乐库连接…")
                        .foregroundStyle(.secondary)
                }
            } else {
                LoginView()
            }
        }
        .animation(statusAnimation, value: session.status)
        .onChange(of: selectedTab) { _, _ in navigationPath = NavigationPath() }
        .alert("收藏操作失败", isPresented: Binding(
            get: { favorites.errorMessage?.hasPrefix("收藏操作失败") == true },
            set: { if !$0 { favorites.dismissError() } }
        )) {
            Button("好") { favorites.dismissError() }
        } message: {
            Text(favorites.errorMessage ?? "请稍后重试。")
        }
        .task {
            await liveActivity.cleanupOrphanedActivities()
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
            withAnimation(playerPresentationAnimation(for: true)) {
                isPlayerPresented = true
            }
        }
        .onChange(of: player.currentSong?.id) { _, _ in
            liveActivity.sync(player: player, session: session, settings: settings)
        }
        .onChange(of: player.isPlaying) { _, _ in
            liveActivity.syncUrgent(player: player, session: session, settings: settings)
        }
        .onChange(of: player.seekRevision) { _, _ in
            liveActivity.syncUrgent(player: player, session: session, settings: settings)
        }
        .onChange(of: player.progress) { _, _ in
            liveActivity.sync(player: player, session: session, settings: settings)
        }
        .onChange(of: player.duration) { _, _ in
            liveActivity.syncUrgent(player: player, session: session, settings: settings)
        }
        .onChange(of: player.nextSong?.id) { _, _ in
            liveActivity.sync(player: player, session: session, settings: settings)
        }
        .onChange(of: settings.liveActivityEnabled) { _, _ in
            liveActivity.syncUrgent(player: player, session: session, settings: settings)
        }
        .onChange(of: settings.lyricsTranslationEnabled) { _, _ in
            liveActivity.syncUrgent(player: player, session: session, settings: settings)
        }
        .onChange(of: session.status) { _, status in
            if status == .connected {
                let libraryIdentifier = session.activeLibraryIdentifier
                history.activate(serverURL: libraryIdentifier)
                behavior.activate(serverURL: libraryIdentifier)
                favorites.activate(serverURL: libraryIdentifier)
                recommendationCache.activate(serverURL: libraryIdentifier)
                catalog.activate(serverURL: libraryIdentifier)
                if !session.isDemoMode,
                   let client = session.client {
                    player.restoreLastPlayback(
                        for: session.activeLibraryIdentifier,
                        using: client
                    )
                } else {
                    player.reset()
                }
            } else {
                player.reset()
                liveActivity.endActivity()
                ArtworkImageRepository.shared.removeAll()
                ArtworkPaletteCache.shared.removeAll()
                NaviLyricsStore.clearSharedCache()
                history.deactivate()
                behavior.deactivate()
                favorites.deactivate()
                recommendationCache.deactivate()
                catalog.deactivate()
                isPlayerPresented = false
                navigationPath = NavigationPath()
                selectedTab = .library
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                player.refreshNowPlayingInfo()
                if session.status == .connected,
                   let client = session.client {
                    Task {
                        await favorites.refresh(using: client)
                    }
                }
            } else {
                player.persistPlaybackState(force: true)
            }
        }
    }

    private var authenticatedContent: some View {
        ZStack {
            // Keep NavigationStack strictly above BottomAccessory in a VStack so
            // root tabs and pushed detail lists (albums, playlists, library home)
            // never get occluded by the floating mini player or tab bar.
            VStack(spacing: 0) {
                NavigationStack(path: $navigationPath) {
                    Group {
                        if let client = session.client {
                            switch selectedTab {
                            case .library:
                                ContentView()
                            case .forYou:
                                ForYouView()
                            case .favorites:
                                FavoritesView(client: client)
                            case .playlists:
                                PlaylistsView(client: client)
                            }
                        } else {
                            ProgressView("正在连接音乐库…")
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationDestination(for: SubsonicAlbum.self) { album in
                        if let client = session.client {
                            AlbumView(client: client, album: album)
                        }
                    }
                    .navigationDestination(for: SubsonicArtist.self) { artist in
                        if let client = session.client {
                            ArtistView(client: client, artist: artist)
                        }
                    }
                    .navigationDestination(for: SubsonicPlaylist.self) { playlist in
                        if let client = session.client {
                            PlaylistDetailView(
                                playlist: playlist,
                                client: client
                            )
                        }
                    }
                    .navigationDestination(for: LibraryRoute.self) { route in
                        if let client = session.client {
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
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .toolbarBackground(.hidden, for: .navigationBar)

                BottomAccessory(
                    selection: $selectedTab,
                    isPlayerPresented: isPlayerPresented,
                    namespace: playerNamespace
                ) {
                    withAnimation(playerPresentationAnimation(for: true)) {
                        isPlayerPresented = true
                    }
                }
            }
            .scaleEffect(isPlayerPresented ? 0.965 : 1)
            .blur(radius: isPlayerPresented ? 2 : 0)
            .accessibilityHidden(isPlayerPresented)
            .allowsHitTesting(!isPlayerPresented)
            .clipShape(
                RoundedRectangle(
                    cornerRadius: isPlayerPresented ? 18 : 0,
                    style: .continuous
                )
            )

            Color.black
                .opacity(isPlayerPresented ? 0.18 : 0)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            if isPlayerPresented {
                PlayerOverlay(
                    isPresented: $isPlayerPresented,
                    namespace: playerNamespace
                ) { album in
                    withAnimation(playerPresentationAnimation(for: false)) {
                        isPlayerPresented = false
                    }
                    navigationPath.append(album)
                }
                .zIndex(1)
                .transition(playerTransition)
            }
        }
        .background(
            Color(uiColor: .systemGroupedBackground)
                .ignoresSafeArea()
        )
        .environment(
            \.playerPresentation,
            Binding(
                get: { isPlayerPresented },
                set: { presented in
                    withAnimation(playerPresentationAnimation(for: presented)) {
                        isPlayerPresented = presented
                    }
                }
            )
        )
    }

    private var statusAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.22)
    }

    private func playerPresentationAnimation(
        for presented: Bool
    ) -> Animation? {
        reduceMotion
            ? nil
            : (presented
                ? NowPlayingAnimation.open
                : NowPlayingAnimation.dismiss)
    }

    private var playerTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .asymmetric(
            insertion: .move(edge: .bottom).combined(with: .opacity),
            removal: .move(edge: .bottom).combined(with: .opacity)
        )
    }
}

private struct BottomAccessory: View {
    @Environment(PlayerStore.self) private var player
    @Binding var selection: MainTab
    let isPlayerPresented: Bool
    let namespace: Namespace.ID
    let onOpenPlayer: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if !isPlayerPresented, player.currentSong != nil {
                MiniPlayerBar(
                    namespace: namespace,
                    onOpenPlayer: onOpenPlayer
                )
                .padding(.horizontal, 10)
                .padding(.top, 6)
                .padding(.bottom, 6)
            }

            Divider()
                .opacity(0.45)

            MainTabBar(selection: $selection)
                .background {
                    Rectangle()
                        .fill(.bar)
                        .ignoresSafeArea(edges: .bottom)
                }
        }
        .background {
            Color(uiColor: .systemGroupedBackground)
                .ignoresSafeArea(edges: .bottom)
        }
    }
}

private struct MainTabBar: View {
    @Binding var selection: MainTab

    var body: some View {
        HStack(spacing: 0) {
            tabButton(
                .library,
                title: "音乐库",
                systemImage: "music.note.list"
            )
            tabButton(
                .forYou,
                title: "为你",
                systemImage: "sparkles"
            )
            tabButton(
                .favorites,
                title: "收藏",
                systemImage: "heart"
            )
            tabButton(
                .playlists,
                title: "歌单",
                systemImage: "rectangle.stack"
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
    let namespace: Namespace.ID
    let onOpenPlayer: () -> Void
    @State private var swipeOffset: CGFloat = 0
    @State private var skipHapticTrigger = 0
    @State private var toggleHapticTrigger = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(action: onOpenPlayer) {
                    HStack(spacing: 10) {
                        LibraryArtwork(
                            url: player.currentSong?.artworkURL,
                            size: 42
                        )
                        .matchedGeometryEffect(
                            id: NowPlayingAnimation.artworkID,
                            in: namespace
                        )

                        VStack(alignment: .leading, spacing: 2) {
                            Text(player.currentSong?.title ?? "")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(player.playbackErrorMessage != nil
                                 ? "播放失败 · 点按重试"
                                 : (player.isRestoringPlayback ? "正在恢复播放位置…"
                                    : (player.currentSong?.artist ?? "")))
                                .font(.caption)
                                .foregroundStyle(player.playbackErrorMessage == nil ? Color.secondary : .orange)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .offset(x: swipeOffset)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("正在播放：\(player.currentSong?.title ?? "")")
                .accessibilityHint("打开全屏播放器；左右轻滑可切歌")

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
                    .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .disabled(!player.canTogglePlayback && player.playbackErrorMessage == nil)
                .accessibilityLabel(player.playbackErrorMessage != nil ? "重试播放" : (player.isPlaying ? "暂停" : "播放"))

                Button {
                    skipHapticTrigger &+= 1
                    player.playNext()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .disabled(!player.canPlayNext)
                .accessibilityLabel("下一首")
            }
            .padding(.leading, 10)
            .padding(.trailing, 8)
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

private struct PlayerOverlay: View {
    @Binding var isPresented: Bool
    let namespace: Namespace.ID
    let onOpenAlbum: (SubsonicAlbum) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragOffset: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            PlayerView(namespace: namespace, onOpenAlbum: onOpenAlbum)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .top) {
                    Capsule()
                        .fill(.white.opacity(0.72))
                        .frame(width: 38, height: 5)
                        .padding(.top, 8)
                        .allowsHitTesting(false)
                }
                .scaleEffect(scale(for: proxy.size.height), anchor: .top)
                .offset(y: dragOffset)
                .clipShape(
                    RoundedRectangle(
                        cornerRadius: cornerRadius,
                        style: .continuous
                    )
                )
                .overlay(alignment: .top) {
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(height: 108)
                        .contentShape(Rectangle())
                        .allowsHitTesting(false)
                }
                .simultaneousGesture(dismissGesture(height: proxy.size.height))
                .onAppear { dragOffset = 0 }
        }
    }

    private var cornerRadius: CGFloat {
        guard !reduceMotion else { return 0 }
        return min(max(dragOffset / 5, 0), 22)
    }

    private func scale(for height: CGFloat) -> CGFloat {
        guard !reduceMotion else { return 1 }
        let progress = min(max(dragOffset / max(height * 0.78, 1), 0), 1)
        return 1 - progress * 0.04
    }

    private func dismissGesture(height: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .local)
            .onChanged { value in
                // Allow pull-down dismissal across the entire top grabber + song header band
                // without interfering with vertical lyric scrolling below.
                guard value.startLocation.y <= 112,
                      value.translation.height > 0,
                      value.translation.height > abs(value.translation.width) * 1.25 else {
                    return
                }
                dragOffset = value.translation.height
            }
            .onEnded { value in
                guard dragOffset > 0 else { return }
                let translation = max(value.translation.height, 0)
                let predictedTranslation = max(
                    value.predictedEndTranslation.height,
                    0
                )
                let shouldDismiss = translation > max(110, height * 0.15)
                    || predictedTranslation > height * 0.26

                if shouldDismiss {
                    withAnimation(reduceMotion ? nil : NowPlayingAnimation.dismiss) {
                        isPresented = false
                    }
                } else {
                    withAnimation(reduceMotion ? nil : NowPlayingAnimation.dismiss) {
                        dragOffset = 0
                    }
                }
            }
    }
}

private struct PlayerPresentationKey: EnvironmentKey {
    static let defaultValue = Binding<Bool>.constant(false)
}

extension EnvironmentValues {
    var playerPresentation: Binding<Bool> {
        get { self[PlayerPresentationKey.self] }
        set { self[PlayerPresentationKey.self] = newValue }
    }
}
