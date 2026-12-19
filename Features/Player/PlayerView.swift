import SwiftUI

private enum PlayerDisplayMode: Equatable {
    case lyrics
    case coverFocus
}

struct PlayerView: View {
    var safeAreaInsets: EdgeInsets = EdgeInsets()
    var contentTopShift: CGFloat = 0
    var contentOpacity: Double = 1
    var contentScale: CGFloat = 1
    var onDismiss: (() -> Void)?
    var onDisplayModeChanged: ((Bool) -> Void)?
    var onOpenAlbum: ((SubsonicAlbum) -> Void)?
    var onOpenArtist: ((SubsonicArtist) -> Void)?
    @Environment(AppSettings.self) private var settings
    @Environment(PlayerStore.self) private var player
    @Environment(NavidromeSession.self) private var session
    @Environment(FavoritesStore.self) private var favorites
    @Environment(SleepTimerController.self) private var sleepTimer
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var coverMorphNamespace
    @State private var displayMode: PlayerDisplayMode = .lyrics
    @State private var coverIdleSecondsRemaining = Self.coverAutoReturnSeconds
    @State private var coverIdleTask: Task<Void, Never>?
    @State private var lyricsStore: NaviLyricsStore?
    @State private var highlightedLyricID: LyricLine.ID?
    @State private var lyricsReloadRevision = 0
    @State private var handledLyricsReloadRevision = 0
    @State private var showQueue = false
    @State private var showMoreActions = false
    @State private var showSongInsight = false
    @State private var showLyricsPicker = false
    @State private var showSleepTimer = false
    @State private var showDiagnosticReport = false
    @State private var capturedDiagnosticSnapshot: PlaybackDiagnosticsLog.LivePlaybackSnapshot?
    @State private var showPlaylistPicker = false
    @State private var showFlagTrackIssue = false
    @State private var showPersonalCenter = false
    @State private var exportedLRCURL: IdentifiableURL?
    @State private var favoriteHapticTrigger = 0
    @State private var transportHapticTrigger = 0
    @State private var modeHapticTrigger = 0
    @State private var scrubReleaseHapticTrigger = 0

    private static let coverAutoReturnSeconds = 15

    init(
        safeAreaInsets: EdgeInsets = EdgeInsets(),
        contentTopShift: CGFloat = 0,
        contentOpacity: Double = 1,
        contentScale: CGFloat = 1,
        onDismiss: (() -> Void)? = nil,
        onDisplayModeChanged: ((Bool) -> Void)? = nil,
        onOpenAlbum: ((SubsonicAlbum) -> Void)? = nil,
        onOpenArtist: ((SubsonicArtist) -> Void)? = nil
    ) {
        self.safeAreaInsets = safeAreaInsets
        self.contentTopShift = contentTopShift
        self.contentOpacity = contentOpacity
        self.contentScale = contentScale
        self.onDismiss = onDismiss
        self.onDisplayModeChanged = onDisplayModeChanged
        self.onOpenAlbum = onOpenAlbum
        self.onOpenArtist = onOpenArtist
    }

