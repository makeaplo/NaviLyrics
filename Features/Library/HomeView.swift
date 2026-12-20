import SwiftUI

/// Decluttered, always-fresh Home tab ("现在想听什么？"):
/// Continue Playing, Quick Shuffle ("随便听听"), Personalized Recommendations,
/// Heavy Rotation ("最近常听"), Rediscover ("久违好歌"), and Recent Plays.
/// Zero technical clutter (no LAN/Tailscale badges, no background sync progress bars).
struct HomeView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(PlayerStore.self) private var player
    @Environment(ListeningHistoryStore.self) private var history
    @Environment(PlaybackBehaviorStore.self) private var behavior
    @Environment(FavoritesStore.self) private var favorites
    @Environment(PersonalizedRecommendationCache.self) private var recommendationCache
    @Environment(LibrarySongCatalogStore.self) private var catalog
    @Environment(\.playerPresentation) private var playerPresentation
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bottomBarClearance) private var bottomBarClearance

    @State private var showRecap = false
    @State private var showAIMoodPlaylist = false
    @State private var showQueueSheet = false
    @State private var playlistSongsToAdd: [SubsonicSong]?
    @State private var recommendations: [PersonalizedRecommendation] = []
    @State private var recommendationAccount = ""
    @State private var shelfID = UUID()
    @State private var visibleImpressions = Set<String>()
    @State private var isLoadingRecommendations = false
    @State private var recommendationErrorMessage: String?
    @State private var recommendationReloadRevision = 0
    @State private var handledReloadRevision = 0
    @State private var recommendationRefreshSalt: UInt64 = 0
    @State private var recommendationEngine = PersonalizedRecommendationEngine.forYouVersion
    @State private var loadRevision = UUID()
    @State private var isStartingShuffle = false
    @State private var quickShuffleError: String?
    @State private var headerFeatherProgress: Double = 0

    var body: some View {
        Group {
            if let client = session.client {
                List {
                    if let error = session.libraryErrorMessage {
                        Section {
                            LibraryRefreshNotice(message: error) {
                                Task { await session.refreshLibrary() }
                            }
                        }
                    }

                    quickListenSection(client: client)

                    if !visibleRecommendations.isEmpty || isLoadingRecommendations || recommendationErrorMessage != nil {
                        recommendationsSection(client: client)
                    }

                    heavyRotationSection(client: client)

                    rediscoverSection(client: client)

                    recentPlaysSection(client: client)
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .background(NaviTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
                .contentMargins(.top, 4, for: .scrollContent)
                .contentMargins(.bottom, bottomBarClearance + 16, for: .scrollContent)
                .trackTopHeaderFeather($headerFeatherProgress)
                .safeAreaInset(edge: .top, spacing: 0) {
                    homeHeaderBar
                        .background(TopHeaderFeatherBackground(visibility: headerFeatherProgress))
                }
                .task(id: recommendationRequest) {
                    await loadRecommendations(using: client)
                }
                .task(id: favorites.activeServerURL) {
                    guard !favorites.activeServerURL.isEmpty else { return }
                    await favorites.refresh(using: client)
                }
                .refreshable {
                    await session.refreshLibrary()
                    await favorites.refresh(using: client)
                    recommendationRefreshSalt &+= 1
                    await loadRecommendations(using: client, force: true, forceCatalogReload: true)
                }
            } else {
                ProgressView("正在连接音乐库…")
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showRecap) {
            if let client = session.client {
                ListeningRecapView(client: client)
            }
        }
        .sheet(isPresented: $showAIMoodPlaylist) {
            if let client = session.client {
                AIMoodPlaylistSheet(client: client)
            }
        }
        .sheet(isPresented: $showQueueSheet) {
            PlayerQueueView()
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
        .alert(
            "无法开启心动模式",
            isPresented: Binding(
                get: { quickShuffleError != nil },
                set: { if !$0 { quickShuffleError = nil } }
            )
        ) {
            Button("好", role: .cancel) { quickShuffleError = nil }
        } message: {
            Text(quickShuffleError ?? "")
        }
    }

    // MARK: - Header & Sections

    private var homeHeaderBar: some View {
        HStack(alignment: .center, spacing: 10) {
            Text(NaviTheme.greeting())
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
            Spacer()
            // Reserve trailing space for the fixed RootView PersonalCenterButton
            Color.clear.frame(width: 34, height: 34)
        }
        .frame(height: 44)
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    private func quickListenSection(client: SubsonicClient) -> some View {
        let recap = weeklyRecapPreview
        let accent = NaviTheme.accent(for: colorScheme)
        return Section {
            VStack(spacing: 10) {
                HeartbeatHeroCard(
                    isActive: player.isHeartbeatModeEnabled && !player.queue.isEmpty,
                    isStarting: isStartingShuffle,
                    isDisabled: isStartingShuffle || session.albums.isEmpty
                ) {
                    if player.isHeartbeatModeEnabled, !player.queue.isEmpty {
                        AnalyticsEventStore.shared.trackUI("open_heartbeat_queue", screen: "home")
                        showQueueSheet = true
                    } else {
                        Task { await startHeartbeatMode(using: client) }
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        showAIMoodPlaylist = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(accent)
                            Text("AI 氛围歌单")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(
                            NaviTheme.cardSurface(for: colorScheme),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(NaviTheme.hairlineBorder(for: colorScheme), lineWidth: 0.6)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(session.albums.isEmpty)

                    Button {
                        AnalyticsEventStore.shared.trackUI("open_recap", screen: "home")
                        showRecap = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chart.bar.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(accent)
                            if recap.totalSessions > 0 {
                                Text("回顾 · \(recap.compactListeningTime)")
                                    .font(.subheadline.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.82)
                            } else {
                                Text("本周回顾")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(
                            NaviTheme.cardSurface(for: colorScheme),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(NaviTheme.hairlineBorder(for: colorScheme), lineWidth: 0.6)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            .listRowBackground(Color.clear)
        }
    }

    private var weeklyRecapPreview: ListeningRecapReport {
        ListeningRecapEngine.buildRecap(
            period: .weekly,
            sessions: AnalyticsEventStore.shared.archivedListeningSessions,
            fallbackHistory: history.items
        )
    }

    @ViewBuilder
    private func recommendationsSection(client: SubsonicClient) -> some View {
        let displayedPicks = Array(visibleRecommendations.prefix(6))
        Section {
            if isLoadingRecommendations && displayedPicks.isEmpty {
                HStack {
                    Spacer()
                    ProgressView("正在生成本机推荐…")
                    Spacer()
                }
                .listRowBackground(Color.clear)
            } else if let recommendationErrorMessage, displayedPicks.isEmpty {
                HStack(spacing: 10) {
                    Label(recommendationErrorMessage, systemImage: "wifi.exclamationmark")
                        .font(.footnote)
                    Spacer()
                    Button("重试") { recommendationReloadRevision &+= 1 }
                        .font(.footnote.weight(.semibold))
                }
            } else if !displayedPicks.isEmpty {
                ForEach(Array(displayedPicks.enumerated()), id: \.element.id) { index, recommendation in
                    Button {
                        let snapshot = visibleRecommendations
                        guard let selected = snapshot.firstIndex(where: { $0.id == recommendation.id }) else { return }
                        trackRecommendation("recommendation_click", songID: recommendation.id, index: selected)
                        let queue = snapshot.map {
                            client.makeNowPlayingSong(from: $0.song)
                        }
                        player.load(
                            queue: queue,
                            startingAt: selected,
                            source: .homeRecommend
                        )
                        playerPresentation.wrappedValue = true
                    } label: {
                        HStack(spacing: 12) {
                            LibraryArtwork(
                                url: client.coverURL(coverArt: recommendation.song.coverArt, size: 200),
                                size: 46
                            )
                            VStack(alignment: .leading, spacing: 3) {
                                Text(recommendation.song.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                                    .lineLimit(1)
                                Text(recommendation.song.artist.isEmpty ? "未知音乐人" : recommendation.song.artist)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Text(recommendation.reason.shortTag)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                        .padding(.vertical, 2)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(NaviTheme.cardSurface(for: colorScheme))
                    .onAppear {
                        if visibleImpressions.insert(recommendation.id).inserted {
                            trackRecommendation("recommendation_impression", songID: recommendation.id, index: index)
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button {
                            player.enqueue([client.makeNowPlayingSong(from: recommendation.song)], afterCurrent: true)
                        } label: {
                            Label("下一首", systemImage: "text.line.first.and.arrowtriangle.forward")
                        }
                        .tint(.orange)
                    }
                    .contextMenu {
                        Button {
                            player.enqueue([client.makeNowPlayingSong(from: recommendation.song)], afterCurrent: true)
                        } label: { Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward") }
                        Button {
                            playlistSongsToAdd = [recommendation.song]
                        } label: { Label("加入歌单", systemImage: "text.badge.plus") }
                        Divider()
                        Button {
                            behavior.setSnoozed(true, songID: recommendation.id)
                            player.removeAutomaticUpcoming(songID: recommendation.id)
                            trackRecommendation("recommendation_snooze", songID: recommendation.id, index: index)
                        } label: { Label("30 天内不推荐这首歌", systemImage: "moon.zzz") }
                    }
                }
            }
        } header: {
            HStack {
                Text(ListeningTimeSlot.current().homeRecommendationsTitle)
                Spacer()
                Button("换一组") {
                    recommendationRefreshSalt &+= 1
                    recommendationReloadRevision &+= 1
                }
                .font(.caption.weight(.semibold))
                .disabled(isLoadingRecommendations)
            }
        }
    }

    @ViewBuilder
    private func heavyRotationSection(client: SubsonicClient) -> some View {
        let heavy = HomeDiscoveryEngine.heavyRotationItems(
            from: history.items,
            excluding: player.currentSong?.id,
            limit: 8
        )
        if !heavy.isEmpty {
            Section {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach(heavy) { item in
                            HomeSquareTrackCard(
                                title: item.title,
                                subtitle: item.artist.isEmpty ? "未知音乐人" : item.artist,
                                detail: "本机播放 \(item.playCount) 次",
                                artworkURL: client.coverURL(coverArt: item.artworkIdentifier, size: 300),
                                size: 116
                            ) {
                                playHistoryItems(heavy, startingAt: item, using: client, source: .homeHeavyRotation)
                            }
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 4)
                }
                .scrollClipDisabled()
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            } header: {
                HStack {
                    Text("最近常听")
                    Spacer()
                    NavigationLink(value: LibraryRoute.history(.mostPlayed)) {
                        Text("查看全部")
                            .font(.caption.weight(.semibold))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func rediscoverSection(client: SubsonicClient) -> some View {
        let result = HomeDiscoveryEngine.rediscoverTracks(
            history: history.items,
            favorites: favorites.songs,
            excluding: player.currentSong?.id,
            limit: 4
        )
        if !result.items.isEmpty {
            Section {
                ForEach(result.items) { item in
                    Button {
                        playRediscover(item, from: result.items, using: client)
                    } label: {
                        HStack(spacing: 12) {
                            LibraryArtwork(
                                url: client.coverURL(coverArt: item.artworkIdentifier, size: 180),
                                size: 46
                            )
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(
                                    [item.artist, item.album]
                                        .filter { !$0.isEmpty }
                                        .joined(separator: " · ")
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            if let days = item.daysSinceLastPlay {
                                Text("\(days) 天前")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button {
                            playlistSongsToAdd = [
                                SubsonicSong(
                                    id: item.id,
                                    title: item.title,
                                    artist: item.artist,
                                    album: item.album,
                                    duration: item.duration,
                                    suffix: item.suffix,
                                    bitRate: item.bitRate,
                                    coverArt: item.artworkIdentifier,
                                    isStarred: favorites.isFavorite(songID: item.id)
                                )
                            ]
                            AnalyticsEventStore.shared.trackUI("swipe_add_to_playlist", screen: "home_rediscover")
                        } label: {
                            Label("加入歌单", systemImage: "text.badge.plus")
                        }
                        .tint(.indigo)

                        Button {
                            let song = NowPlayingSong(
                                id: item.id,
                                title: item.title,
                                artist: item.artist,
                                album: item.album,
                                duration: item.duration,
                                streamURL: client.streamURL(songID: item.id),
                                artworkURL: client.coverURL(coverArt: item.artworkIdentifier, size: 900),
                                artworkIdentifier: item.artworkIdentifier,
                                suffix: item.suffix,
                                bitRate: item.bitRate
                            )
                            player.enqueue([song], afterCurrent: true)
                            AnalyticsEventStore.shared.trackUI("swipe_play_next", screen: "home_rediscover")
                        } label: {
                            Label("下一首", systemImage: "text.insert")
                        }
                        .tint(.orange)
                    }
                    .listRowBackground(NaviTheme.cardSurface(for: colorScheme))
                }
            } header: {
                HStack {
                    Text(result.kind.title)
                    Spacer()
                    Text(result.kind.subtitle)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        } else if !session.albums.isEmpty {
            // Fresh install fallback: showcase 4 varied albums from the library as "曲库发现"
            let discoveryAlbums = Array(session.albums.prefix(12).suffix(4))
            Section {
                ForEach(discoveryAlbums) { album in
                    NavigationLink(value: album) {
                        AlbumRow(
                            album: album,
                            artworkURL: client.coverURL(coverArt: album.coverArt, size: 180),
                            client: client
                        )
                    }
                    .listRowBackground(NaviTheme.cardSurface(for: colorScheme))
                }
            } header: {
                HStack {
                    Text("曲库发现")
                    Spacer()
                    Text("探索你的音乐库")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    @ViewBuilder
    private func recentPlaysSection(client: SubsonicClient) -> some View {
        let recent = history.recentItems(limit: 4)
        if !recent.isEmpty {
            Section {
                ForEach(recent) { item in
                    Button {
                        playHistoryItems(recent, startingAt: item, using: client)
                    } label: {
                        HStack(spacing: 12) {
                            LibraryArtwork(
                                url: client.coverURL(coverArt: item.artworkIdentifier, size: 180),
                                size: 46
                            )
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(
                                    [item.artist, item.album]
                                        .filter { !$0.isEmpty }
                                        .joined(separator: " · ")
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button {
                            playlistSongsToAdd = [
                                SubsonicSong(
                                    id: item.id,
                                    title: item.title,
                                    artist: item.artist,
                                    album: item.album,
                                    duration: item.duration,
                                    suffix: item.suffix,
                                    bitRate: item.bitRate,
                                    coverArt: item.artworkIdentifier,
                                    isStarred: favorites.isFavorite(songID: item.id)
                                )
                            ]
                            AnalyticsEventStore.shared.trackUI("swipe_add_to_playlist", screen: "home_recent")
                        } label: {
                            Label("加入歌单", systemImage: "text.badge.plus")
                        }
                        .tint(.indigo)

                        Button {
                            let song = NowPlayingSong(
                                id: item.id,
                                title: item.title,
                                artist: item.artist,
                                album: item.album,
                                duration: item.duration,
                                streamURL: client.streamURL(songID: item.id),
                                artworkURL: client.coverURL(coverArt: item.artworkIdentifier, size: 900),
                                artworkIdentifier: item.artworkIdentifier,
                                suffix: item.suffix,
                                bitRate: item.bitRate
                            )
                            player.enqueue([song], afterCurrent: true)
                            AnalyticsEventStore.shared.trackUI("swipe_play_next", screen: "home_recent")
                        } label: {
                            Label("下一首", systemImage: "text.insert")
                        }
                        .tint(.orange)
                    }
                    .listRowBackground(NaviTheme.cardSurface(for: colorScheme))
                }
            } header: {
                HStack {
                    Text("最近播放")
                    Spacer()
                    NavigationLink(value: LibraryRoute.history(.recent)) {
                        Text("查看全部")
                            .font(.caption.weight(.semibold))
                    }
                }
            }
        }
    }

    // MARK: - Actions & Loading

    private func startHeartbeatMode(using client: SubsonicClient) async {
        guard !isStartingShuffle else { return }
        isStartingShuffle = true
        defer { isStartingShuffle = false }

        let startIntent = player.playbackIntentRevision
        func stillRequested(expectedIntent: Int) -> Bool {
            !Task.isCancelled
                && expectedIntent == player.playbackIntentRevision
                && session.isCurrentClient(client)
        }

        let account = session.activeLibraryIdentifier
        let starred = favorites.activeServerURL == account ? favorites.songs : []
        var candidates = session.isDemoMode ? client.demoPreviewSongs() : catalog.availableSongs(for: account)
        if candidates.isEmpty {
            candidates = (recommendationAccount == account ? recommendations.map(\.song) : []) + starred
        }
        let fastStart = !candidates.isEmpty
        if candidates.isEmpty {
            // A single playable album is enough. Later replenishment can use the full catalog.
            for album in session.albums.shuffled().prefix(5) {
                guard stillRequested(expectedIntent: startIntent) else { return }
                if let songs = try? await client.songs(inAlbum: album.id), !songs.isEmpty {
                    candidates = songs
                    break
                }
            }
        }
        guard stillRequested(expectedIntent: startIntent) else { return }
        let seed = player.currentSong
        var avoid = Set(player.queue.suffix(12).map(\.id))
        if let seed { avoid.insert(seed.id) }
        let selection = await RadioPlanner.chooseWithMetadata(
            from: candidates, seed: nil, recent: player.recentQualifiedSongs,
            avoiding: avoid, behavior: behavior, favorites: starred,
            settings: settings, session: session, limit: 12,
            steerMode: player.heartbeatSteerMode
        )
        guard stillRequested(expectedIntent: startIntent) else { return }
        guard !selection.songs.isEmpty else {
            quickShuffleError = "暂时没有可推荐的歌曲，请检查曲库或稍后再试。"
            return
        }
        let queue = selection.songs.map { client.makeNowPlayingSong(from: $0) }
        player.activeRecommendationEngine = selection.engine
        player.updateHeartbeatSelectionMetadata(
            reasonsBySongID: selection.reasonsBySongID,
            averageBPM: selection.averageBPM
        )
        player.load(queue: queue, startingAt: 0, shuffle: false, source: .heartbeatMode)
        player.setHeartbeatMode(true)
        AnalyticsEventStore.shared.trackUI(
            "start_heartbeat_mode", screen: "home",
            properties: ["initialCount": "\(queue.count)", "fastStart": "\(fastStart)", "engine": selection.engine]
        )
        playerPresentation.wrappedValue = true
    }

    private func playHistoryItems(
        _ items: [ListeningHistoryItem],
        startingAt item: ListeningHistoryItem,
        using client: SubsonicClient,
        source: PlaybackSourceContext = .homeRecent
    ) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        let queue = items.map { entry in
            NowPlayingSong(
                id: entry.id,
                title: entry.title,
                artist: entry.artist,
                album: entry.album,
                duration: entry.duration,
                streamURL: client.streamURL(songID: entry.id),
                artworkURL: client.coverURL(coverArt: entry.artworkIdentifier, size: 900),
                artworkIdentifier: entry.artworkIdentifier,
                suffix: entry.suffix,
                bitRate: entry.bitRate
            )
        }
        player.load(queue: queue, startingAt: index, source: source)
        playerPresentation.wrappedValue = true
    }

    private func playRediscover(
        _ item: RediscoverTrackItem,
        from items: [RediscoverTrackItem],
        using client: SubsonicClient
    ) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        let queue = items.map { entry in
            NowPlayingSong(
                id: entry.id,
                title: entry.title,
                artist: entry.artist,
                album: entry.album,
                duration: entry.duration,
                streamURL: client.streamURL(songID: entry.id),
                artworkURL: client.coverURL(coverArt: entry.artworkIdentifier, size: 900),
                artworkIdentifier: entry.artworkIdentifier,
                suffix: entry.suffix,
                bitRate: entry.bitRate
            )
        }
        player.load(queue: queue, startingAt: index, source: .homeRediscover)
        playerPresentation.wrappedValue = true
    }

    // MARK: - Recommendations

    private func trackRecommendation(_ event: String, songID: String, index: Int) {
        guard !session.isDemoMode else { return }
        AnalyticsEventStore.shared.trackUI(event, screen: "home",
            properties: ["songID": songID, "rank": "\(index + 1)", "shelfID": shelfID.uuidString,
                         "engine": recommendationEngine])
    }

    private var visibleRecommendations: [PersonalizedRecommendation] {
        guard recommendationAccount == session.activeLibraryIdentifier else { return [] }
        let muted = behavior.mutedIDs()
        return recommendations.filter { $0.song.id != player.currentSong?.id && !muted.contains($0.song.id) }
    }

    private var recommendationRequest: String {
        let albumSignature = session.albums.prefix(60).map(\.id).joined(separator: ",")
        return [
            session.activeLibraryIdentifier,
            albumSignature,
            recommendationSignalSignature,
            "\(recommendationReloadRevision)",
            "\(recommendationCache.clearRevision)",
        ].joined(separator: "||")
    }

    private var recommendationSignalSignature: String {
        let account = session.activeLibraryIdentifier
        let behaviorSig = behavior.items.map { item in
            "\(item.id):\(item.playCount):\(item.completionCount):\(item.skipCount)"
        }.joined(separator: "|")
        let favSig = favorites.songs.map(\.id).sorted().joined(separator: ",")
        let slot = ListeningTimeSlot.current().rawValue
        let muted = behavior.mutedIDs().sorted().joined(separator: ",")
        let museStore = MuseFeatureStore.shared
        let museID: String = {
            guard settings.museAcousticRadioEnabled, !session.isDemoMode else { return "off" }
            if museStore.activeAccount == account {
                return museStore.snapshot?.snapshotID ?? "empty"
            }
            return "pending"
        }()
        return "\(PersonalizedRecommendationEngine.forYouVersion)||\(museID)||\(recommendationRefreshSalt)||\(slot)||\(behaviorSig)||\(favSig)||\(muted)"
    }

    private func loadRecommendations(
        using client: SubsonicClient,
        force: Bool = false,
        forceCatalogReload: Bool = false
    ) async {
        let reloadRevision = recommendationReloadRevision
        let force = force || reloadRevision != handledReloadRevision
        let account = session.activeLibraryIdentifier
        guard session.isCurrentClient(client),
              !account.isEmpty,
              recommendationCache.activeServerURL == account else { return }

        let museSnapshot: MuseFeatureSnapshot? = (settings.museAcousticRadioEnabled && !session.isDemoMode)
            ? MuseFeatureStore.shared.currentSnapshot(for: account)
            : nil
        let recentAnchors = player.recentQualifiedSongs
        let hasPersonalSignal = !favorites.songs.isEmpty
            || behavior.items.contains(where: \.hasPositiveSignal)
            || (!recentAnchors.isEmpty && museSnapshot != nil)
        guard hasPersonalSignal else {
            handledReloadRevision = reloadRevision
            recommendations = []
            recommendationErrorMessage = nil
            isLoadingRecommendations = false
            return
        }

        let librarySignature = account + "|" + session.albums.prefix(60).map(\.id).joined(separator: ",")
        let signalSignature = recommendationSignalSignature

        if !force,
           let cached = recommendationCache.cachedRecommendations(
               librarySignature: librarySignature,
               signalSignature: signalSignature
           ) {
            recommendationAccount = account
            recommendationEngine = museSnapshot != nil
                ? "\(PersonalizedRecommendationEngine.forYouVersion)-muse"
                : "\(PersonalizedRecommendationEngine.forYouVersion)-behavior"
            if recommendations != cached {
                shelfID = UUID()
                visibleImpressions = []
            }
            recommendations = cached
            recommendationErrorMessage = nil
            isLoadingRecommendations = false
            return
        }

        // Seed immediately with the last persisted snapshot for this account so
        // cold launches or Muse/catalog refreshes never trap Home on a spinner.
        if !force,
           visibleRecommendations.isEmpty,
           let stale = recommendationCache.fallbackCachedRecommendations() {
            recommendationAccount = account
            recommendations = stale
        }

        let revision = UUID()
        loadRevision = revision
        isLoadingRecommendations = true
        recommendationErrorMessage = nil
        defer { if loadRevision == revision { isLoadingRecommendations = false } }

        let candidateSongs: [SubsonicSong]
        if session.albums.isEmpty {
            candidateSongs = []
        } else {
            do {
                candidateSongs = try await catalog.songs(
                    for: session.albums,
                    using: client,
                    force: forceCatalogReload
                ) { _, _ in }
                try Task.checkCancellation()
                guard loadRevision == revision else { return }
            } catch is CancellationError {
                return
            } catch {
                guard loadRevision == revision else { return }
                recommendationErrorMessage = "推荐加载失败：\(error.localizedDescription)"
                return
            }
        }

        do {
            let timeProfile = behavior.listeningProfile(
                sessions: AnalyticsEventStore.shared.archivedListeningSessions
            )
            let usableMuse = museSnapshot.flatMap { snap in
                candidateSongs.contains { snap.trustedFeature(for: $0) != nil } ? snap : nil
            }
            let loaded = try await PersonalizedRecommendationEngine.recommendInBackground(
                songs: candidateSongs,
                behavior: behavior.items,
                favorites: favorites.songs,
                timeOfDayProfile: timeProfile,
                excludedSongIDs: behavior.mutedIDs(),
                museSnapshot: usableMuse,
                recentAnchorSongs: recentAnchors,
                refreshSalt: recommendationRefreshSalt,
                limit: 8
            )
            guard loadRevision == revision, session.isCurrentClient(client),
                  recommendationCache.activeServerURL == account else { return }
            shelfID = UUID()
            visibleImpressions = []
            recommendationAccount = account
            recommendationEngine = usableMuse != nil
                ? "\(PersonalizedRecommendationEngine.forYouVersion)-muse"
                : "\(PersonalizedRecommendationEngine.forYouVersion)-behavior"
            recommendations = loaded
            recommendationCache.save(
                loaded,
                librarySignature: librarySignature,
                signalSignature: signalSignature
            )
            handledReloadRevision = reloadRevision
        } catch {
            return
        }
    }
}

private struct HomeSquareTrackCard: View {
    let title: String
    let subtitle: String
    let detail: String
    let artworkURL: URL?
    let size: CGFloat
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                LibraryArtwork(url: artworkURL, size: size)
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 4)

                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .frame(width: size, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}