    var body: some View {
        ZStack(alignment: .top) {
            playerBackground

            GeometryReader { proxy in
                VStack(spacing: 0) {
                    if displayMode == .coverFocus, let song = player.currentSong {
                        PlayerCoverFocusView(
                            song: song,
                            isPlaying: player.isPlaying,
                            namespace: coverMorphNamespace,
                            artworkMatchID: "player-cover-morph",
                            isFavorite: isCurrentSongFavorite,
                            isFavoriteUpdating: favorites.isUpdating(songID: song.id),
                            hasLyrics: !(lyricsStore?.lyrics.isEmpty ?? true),
                            activeLyricLine: activeLyricLine,
                            nextLyricLine: nextLyricLineAfterActive,
                            idleSecondsRemaining: coverIdleSecondsRemaining,
                            sleepTimerBadge: sleepTimer.badgeText,
                            canOpenArtist: !song.artist.isEmpty && onOpenArtist != nil,
                            canOpenAlbum: matchingAlbumForCurrentSong != nil && onOpenAlbum != nil,
                            canPickOnlineLyrics: !session.isDemoMode && lyricsStore != nil,
                            lyricsExcerpt: currentLyricsExcerpt,
                            accountKey: session.client.map { NaviLyricsStore.accountCacheKey(for: $0) } ?? "",
                            legacyAccountKey: session.client.map { NaviLyricsStore.legacyAccountCacheKey(for: $0) },
                            onReturnToLyrics: {
                                switchDisplayMode(to: .lyrics, userInitiated: true)
                            },
                            onToggleFavorite: {
                                favoriteHapticTrigger &+= 1
                                toggleCurrentSongFavorite(song)
                            },
                            onOpenArtist: {
                                openCurrentSongArtist()
                            },
                            onOpenAlbum: {
                                if let album = matchingAlbumForCurrentSong {
                                    onOpenAlbum?(album)
                                }
                            },
                            onOpenAIInsight: {
                                showSongInsight = true
                            },
                            onOpenLyricsPicker: {
                                showLyricsPicker = true
                            },
                            onOpenSleepTimer: {
                                showSleepTimer = true
                            },
                            onOpenQueue: {
                                showQueue = true
                            },
                            onAddToPlaylist: {
                                showPlaylistPicker = true
                            },
                            onOpenMoreActions: {
                                showMoreActions = true
                            },
                            onUserInteraction: {
                                resetCoverIdleTimer()
                            }
                        )
                    } else {
                        songInfo
                        if sleepTimer.isActive, let badge = sleepTimer.badgeText {
                            Button {
                                showSleepTimer = true
                            } label: {
                                Label("睡眠定时 \(badge)", systemImage: "moon.zzz.fill")
                                    .font(.caption2.weight(.medium).monospacedDigit())
                                    .foregroundStyle(.purple)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(Color.purple.opacity(0.18), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .padding(.bottom, 4)
                        }
                        lyricsArea
                    }
                    controls
                }
                // Timed lyrics are assembled from many attributed runs
                // and can report an ideal width larger than the device.
                .frame(
                    width: max(proxy.size.width - 32, 1),
                    height: proxy.size.height
                )
                .frame(width: proxy.size.width, height: proxy.size.height)
                .clipped()
                .onChange(
                    of: player.currentSong?.id,
                    initial: true
                ) { _, _ in
                    highlightedLyricID = nil
                    switchDisplayMode(to: preferredInitialDisplayMode, animated: false)
                }
                .onChange(of: hasAnySheetPresented) { _, presented in
                    if presented {
                        coverIdleTask?.cancel()
                    } else if displayMode == .coverFocus {
                        resetCoverIdleTimer()
                    }
                }
                .onChange(of: displayMode, initial: true) { _, mode in
                    onDisplayModeChanged?(mode == .coverFocus)
                }
                .onDisappear {
                    coverIdleTask?.cancel()
                    onDisplayModeChanged?(false)
                }
            }
            .padding(.top, safeAreaInsets.top)
            .padding(.bottom, safeAreaInsets.bottom)
            .padding(.leading, safeAreaInsets.leading)
            .padding(.trailing, safeAreaInsets.trailing)
            .overlay(alignment: .top) {
                Button {
                    onDismiss?()
                } label: {
                    Image(systemName: "chevron.compact.down")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(
                            NaviTheme.primaryInk(for: colorScheme)
                                .opacity(colorScheme == .dark ? 0.44 : 0.30)
                        )
                        .padding(.top, safeAreaInsets.top + 2)
                        .padding(.bottom, 8)
                        .padding(.horizontal, 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("收起播放器")
            }
            .offset(y: -contentTopShift)
            .scaleEffect(contentScale, anchor: .top)
            .opacity(contentOpacity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(
            \.effectiveLyricsRefreshRate,
            settings.lyricsHighFrameRateEnabled ? .standard : .efficient
        )
        .task(id: lyricsLoadRequest) {
            await loadLyrics()
        }
        .onChange(of: player.nextSong?.id, initial: true) { _, _ in
            prefetchNextLyrics()
        }
        .onChange(of: player.isRestoringPlayback) { wasRestoring, isRestoring in
            if wasRestoring && !isRestoring {
                updateHighlight(at: player.estimatedProgress())
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            let phaseName: String = switch newPhase {
            case .active: "active"
            case .inactive: "inactive"
            case .background: "background"
            @unknown default: "other"
            }
            PlaybackDiagnosticsLog.shared.record(
                category: "Lifecycle",
                event: "scenePhase",
                fields: [
                    "phase": phaseName,
                    "playing": "\(player.isPlaying)",
                    "progress": PlaybackDiagnosticsLog.fmtSeconds(player.progress),
                ]
            )
        }
        .alert(
            "歌词提示",
            isPresented: Binding(
                get: { lyricsStore?.onlineFetchNotice != nil },
                set: { isPresented in
                    if !isPresented {
                        lyricsStore?.dismissOnlineFetchNotice()
                    }
                }
            )
        ) {
            Button("好", role: .cancel) {
                lyricsStore?.dismissOnlineFetchNotice()
            }
        } message: {
            Text(lyricsStore?.onlineFetchNotice ?? "")
        }
        .sheet(isPresented: $showQueue) {
            PlayerQueueView()
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showSongInsight) {
            if let song = player.currentSong,
               let client = session.client {
                let excerpt = (lyricsStore?.lyrics ?? [])
                    .map(\.text)
                    .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    .prefix(20)
                    .joined(separator: "\n")
                AIMusicInsightSheet(
                    target: .song(
                        id: song.id,
                        title: song.title,
                        artist: song.artist,
                        album: song.album,
                        lyricsExcerpt: excerpt.isEmpty ? nil : excerpt
                    ),
                    artworkURL: song.artworkURL,
                    accountKey: NaviLyricsStore.accountCacheKey(for: client),
                    legacyAccountKey: NaviLyricsStore.legacyAccountCacheKey(for: client)
                )
            }
        }
        .sheet(isPresented: $showMoreActions) {
            if let song = player.currentSong {
                PlayerMoreActionsSheet(
                    song: song,
                    lyricsHeader: lyricsMenuHeader,
                    isCoverFocusMode: displayMode == .coverFocus,
                    isHeartbeatModeEnabled: player.isHeartbeatModeEnabled,
                    sleepTimerBadge: sleepTimer.badgeText,
                    canOpenArtist: !song.artist.isEmpty && onOpenArtist != nil,
                    canOpenAlbum: matchingAlbumForCurrentSong != nil && onOpenAlbum != nil,
                    canOpenQueue: !player.queue.isEmpty,
                    canPickOnlineLyrics: !session.isDemoMode && lyricsStore != nil,
                    isUserSelectedOverride: lyricsStore?.isUserSelectedOverride == true,
                    hasLyrics: !(lyricsStore?.lyrics.isEmpty ?? true),
                    isTranslatingWithAI: lyricsStore?.isTranslatingWithAI == true,
                    canExportLRC: !(lyricsStore?.exportableLRC?.isEmpty ?? true),
                    onToggleDisplayMode: {
                        showMoreActions = false
                        switchDisplayMode(
                            to: displayMode == .coverFocus ? .lyrics : .coverFocus,
                            userInitiated: true
                        )
                    },
                    onToggleHeartbeatMode: {
                        let next = !player.isHeartbeatModeEnabled
                        player.setHeartbeatMode(next)
                        AnalyticsEventStore.shared.trackUI(
                            "toggle_heartbeat_mode",
                            screen: "player_more",
                            properties: ["enabled": "\(next)"]
                        )
                        showMoreActions = false
                    },
                    onShowSleepTimer: {
                        showMoreActions = false
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(260))
                            showSleepTimer = true
                        }
                    },
                    onShowSongInsight: {
                        showMoreActions = false
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(260))
                            showSongInsight = true
                        }
                    },
                    onAddToPlaylist: {
                        showMoreActions = false
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(260))
                            showPlaylistPicker = true
                        }
                    },
                    onOpenArtist: {
                        showMoreActions = false
                        openCurrentSongArtist()
                    },
                    onOpenAlbum: {
                        showMoreActions = false
                        if let album = matchingAlbumForCurrentSong {
                            onOpenAlbum?(album)
                        }
                    },
                    onOpenQueue: {
                        showMoreActions = false
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(260))
                            showQueue = true
                        }
                    },
                    onTranslateWithAI: {
                        showMoreActions = false
                        translateLyricsWithAIManually()
                    },
                    onPickOnlineLyrics: {
                        showMoreActions = false
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(260))
                            showLyricsPicker = true
                        }
                    },
                    onExportLRC: {
                        showMoreActions = false
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(260))
                            exportCurrentLRC(for: song)
                        }
                    },
                    onRestoreOrReloadServerLyrics: {
                        showMoreActions = false
                        if lyricsStore?.isUserSelectedOverride == true {
                            restoreServerLyricsManually()
                        } else {
                            lyricsReloadRevision &+= 1
                        }
                    },
                    onReportIssue: {
                        capturedDiagnosticSnapshot = makeCurrentDiagnosticSnapshot()
                        showMoreActions = false
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(260))
                            showDiagnosticReport = true
                        }
                    },
                    onFlagTrackIssue: {
                        showMoreActions = false
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(260))
                            showFlagTrackIssue = true
                        }
                    },
                    onOpenPersonalCenter: {
                        showMoreActions = false
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(260))
                            showPersonalCenter = true
                        }
                    }
                )
            }
        }
        .sheet(isPresented: $showPersonalCenter) {
            SettingsView()
        }
        .sheet(isPresented: $showFlagTrackIssue) {
            if let song = player.currentSong {
                TrackIssueFlagSheet(
                    track: FlaggableTrack(song: song, progress: player.progress),
                    screen: "player"
                )
            }
        }
        .sheet(isPresented: $showLyricsPicker) {
            if let song = player.currentSong, let lyricsStore {
                LyricsCandidatePickerSheet(
                    song: song,
                    lyricsStore: lyricsStore,
                    onApplied: {
                        updateHighlight(at: player.estimatedProgress())
                        triggerAutoTranslationIfNeeded(for: song, in: lyricsStore)
                        if displayMode == .coverFocus {
                            switchDisplayMode(to: .lyrics)
                        }
                    },
                    onRestored: {
                        updateHighlight(at: player.estimatedProgress())
                        triggerAutoTranslationIfNeeded(for: song, in: lyricsStore)
                    }
                )
            }
        }
        .sheet(isPresented: $showSleepTimer) {
            SleepTimerSheet()
        }
        .sheet(isPresented: $showDiagnosticReport) {
            DiagnosticReportSheet(snapshot: capturedDiagnosticSnapshot)
        }
        .sheet(item: $exportedLRCURL) { item in
            ShareSheet(activityItems: [item.url])
        }
        .sheet(isPresented: $showPlaylistPicker) {
            if let client = session.client,
               let song = player.currentSong {
                PlaylistSelectionView(
                    client: client,
                    songs: [song.asSubsonicSong(isStarred: isCurrentSongFavorite)]
                )
            }
        }
        .sensoryFeedback(.impact(weight: .medium, intensity: 0.85), trigger: favoriteHapticTrigger)
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.7), trigger: transportHapticTrigger)
        .sensoryFeedback(.selection, trigger: modeHapticTrigger)
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.5), trigger: scrubReleaseHapticTrigger)
        .sensoryFeedback(.selection, trigger: player.seekRevision)
    }

    // MARK: 歌曲信息

    private var songInfo: some View {
        HStack(spacing: 10) {
            Button {
                switchDisplayMode(to: .coverFocus, userInitiated: true)
            } label: {
                HStack(spacing: 10) {
                    LibraryArtwork(
                        url: player.currentSong?.artworkURL,
                        size: 50
                    )
                    .matchedGeometryEffect(
                        id: "player-cover-morph",
                        in: coverMorphNamespace
                    )

                    VStack(alignment: .leading, spacing: 3) {
                        Text(player.currentSong?.title ?? "未在播放")
                            .font(.title3.bold())
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .minimumScaleFactor(0.88)
                        Text(songSubtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.9)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .accessibilityHint("点按放大封面并查看歌曲信息与 AI 标签")

            HStack(spacing: 0) {
                if let song = player.currentSong, session.client != nil {
                    Button {
                        favoriteHapticTrigger &+= 1
                        toggleCurrentSongFavorite(song)
                    } label: {
                        Group {
                            if favorites.isUpdating(songID: song.id) {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: isCurrentSongFavorite ? "heart.fill" : "heart")
                                    .font(.title3)
                                    .foregroundStyle(isCurrentSongFavorite ? NaviTheme.accent(for: colorScheme) : NaviTheme.primaryInk(for: colorScheme))
                                    .symbolEffect(.bounce, value: isCurrentSongFavorite)
                            }
                        }
                        .frame(width: 34, height: 34)
                    }
                    .buttonStyle(.plain)
                    .disabled(favorites.isUpdating(songID: song.id))
                    .accessibilityLabel(isCurrentSongFavorite ? "取消收藏" : "收藏歌曲")

                    Button {
                        showMoreActions = true
                    } label: {
                        Image(systemName: "ellipsis.circle.fill")
                            .font(.title3)
                            .symbolRenderingMode(.hierarchical)
                            .frame(width: 34, height: 34)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("更多操作")
                }

                Button {
                    showQueue = true
                } label: {
                    Image(systemName: "list.bullet")
                        .font(.title3)
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .disabled(player.queue.isEmpty)
                .accessibilityLabel("播放队列")
            }
        }
        .padding(.top, 22)
        .padding(.bottom, 10)
    }

    private var lyricsMenuHeader: String {
        guard let store = lyricsStore,
              let origin = store.lyricsOrigin else {
            return "歌词"
        }
        let cacheTag = store.loadedFromLocalCache ? " · 本机缓存" : ""
        return "歌词来源：\(origin.displayLabel)\(cacheTag)"
    }

    private var isCurrentSongFavorite: Bool {
        guard let song = player.currentSong else { return false }
        return favorites.isFavorite(songID: song.id)
    }

    private var matchingAlbumForCurrentSong: SubsonicAlbum? {
        guard let song = player.currentSong, !song.album.isEmpty else { return nil }
        return session.albums.first {
            $0.title == song.album && (song.artist.isEmpty || $0.artist == song.artist)
        } ?? session.albums.first { $0.title == song.album }
    }

    private func toggleCurrentSongFavorite(_ song: NowPlayingSong) {
        guard let client = session.client else { return }
        let subsonicSong = song.asSubsonicSong(isStarred: isCurrentSongFavorite)
        Task {
            if let liked = await favorites.toggle(song: subsonicSong, using: client),
               !session.isDemoMode {
                let properties = player.recommendationFeedbackProperties(
                    songID: song.id,
                    action: liked ? "favorite" : "unfavorite"
                )
                AnalyticsEventStore.shared.trackUI(
                    "recommendation_feedback",
                    screen: "player",
                    properties: properties
                )
            }
        }
    }

    private var songSubtitle: String {
        guard let song = player.currentSong else { return "" }
        return [song.artist, song.album]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    private var playerBackground: some View {
        DynamicArtworkBackground(
            artworkURL: player.currentSong?.artworkURL,
            seed: player.currentSong.map { $0.album.isEmpty ? $0.title : $0.album } ?? "NaviLyrics",
            isAnimating: player.isPlaying
        )
    }

    // MARK: 歌词区

    @ViewBuilder
    private var lyricsArea: some View {
        if player.currentSong == nil {
            ContentUnavailableView(
                "选择一首歌",
                systemImage: "text.quote",
                description: Text("从音乐库打开歌曲后显示歌词")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let lyricsStore {
            Group {
                if lyricsStore.isLoading || (lyricsStore.isFetchingOnlineLyrics && lyricsStore.lyrics.isEmpty) {
                    ProgressView(
                        lyricsStore.isFetchingOnlineLyrics
                            ? "正在匹配网络歌词…"
                            : "正在载入歌词…"
                    )
                } else if lyricsStore.lyrics.isEmpty {
                    ContentUnavailableView {
                        Label("暂无歌词", systemImage: "quote.bubble")
                    } description: {
                        Text(lyricsStore.errorMessage ?? "当前歌曲暂无歌词")
                    } actions: {
                        HStack(spacing: 12) {
                            Button("重试") { lyricsReloadRevision &+= 1 }
                                .buttonStyle(.bordered)
                            if !session.isDemoMode {
                                Button("获取网络歌词") {
                                    fetchOnlineLyricsManually()
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                    }
                } else {
                    AppleMusicLyricsView(
                        lyrics: lyricsStore.lyrics,
                        errorMessage: lyricsStore.errorMessage,
                        highlightedLyricID: highlightedLyricID,
                        isActive: player.isPlaying,
                        isInterfaceHidden: false,
                        bottomOverlayHeight: 0,
                        onInterfaceInteraction: {},
                        onInterfaceVisibilityChange: { _ in },
                        onInitialFocusPrepared: {}
                    )
                    .overlay(alignment: .top) {
                        if lyricsStore.isTranslatingWithAI {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.mini)
                                Text("正在意境翻译…")
                                    .font(.caption2.weight(.medium))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.top, 6)
                            .transition(.opacity)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ProgressView("正在准备歌词…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: 控制

    private var controls: some View {
        VStack(spacing: 10) {
            if let errorMessage = player.playbackErrorMessage {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(errorMessage)
                        .font(.footnote)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Button("重试") { player.retryPlayback() }
                        .font(.footnote.weight(.semibold))
                        .frame(minHeight: 44)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
            } else if player.isRestoringPlayback {
                Label("正在恢复播放位置…", systemImage: "clock.arrow.circlepath")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            PlayerProgressSection(
                onTimeChanged: { time in
                    updateHighlight(at: time)
                },
                onScrubReleased: {
                    scrubReleaseHapticTrigger &+= 1
                }
            )

            HStack(spacing: 0) {
                playbackModeButton(
                    systemImage: "shuffle",
                    isActive: player.isShuffleEnabled,
                    accessibilityLabel: player.isShuffleEnabled ? "随机播放：开启" : "随机播放：关闭"
                ) {
                    modeHapticTrigger &+= 1
                    player.toggleShuffle()
                }

                Spacer(minLength: 8)

                Button {
                    transportHapticTrigger &+= 1
                    player.playPrevious()
                } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.title2)
                        .frame(width: 44, height: 44)
                }
                .disabled(!player.canPlayPrevious)
                .accessibilityLabel("上一首")

                Spacer(minLength: 8)

                Button {
                    transportHapticTrigger &+= 1
                    player.togglePlayPause()
                } label: {
                    ZStack {
                        Image(
                            systemName: player.isPlaying
                                ? "pause.circle.fill"
                                : "play.circle.fill"
                        )
                        .font(.system(size: 58))
                        if player.isBuffering || player.isRestoringPlayback {
                            Circle()
                                .fill(
                                    colorScheme == .dark
                                        ? Color.black.opacity(0.48)
                                        : Color.white.opacity(0.72)
                                )
                                .frame(width: 44, height: 44)
                            ProgressView()
                                .tint(
                                    colorScheme == .dark
                                        ? .white
                                        : .accentColor
                                )
                        }
                    }
                }
                .disabled(!player.canTogglePlayback)
                .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
                .accessibilityValue(player.isRestoringPlayback ? "正在恢复播放位置" : (player.isBuffering ? "正在缓冲" : ""))

                Spacer(minLength: 8)

                Button {
                    transportHapticTrigger &+= 1
                    player.playNext()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.title2)
                        .frame(width: 44, height: 44)
                }
                .disabled(!player.canPlayNext)
                .accessibilityLabel("下一首")

                Spacer(minLength: 8)

                playbackModeButton(
                    systemImage: player.repeatMode.systemImage,
                    isActive: player.repeatMode.isActive,
                    accessibilityLabel: player.repeatMode.accessibilityLabel
                ) {
                    modeHapticTrigger &+= 1
                    player.cycleRepeatMode()
                }
            }
            .padding(.horizontal, 4)
            .buttonStyle(.plain)
        }
        .padding(.vertical, 14)
    }

    private func playbackModeButton(
        systemImage: String,
        isActive: Bool,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 18, weight: isActive ? .semibold : .regular))
                Circle()
                    .fill(isActive ? Color.accentColor : Color.clear)
                    .frame(width: 4, height: 4)
            }
            .foregroundStyle(
                isActive
                    ? Color.accentColor
                    : (colorScheme == .dark ? Color.white.opacity(0.7) : Color.secondary)
            )
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    // MARK: 逻辑

    private var lyricsLoadRequest: LyricsLoadRequest {
        LyricsLoadRequest(
            songID: player.currentSong?.id,
            revision: lyricsReloadRevision
        )
    }

    private func loadLyrics() async {
        highlightedLyricID = nil
        guard let song = player.currentSong,
              let client = session.client else {
            lyricsStore = nil
            return
        }

        let forceReload = lyricsReloadRevision != handledLyricsReloadRevision
        handledLyricsReloadRevision = lyricsReloadRevision

        let store: NaviLyricsStore
        if let existing = lyricsStore,
           existing.client.connectionID == client.connectionID {
            existing.allowsExternalFallback = settings.onlineLyricsFallbackEnabled
            store = existing
        } else {
            store = NaviLyricsStore(
                client: client,
                allowsExternalFallback: settings.onlineLyricsFallbackEnabled
            )
            lyricsStore = store
        }
        await store.load(for: song, forceReload: forceReload)
        guard !Task.isCancelled,
              player.currentSong?.id == song.id else {
            return
        }
        updateHighlight(at: player.estimatedProgress())
        store.prefetch(for: player.nextSong)
        triggerAutoTranslationIfNeeded(for: song, in: store)
        // Instrumental or no-lyrics songs automatically rest in Cover Focus Mode
        // instead of leaving an empty "no lyrics" void on screen.
        if store.lyrics.isEmpty {
            switchDisplayMode(to: .coverFocus)
        } else if displayMode == .coverFocus {
            resetCoverIdleTimer()
        }
    }

    private var hasAnySheetPresented: Bool {
        showQueue || showMoreActions || showSongInsight || showLyricsPicker
            || showSleepTimer || showDiagnosticReport || showPlaylistPicker
            || showFlagTrackIssue || showPersonalCenter
    }

    private var preferredInitialDisplayMode: PlayerDisplayMode {
        switch settings.playerDefaultView {
        case .lyrics: .lyrics
        case .coverFocus: .coverFocus
        case .rememberLast: settings.playerLastUsedCoverFocus ? .coverFocus : .lyrics
        }
    }

    private var currentLyricsExcerpt: String? {
        let excerpt = (lyricsStore?.lyrics ?? [])
            .map(\.text)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .prefix(20)
            .joined(separator: "\n")
        return excerpt.isEmpty ? nil : excerpt
    }

    private var activeLyricLine: LyricLine? {
        guard let lines = lyricsStore?.lyrics, !lines.isEmpty else { return nil }
        if let highlightedLyricID,
           let matched = lines.first(where: { $0.id == highlightedLyricID }) {
            return matched
        }
        return lines.first
    }

    private var nextLyricLineAfterActive: LyricLine? {
        guard let lines = lyricsStore?.lyrics, !lines.isEmpty else { return nil }
        guard let active = activeLyricLine,
              let index = lines.firstIndex(where: { $0.id == active.id }),
              lines.indices.contains(index + 1) else {
            return nil
        }
        return lines[index + 1]
    }

    private func switchDisplayMode(
        to mode: PlayerDisplayMode,
        animated: Bool = true,
        userInitiated: Bool = false
    ) {
        let animation: Animation? = (animated && !reduceMotion)
            ? .spring(response: 0.42, dampingFraction: 0.86)
            : nil
        withAnimation(animation) {
            displayMode = mode
        }
        if userInitiated {
            settings.playerLastUsedCoverFocus = (mode == .coverFocus)
        }
        if mode == .coverFocus {
            resetCoverIdleTimer()
        } else {
            coverIdleTask?.cancel()
            coverIdleTask = nil
        }
    }

    private func resetCoverIdleTimer() {
        coverIdleTask?.cancel()
        coverIdleTask = nil
        guard displayMode == .coverFocus,
              settings.playerDefaultView != .coverFocus,
              !(lyricsStore?.lyrics.isEmpty ?? true),
              !hasAnySheetPresented else {
            coverIdleSecondsRemaining = 0
            return
        }
        coverIdleSecondsRemaining = Self.coverAutoReturnSeconds
        coverIdleTask = Task { @MainActor in
            while coverIdleSecondsRemaining > 0 {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      displayMode == .coverFocus,
                      !(lyricsStore?.lyrics.isEmpty ?? true),
                      !hasAnySheetPresented else {
                    return
                }
                coverIdleSecondsRemaining -= 1
            }
            if displayMode == .coverFocus,
               !(lyricsStore?.lyrics.isEmpty ?? true),
               !hasAnySheetPresented {
                switchDisplayMode(to: .lyrics)
            }
        }
    }

    private func openCurrentSongArtist() {
        guard let artistName = player.currentSong?.artist,
              !artistName.isEmpty,
              let onOpenArtist else {
            return
        }
        Task {
            if let resolved = await session.resolveArtist(named: artistName) {
                onOpenArtist(resolved)
            }
        }
    }

    private func restoreServerLyricsManually() {
        guard let song = player.currentSong,
              let store = lyricsStore else {
            return
        }
        let songID = song.id
        Task {
            await store.restoreServerLyrics(for: song)
            guard player.currentSong?.id == songID else { return }
            updateHighlight(at: player.estimatedProgress())
            triggerAutoTranslationIfNeeded(for: song, in: store)
        }
    }

    private func prefetchNextLyrics() {
        guard let nextSong = player.nextSong,
              let client = session.client else {
            lyricsStore?.prefetch(for: nil)
            return
        }
        let store: NaviLyricsStore
        if let existing = lyricsStore,
           existing.client.connectionID == client.connectionID {
            existing.allowsExternalFallback = settings.onlineLyricsFallbackEnabled
            store = existing
        } else {
            store = NaviLyricsStore(
                client: client,
                allowsExternalFallback: settings.onlineLyricsFallbackEnabled
            )
            lyricsStore = store
        }
        store.prefetch(for: nextSong)
    }

    private func exportCurrentLRC(for song: NowPlayingSong) {
        guard let lrcText = lyricsStore?.exportableLRC,
              !lrcText.isEmpty else {
            return
        }
        let fileName = LRCFormatter.suggestedFileName(for: song.title)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(fileName)
        do {
            try Data(lrcText.utf8).write(to: url, options: .atomic)
            exportedLRCURL = IdentifiableURL(url: url)
        } catch {
            // Best-effort temporary file write for share sheet export.
        }
    }

    private func fetchOnlineLyricsManually() {
        guard let song = player.currentSong,
              let client = session.client else {
            return
        }
        let store: NaviLyricsStore
        if let existing = lyricsStore,
           existing.client.connectionID == client.connectionID {
            existing.allowsExternalFallback = settings.onlineLyricsFallbackEnabled
            store = existing
        } else {
            store = NaviLyricsStore(
                client: client,
                allowsExternalFallback: settings.onlineLyricsFallbackEnabled
            )
            lyricsStore = store
        }
        let songID = song.id
        Task {
            await store.loadFromOnlineLyrics(for: song)
            guard player.currentSong?.id == songID else { return }
            updateHighlight(at: player.estimatedProgress())
            triggerAutoTranslationIfNeeded(for: song, in: store)
        }
    }

    private func triggerAutoTranslationIfNeeded(
        for song: NowPlayingSong,
        in store: NaviLyricsStore
    ) {
        guard settings.aiAutoTranslateLyrics,
              settings.lyricsTranslationEnabled,
              let aiConfig = settings.aiConfiguration,
              DeepSeekService.needsChineseTranslation(lines: store.lyrics) else {
            return
        }
        let songID = song.id
        Task {
            await store.translateLyricsWithAI(
                for: song,
                configuration: aiConfig,
                isAutomatic: true
            )
            guard player.currentSong?.id == songID else { return }
            updateHighlight(at: player.estimatedProgress())
        }
    }

    private func translateLyricsWithAIManually() {
        guard let song = player.currentSong,
              let store = lyricsStore,
              !store.lyrics.isEmpty else {
            return
        }
        guard let aiConfig = settings.aiConfiguration else {
            store.presentNotice("尚未开启 AI 助手，请前往「个人中心 → AI 赏析与意境翻译」完成配置后即可逐行意境翻译。")
            return
        }
        let songID = song.id
        Task {
            await store.translateLyricsWithAI(
                for: song,
                configuration: aiConfig,
                isAutomatic: false
            )
            guard player.currentSong?.id == songID else { return }
            updateHighlight(at: player.estimatedProgress())
        }
    }

    private func makeCurrentDiagnosticSnapshot() -> PlaybackDiagnosticsLog.LivePlaybackSnapshot? {
        let loadedLyrics = lyricsStore?.lyrics ?? []
        let advance = settings.effectiveLyricsAdvanceTime(for: loadedLyrics)
        return player.makeDiagnosticSnapshot(
            lyrics: loadedLyrics,
            lyricsOrigin: lyricsStore?.lyricsOrigin?.rawValue ?? "none",
            lyricsFromCache: lyricsStore?.loadedFromLocalCache ?? false,
            lyricsAdvanceTime: advance,
            highlightedLyricID: highlightedLyricID
        )
    }

    private func updateHighlight(at time: TimeInterval) {
        guard let store = lyricsStore, !store.lyrics.isEmpty else {
            highlightedLyricID = nil
            return
        }
        let advance = settings.effectiveLyricsAdvanceTime(for: store.lyrics)
        let current = LyricPlaybackTimeline.position(
            at: max(time + advance, 0),
            in: store.lyrics
        ).highlightedLyricID
        if highlightedLyricID != current {
            highlightedLyricID = current
        }
    }
}

/// Isolated progress bar + timestamps so 4Hz `player.progress` ticks do not
/// re-evaluate the parent `PlayerView`, `DynamicArtworkBackground`, or `AppleMusicLyricsView`.
/// Uses a custom Apple Music-style `DragGesture` scrub bar instead of SwiftUI `Slider`
/// to avoid the iOS 26/27 `onEditingChanged` bug that fires 120Hz seeks during drag.
private struct PlayerProgressSection: View {
    @Environment(PlayerStore.self) private var player
    @Environment(\.colorScheme) private var colorScheme
    let onTimeChanged: (TimeInterval) -> Void
    let onScrubReleased: () -> Void
    @State private var currentTime: TimeInterval = 0
    @State private var isScrubbing = false
    @State private var scrubTime: TimeInterval = 0
    @State private var showQualityDetails = false

    var body: some View {
        VStack(spacing: 8) {
            scrubBar

            HStack {
                Text(timeString(displayedTime))
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 8)
                if let badge = player.activeAudioQualityBadge {
                    Button {
                        if badge.detail != nil {
                            showQualityDetails = true
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if badge.isLossless {
                                Image(systemName: "waveform")
                                    .font(.system(size: 9, weight: .bold))
                            }
                            Text(badge.label)
                                .font(.system(size: 10, weight: .semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(
                                    colorScheme == .dark
                                        ? Color.white.opacity(0.14)
                                        : Color.primary.opacity(0.08)
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showQualityDetails, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(badge.isLossless ? "无损音质" : "在线音质")
                                .font(.caption.weight(.bold))
                            if let detail = badge.detail {
                                Text(detail)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .presentationCompactAdaptation(.popover)
                    }
                    .accessibilityLabel("音质：\(badge.label)")
                }
                Spacer(minLength: 8)
                Text(player.duration > 0 ? "−\(timeString(max(player.duration - displayedTime, 0)))" : "--:--")
                    .lineLimit(1)
                    .fixedSize()
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(
                colorScheme == .dark
                    ? Color.white.opacity(0.72)
                    : Color.secondary
            )
        }
        .onChange(of: player.progress, initial: true) { _, time in
            guard !isScrubbing else { return }
            currentTime = time
            onTimeChanged(time)
        }
        .onChange(of: player.seekRevision) { _, _ in
            guard !isScrubbing else { return }
            let synced = player.estimatedProgress()
            currentTime = synced
            onTimeChanged(synced)
        }
        .onChange(of: player.currentSong?.id, initial: true) { _, _ in
            isScrubbing = false
            currentTime = player.progress
            scrubTime = player.progress
        }
    }

    private var isScrubEnabled: Bool {
        player.currentSong != nil && player.duration > 0
    }

    private var progressFraction: Double {
        guard player.duration > 0 else { return 0 }
        return min(max(displayedTime / player.duration, 0), 1)
    }

    private var scrubBar: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let trackHeight: CGFloat = isScrubbing ? 9 : 6
            let filledWidth = max(width * progressFraction, 0)

            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(
                        colorScheme == .dark
                            ? Color.white.opacity(0.24)
                            : Color.primary.opacity(0.14)
                    )
                    .frame(height: trackHeight)

                Capsule(style: .continuous)
                    .fill(colorScheme == .dark ? NaviTheme.warmWhite : NaviTheme.vermilion)
                    .frame(width: filledWidth, height: trackHeight)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .animation(.snappy(duration: 0.16), value: isScrubbing)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard isScrubEnabled else { return }
                        if !isScrubbing {
                            isScrubbing = true
                        }
                        let fraction = min(max(value.location.x / width, 0), 1)
                        let target = fraction * player.duration
                        scrubTime = target
                        currentTime = target
                        onTimeChanged(target)
                    }
                    .onEnded { value in
                        guard isScrubEnabled else { return }
                        let fraction = min(max(value.location.x / width, 0), 1)
                        let target = fraction * player.duration
                        isScrubbing = false
                        scrubTime = target
                        currentTime = target
                        onScrubReleased()
                        player.seek(to: target, source: "slider")
                        onTimeChanged(target)
                    }
            )
        }
        .frame(height: 28)
        .opacity(isScrubEnabled ? 1 : 0.45)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("播放进度")
        .accessibilityValue(timeString(displayedTime))
        .accessibilityAdjustableAction { direction in
            guard isScrubEnabled else { return }
            let delta: TimeInterval = direction == .increment ? 10 : -10
            let target = min(max(displayedTime + delta, 0), player.duration)
            currentTime = target
            player.seek(to: target, source: "accessibility")
            onTimeChanged(target)
        }
    }

    private var displayedTime: TimeInterval {
        isScrubbing ? scrubTime : currentTime
    }

    private func timeString(_ time: TimeInterval) -> String {
        guard time.isFinite else { return "0:00" }
        let normalized = max(time, 0)
        let minutes = Int(normalized) / 60
        let seconds = Int(normalized) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

private struct LyricsLoadRequest: Hashable {
    let songID: String?
    let revision: Int
}

struct PlayerQueueView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(PlayerStore.self) private var player
    @Environment(NavidromeSession.self) private var session
    @Environment(LibrarySongCatalogStore.self) private var catalog
    @Environment(PlaybackBehaviorStore.self) private var behavior
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var showSaveQueue = false
    @State private var editMode: EditMode = .inactive
    @State private var playlistSongsToAdd: [SubsonicSong]?
    @State private var snoozeBannerText: String?
    @State private var snoozeBannerTask: Task<Void, Never>?

    private var currentIndex: Int? {
        guard let queueIndex = player.queueIndex,
              player.queue.indices.contains(queueIndex) else {
            return nil
        }
        return queueIndex
    }

    private var previousIndices: [Int] {
        guard let currentIndex else { return [] }
        return Array(0..<currentIndex)
    }

    private var upcomingIndices: [Int] {
        guard let currentIndex else { return [] }
        return Array((currentIndex + 1)..<player.queue.count)
    }

    private var accent: Color {
        NaviTheme.accent(for: colorScheme)
    }

    var body: some View {
        NavigationStack {
            Group {
                if player.queue.isEmpty {
                    ContentUnavailableView(
                        "播放队列为空",
                        systemImage: "list.bullet"
                    )
                } else {
                    List {
                        if let currentIndex {
                            Section {
                                currentPlayingHeroRow(at: currentIndex)
                                    .listRowInsets(EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14))
                                    .listRowBackground(Color.clear)
                                    .listRowSeparator(.hidden)
                                    .moveDisabled(true)
                                    .deleteDisabled(true)

                                heartbeatCard
                                    .listRowInsets(EdgeInsets(top: 4, leading: 14, bottom: 6, trailing: 14))
                                    .listRowBackground(Color.clear)
                                    .listRowSeparator(.hidden)
                                    .moveDisabled(true)
                                    .deleteDisabled(true)

                                HStack(spacing: 10) {
                                    Button {
                                        player.toggleShuffle()
                                    } label: {
                                        Label(
                                            player.isShuffleEnabled ? "随机：开" : "随机播放",
                                            systemImage: "shuffle"
                                        )
                                        .font(.subheadline.weight(.medium))
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 36)
                                    }
                                    .buttonStyle(.bordered)
                                    .buttonBorderShape(.capsule)
                                    .tint(player.isShuffleEnabled ? accent : .secondary)

                                    Button {
                                        player.cycleRepeatMode()
                                    } label: {
                                        Label(
                                            repeatButtonTitle,
                                            systemImage: player.repeatMode.systemImage
                                        )
                                        .font(.subheadline.weight(.medium))
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 36)
                                    }
                                    .buttonStyle(.bordered)
                                    .buttonBorderShape(.capsule)
                                    .tint(player.repeatMode.isActive ? accent : .secondary)
                                }
                                .listRowInsets(EdgeInsets(top: 4, leading: 14, bottom: 6, trailing: 14))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .moveDisabled(true)
                                .deleteDisabled(true)
                            }

                            if !upcomingIndices.isEmpty {
                                Section {
                                    ForEach(upcomingIndices, id: \.self) { index in
                                        queueRow(at: index)
                                            .listRowBackground(NaviTheme.cardSurface(for: colorScheme))
                                    }
                                    .onDelete {
                                        removeItems(
                                            from: upcomingIndices,
                                            at: $0
                                        )
                                    }
                                    .onMove {
                                        moveItems(
                                            in: upcomingIndices,
                                            from: $0,
                                            to: $1
                                        )
                                    }
                                } header: {
                                    HStack {
                                        Text("接下来")
                                        Spacer()
                                        Text("\(upcomingIndices.count) 首")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                } footer: {
                                    if player.isHeartbeatModeEnabled {
                                        Text("心动模式运行中 · 队列接近末尾时将自动为你无缝续播")
                                    }
                                }
                            } else if player.isHeartbeatModeEnabled {
                                Section {
                                    HStack(spacing: 10) {
                                        if player.isHeartbeatReplenishing {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Image(systemName: "waveform.path.ecg")
                                                .foregroundStyle(accent)
                                        }
                                        Text(player.isHeartbeatReplenishing ? "正在为你续播心动曲目…" : "心动模式已就绪 · 播完本首自动接续下一批")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .listRowBackground(NaviTheme.cardSurface(for: colorScheme))
                                } header: {
                                    Text("接下来")
                                }
                            }

                            if !previousIndices.isEmpty {
                                Section("已播放 · \(previousIndices.count)") {
                                    ForEach(previousIndices, id: \.self) { index in
                                        queueRow(at: index)
                                            .listRowBackground(NaviTheme.cardSurface(for: colorScheme))
                                    }
                                    .onDelete {
                                        removeItems(
                                            from: previousIndices,
                                            at: $0
                                        )
                                    }
                                    .onMove {
                                        moveItems(
                                            in: previousIndices,
                                            from: $0,
                                            to: $1
                                        )
                                    }
                                }
                            }
                        } else {
                            Section("播放队列") {
                                ForEach(player.queue.indices, id: \.self) {
                                    index in
                                    queueRow(at: index)
                                        .listRowBackground(NaviTheme.cardSurface(for: colorScheme))
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .background(NaviTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
                }
            }
            .environment(\.editMode, $editMode)
            .sensoryFeedback(.selection, trigger: player.heartbeatSteerMode)
            .overlay(alignment: .bottom) {
                if let snoozeBannerText {
                    Text(snoozeBannerText)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color.black.opacity(0.84))
                        )
                        .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
                        .padding(.bottom, 18)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.25), value: snoozeBannerText)
            .navigationTitle("播放队列")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button {
                            withAnimation {
                                editMode = editMode == .active ? .inactive : .active
                            }
                        } label: {
                            Label(
                                editMode == .active ? "完成排序" : "调整队列顺序",
                                systemImage: "line.3.horizontal"
                            )
                        }
                        .disabled(player.queue.count < 2)

                        Button {
                            showSaveQueue = true
                        } label: {
                            Label("保存为歌单", systemImage: "plus.square.on.square")
                        }
                        .disabled(player.queue.isEmpty || session.client == nil)

                        Divider()

                        Button(role: .destructive) {
                            player.clearUpcomingQueue()
                        } label: {
                            Label(
                                player.isHeartbeatModeEnabled ? "清空待播（本首后停止）" : "清空待播队列",
                                systemImage: "trash"
                            )
                        }
                        .disabled(!player.canClearUpcomingQueue)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .accessibilityLabel("队列操作")
                    }
                    .disabled(player.queue.isEmpty)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if editMode == .active {
                        Button("完成排序") {
                            withAnimation { editMode = .inactive }
                        }
                    } else {
                        Button("完成") { dismiss() }
                    }
                }
            }
        }
        .sheet(isPresented: $showSaveQueue) {
            if let client = session.client {
                SaveQueueAsPlaylistView(
                    client: client,
                    songIDs: player.queue.map(\.id)
                )
            }
        }
        .sheet(
            isPresented: Binding(
                get: { playlistSongsToAdd != nil },
                set: { if !$0 { playlistSongsToAdd = nil } }
            )
        ) {
            if let client = session.client, let songs = playlistSongsToAdd {
                PlaylistSelectionView(client: client, songs: songs)
            }
        }
    }

    private func currentPlayingHeroRow(at index: Int) -> some View {
        let song = player.queue[index]
        return HStack(spacing: 14) {
            LibraryArtwork(url: song.artworkURL, size: 54)
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.14), radius: 10, y: 4)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Image(systemName: "waveform")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(accent)
                    Text("正在播放")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(accent)
                }
                Text(song.title)
                    .font(.headline.weight(.bold))
                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                    .lineLimit(1)
                Text(
                    [song.artist, song.album]
                        .filter { !$0.isEmpty }
                        .joined(separator: " · ")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(timeString(song.duration))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
    }

    private var heartbeatCard: some View {
        let nextSong = upcomingIndices.first.map { player.queue[$0] }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                if player.isHeartbeatReplenishing {
                    ProgressView()
                        .controlSize(.small)
                        .tint(accent)
                } else {
                    Image(systemName: "waveform.path.ecg")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(player.isHeartbeatModeEnabled ? accent : Color.secondary)
                }

                Text("心动模式")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))

                Spacer(minLength: 8)

                Toggle(
                    "",
                    isOn: Binding(
                        get: { player.isHeartbeatModeEnabled },
                        set: { enabled in
                            player.setHeartbeatMode(enabled)
                            AnalyticsEventStore.shared.trackUI(
                                "toggle_heartbeat_mode",
                                screen: "player_queue",
                                properties: ["enabled": "\(enabled)"]
                            )
                        }
                    )
                )
                .labelsHidden()
                .tint(accent)
            }

            Text(
                player.heartbeatStatusMessage
                    ?? (player.isHeartbeatModeEnabled
                        ? "顺着当前听感自动衔接，保留你手动插播的歌"
                        : "开启后按当前听感为你连续挑选相似曲目")
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            if player.isHeartbeatModeEnabled {
                let steerColumns = [
                    GridItem(.flexible(), spacing: 8),
                    GridItem(.flexible(), spacing: 8),
                ]
                LazyVGrid(columns: steerColumns, spacing: 8) {
                    ForEach(HeartbeatSteerMode.allCases) { mode in
                        let isSelected = player.heartbeatSteerMode == mode
                        Button {
                            player.setHeartbeatSteerMode(mode)
                            AnalyticsEventStore.shared.trackUI(
                                "heartbeat_steer_mode",
                                screen: "player_queue",
                                properties: ["mode": mode.rawValue]
                            )
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 5) {
                                    Image(systemName: mode.systemImage)
                                        .font(.caption2.weight(.bold))
                                    Text(mode.title)
                                        .font(.caption.weight(.bold))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(
                                    isSelected
                                        ? accent
                                        : NaviTheme.primaryInk(for: colorScheme)
                                )

                                Text(mode.subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .fill(
                                        isSelected
                                            ? accent.opacity(colorScheme == .dark ? 0.20 : 0.13)
                                            : NaviTheme.subtlePillSurface(for: colorScheme)
                                    )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(
                                        isSelected
                                            ? accent.opacity(colorScheme == .dark ? 0.55 : 0.45)
                                            : NaviTheme.hairlineBorder(for: colorScheme),
                                        lineWidth: isSelected ? 1 : 0.5
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(player.isHeartbeatReplenishing)
                    }
                }
                .padding(.top, 2)
            }

            if nextSong != nil || player.isHeartbeatModeEnabled {
                HStack(spacing: 10) {
                    if let nextSong {
                        HStack(spacing: 5) {
                            Text("下一首")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                            Text(nextSong.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 8)

                    if player.isHeartbeatModeEnabled {
                        Button {
                            if upcomingIndices.isEmpty {
                                player.requestHeartbeatReplenishNow(advanceWhenReady: false)
                            } else {
                                player.refreshHeartbeatUpcoming()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: upcomingIndices.isEmpty ? "sparkles" : "arrow.triangle.2.circlepath")
                                    .font(.caption2.weight(.semibold))
                                Text(
                                    player.isHeartbeatReplenishing
                                        ? "挑选中…"
                                        : (upcomingIndices.isEmpty ? "补充推荐" : "换一批")
                                )
                                .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(accent)
                        }
                        .buttonStyle(.plain)
                        .disabled(player.isHeartbeatReplenishing)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(
                    player.isHeartbeatModeEnabled
                        ? accent.opacity(colorScheme == .dark ? 0.14 : 0.08)
                        : NaviTheme.cardSurface(for: colorScheme)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    player.isHeartbeatModeEnabled
                        ? accent.opacity(colorScheme == .dark ? 0.30 : 0.22)
                        : NaviTheme.hairlineBorder(for: colorScheme),
                    lineWidth: 0.7
                )
        )
    }

    private func queueRow(at index: Int) -> some View {
        let song = player.queue[index]
        let isCurrent = player.queueIndex == index
        let isUpcoming = currentIndex.map { index > $0 } ?? false
        let showManualTag = player.isHeartbeatModeEnabled
            && !isCurrent
            && player.isManuallyQueued(at: index)
        let acousticReason: String? = (player.isHeartbeatModeEnabled && isUpcoming && !showManualTag)
            ? player.heartbeatReasonsBySongID[song.id]
            : nil
        return HStack(spacing: 10) {
            Button {
                player.playQueueItem(at: index)
                dismiss()
            } label: {
                HStack(spacing: 10) {
                    if isCurrent {
                        Image(systemName: "speaker.wave.2.fill")
                            .foregroundStyle(accent)
                            .frame(width: 24)
                    } else {
                        Text("\(index + 1)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 24)
                    }

                    LibraryArtwork(url: song.artworkURL, size: 40)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(song.title)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                            .lineLimit(2)
                        HStack(spacing: 6) {
                            Text(song.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if showManualTag {
                                Text("插播")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(accent)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(accent.opacity(0.14), in: Capsule())
                            }
                        }
                        if let acousticReason, !acousticReason.isEmpty {
                            Text(acousticReason)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(
                                    NaviTheme.subtlePillSurface(for: colorScheme),
                                    in: Capsule()
                                )
                                .lineLimit(1)
                                .padding(.top, 1)
                        }
                    }
                    Spacer(minLength: 6)
                    Text(timeString(song.duration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            if player.isHeartbeatModeEnabled, isUpcoming, !showManualTag, editMode == .inactive {
                Button {
                    snoozeQueueTrack(at: index)
                } label: {
                    Image(systemName: "minus.circle")
                        .font(.system(size: 17))
                        .foregroundStyle(.tertiary)
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("暂时不想听 \(song.title)")
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if session.client != nil {
                Button {
                    playlistSongsToAdd = [song.asSubsonicSong()]
                } label: {
                    Label("加入歌单", systemImage: "text.badge.plus")
                }
                .tint(.indigo)
            }
            if isUpcoming {
                Button {
                    snoozeQueueTrack(at: index)
                } label: {
                    Label("30 天不推荐", systemImage: "hand.thumbsdown")
                }
                .tint(.orange)
            }
        }
        .moveDisabled(isCurrent)
        .deleteDisabled(isCurrent)
    }

    private func snoozeQueueTrack(at index: Int) {
        guard let removed = player.snoozeAndRemoveQueueItem(at: index, behavior: behavior) else {
            return
        }
        AnalyticsEventStore.shared.trackUI(
            "recommendation_feedback",
            screen: "player_queue",
            properties: ["songID": removed.id, "action": "snooze_30d"]
        )
        snoozeBannerTask?.cancel()
        snoozeBannerText = "已屏蔽《\(removed.title)》30 天，不再自动推荐"
        snoozeBannerTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            snoozeBannerText = nil
        }
    }

    private func removeItems(from indices: [Int], at offsets: IndexSet) {
        let globalOffsets = offsets.compactMap { offset in
            indices.indices.contains(offset) ? indices[offset] : nil
        }
        player.removeQueueItems(at: IndexSet(globalOffsets))
    }

    private func moveItems(
        in indices: [Int],
        from offsets: IndexSet,
        to destination: Int
    ) {
        player.moveQueueItems(in: indices, from: offsets, to: destination)
    }

    private var repeatButtonTitle: String {
        switch player.repeatMode {
        case .off: "顺序播放"
        case .all: "列表循环"
        case .one: "单曲循环"
        }
    }

    private func timeString(_ time: TimeInterval) -> String {
        guard time.isFinite, time > 0 else { return "--:--" }
        return String(format: "%d:%02d", Int(time) / 60, Int(time) % 60)
    }
}

private struct SaveQueueAsPlaylistView: View {
    let client: SubsonicClient
    let songIDs: [String]

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var isSaving = false
    @State private var errorMessage: String?

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isSaving
            && !songIDs.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("歌单名称", text: $name)
                        .textInputAutocapitalization(.never)
                } footer: {
                    Text("将保存当前队列中的 \(songIDs.count) 首歌曲。")
                }
            }
            .navigationTitle("保存为歌单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { Task { await save() } }
                        .disabled(!canSave)
                }
            }
            .overlay {
                if isSaving {
                    ProgressView()
                        .padding(12)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .alert(
                "保存失败",
                isPresented: Binding(
                    get: { errorMessage != nil },
                    set: { isPresented in
                        if !isPresented { errorMessage = nil }
                    }
                )
            ) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "请稍后重试。")
            }
        }
        .presentationDetents([.medium])
    }

    private func save() async {
        let trimmedName = name.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !trimmedName.isEmpty, !songIDs.isEmpty, !isSaving else {
            return
        }
        isSaving = true
        defer { isSaving = false }
        do {
            try await client.createPlaylist(
                name: trimmedName,
                songIDs: songIDs
            )
            try Task.checkCancellation()
            dismiss()
        } catch is CancellationError {
            return
        } catch {
            errorMessage = "保存失败：\(error.localizedDescription)"
        }
    }
}

private struct IdentifiableURL: Identifiable {
    let id = UUID()
    let url: URL
}

/// Clean bottom sheet for player & lyrics actions — avoids iOS Liquid Glass floating Menu
/// vibrancy text flickering over animated lyrics and gives every action a full unclipped line.
private struct PlayerMoreActionsSheet: View {
    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(PlaybackBehaviorStore.self) private var behavior
    @Environment(PlayerStore.self) private var player
    let song: NowPlayingSong
    let lyricsHeader: String
    let isCoverFocusMode: Bool
    let isHeartbeatModeEnabled: Bool
    let sleepTimerBadge: String?
    let canOpenArtist: Bool
    let canOpenAlbum: Bool
    let canOpenQueue: Bool
    let canPickOnlineLyrics: Bool
    let isUserSelectedOverride: Bool
    let hasLyrics: Bool
    let isTranslatingWithAI: Bool
    let canExportLRC: Bool
    let onToggleDisplayMode: () -> Void
    let onToggleHeartbeatMode: () -> Void
    let onShowSleepTimer: () -> Void
    let onShowSongInsight: () -> Void
    let onAddToPlaylist: () -> Void
    let onOpenArtist: () -> Void
    let onOpenAlbum: () -> Void
    let onOpenQueue: () -> Void
    let onTranslateWithAI: () -> Void
    let onPickOnlineLyrics: () -> Void
    let onExportLRC: () -> Void
    let onRestoreOrReloadServerLyrics: () -> Void
    let onReportIssue: () -> Void
    let onFlagTrackIssue: () -> Void
    let onOpenPersonalCenter: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var settings = settings
        return NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        LibraryArtwork(url: song.artworkURL, size: 46)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(song.title)
                                .font(.headline)
                                .lineLimit(2)
                            Text([song.artist, song.album]
                                .filter { !$0.isEmpty }
                                .joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.vertical, 2)
                }

                Section {
                    Button(action: onToggleDisplayMode) {
                        Label(
                            isCoverFocusMode ? "切换回全屏歌词模式" : "切换为封面聚焦模式",
                            systemImage: isCoverFocusMode ? "quote.bubble" : "photo"
                        )
                    }

                    Button(action: onToggleHeartbeatMode) {
                        HStack {
                            Label(
                                isHeartbeatModeEnabled ? "关闭心动模式" : "开启心动模式",
                                systemImage: "waveform.path.ecg"
                            )
                            Spacer()
                            if isHeartbeatModeEnabled {
                                Text("自动续播中")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.pink)
                            }
                        }
                    }

                    Button(action: onShowSleepTimer) {
                        HStack {
                            Label("睡眠定时", systemImage: "moon.zzz.fill")
                            Spacer()
                            if let sleepTimerBadge {
                                Text(sleepTimerBadge)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.purple)
                            }
                        }
                    }

                    let snoozed = behavior.mutedIDs().contains(song.id)
                    Button {
                        behavior.setSnoozed(!snoozed, songID: song.id)
                        if !snoozed { player.removeAutomaticUpcoming(songID: song.id) }
                        if !session.isDemoMode {
                            let properties = player.recommendationFeedbackProperties(
                                songID: song.id,
                                action: snoozed ? "undo" : "snooze_30d"
                            )
                            AnalyticsEventStore.shared.trackUI(
                                "recommendation_feedback",
                                screen: "player",
                                properties: properties
                            )
                        }
                    } label: {
                        Label(snoozed ? "恢复推荐这首歌" : "30 天内不推荐这首歌",
                              systemImage: snoozed ? "arrow.uturn.backward" : "moon.zzz")
                    }
                    .disabled(behavior.activeServerURL.isEmpty)

                    Button(action: onShowSongInsight) {
                        Label("AI 歌曲赏析", systemImage: "sparkles")
                    }

                    Button(action: onAddToPlaylist) {
                        Label("加入播放列表", systemImage: "text.badge.plus")
                    }

                    if canOpenArtist {
                        Button(action: onOpenArtist) {
                            Label("查看音乐人", systemImage: "person.fill")
                        }
                    }

                    if canOpenAlbum {
                        Button(action: onOpenAlbum) {
                            Label("查看所属专辑", systemImage: "square.stack")
                        }
                    }

                    Button(action: onOpenQueue) {
                        Label("播放队列", systemImage: "list.bullet")
                    }
                    .disabled(!canOpenQueue)
                }

                Section(lyricsHeader) {
                    if hasLyrics {
                        Toggle(isOn: $settings.lyricsTranslationEnabled) {
                            Label("显示歌词翻译", systemImage: "character.book.closed")
                        }
                    }

                    if canPickOnlineLyrics {
                        Button(action: onPickOnlineLyrics) {
                            Label("挑选在线歌词版本 (LRCLIB)", systemImage: "globe")
                        }
                    }

                    if hasLyrics {
                        Button(action: onTranslateWithAI) {
                            Label(
                                isTranslatingWithAI
                                    ? "正在意境翻译歌词…"
                                    : "AI 意境翻译成简体中文",
                                systemImage: "character.bubble"
                            )
                        }
                        .disabled(isTranslatingWithAI)
                    }

                    if canExportLRC {
                        Button(action: onExportLRC) {
                            Label("导出 .lrc 歌词", systemImage: "square.and.arrow.up")
                        }
                    }

                    Button(
                        role: isUserSelectedOverride ? .destructive : nil,
                        action: onRestoreOrReloadServerLyrics
                    ) {
                        Label(
                            isUserSelectedOverride ? "恢复服务器原歌词" : "重新加载服务器歌词",
                            systemImage: "arrow.clockwise"
                        )
                    }
                }

                Section("个人中心") {
                    Button(action: onOpenPersonalCenter) {
                        Label("个人中心与设置", systemImage: "person.crop.circle")
                    }
                }

                Section("诊断与反馈") {
                    Button(action: onFlagTrackIssue) {
                        Label("标记异常歌曲（待修复/清理）", systemImage: "flag.fill")
                            .foregroundStyle(.orange)
                    }

                    Button(action: onReportIssue) {
                        Label("记录异常并导出诊断日志", systemImage: "ladybug")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("更多操作")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
}
