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

    @State private var showSettings = false
    @State private var showRecap = false
    @State private var showAIMoodPlaylist = false
    @State private var playlistSongsToAdd: [SubsonicSong]?
    @State private var recommendations: [PersonalizedRecommendation] = []
    @State private var recommendationAccount = ""
    @State private var shelfID = UUID()
    @State private var visibleImpressions = Set<String>()
    @State private var isLoadingRecommendations = false
    @State private var recommendationErrorMessage: String?
    @State private var recommendationReloadRevision = 0
    @State private var handledReloadRevision = 0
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

                    if hasRecapSignal {
                        recapBannerSection
                    }

                    if !visibleRecommendations.isEmpty || isLoadingRecommendations || recommendationErrorMessage != nil {
                        recommendationsSection(client: client)
                    }

                    heavyRotationSection(client: client)

                    rediscoverSection(client: client)

                    recentPlaysSection(client: client)
                }
                .listStyle(.insetGrouped)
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
                    await loadRecommendations(using: client, force: true)
                }
            } else {
                ProgressView("正在连接音乐库…")
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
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
        HStack(alignment: .center) {
            Text("主页")
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(.primary)
            Spacer()
            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 34, height: 34)
                    .background(
                        Circle()
                            .fill(
                                colorScheme == .dark
                                    ? Color.white.opacity(0.11)
                                    : Color.black.opacity(0.06)
                            )
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("设置")
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 6)
    }

    private func quickListenSection(client: SubsonicClient) -> some View {
        Section {
            HStack(spacing: 10) {
                Button {
                    Task { await startHeartbeatMode(using: client) }
                } label: {
                    HStack(spacing: 6) {
                        if isStartingShuffle {
                            ProgressView()
                                .tint(.white)
                                .controlSize(.small)
                        } else {
                            Image(systemName: "waveform.path.ecg")
                                .font(.subheadline.weight(.semibold))
                        }
                        Text(isStartingShuffle ? "调频中…" : (player.isHeartbeatModeEnabled ? "心动模式 · 开" : "心动模式"))
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(
                        LinearGradient(
                            colors: [Color.pink, Color.orange.opacity(0.9)],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        in: Capsule(style: .continuous)
                    )
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isStartingShuffle || session.albums.isEmpty)

                Button {
                    showAIMoodPlaylist = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.subheadline.weight(.semibold))
                        Text("AI 氛围歌单")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(.purple)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(
                        Color.purple.opacity(colorScheme == .dark ? 0.22 : 0.12),
                        in: Capsule(style: .continuous)
                    )
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(session.albums.isEmpty)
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

    private var hasRecapSignal: Bool {
        weeklyRecapPreview.totalSessions > 0
    }

    private var recapBannerSection: some View {
        let recap = weeklyRecapPreview
        return Section {
            Button {
                AnalyticsEventStore.shared.trackUI("open_recap", screen: "home")
                showRecap = true
            } label: {
                HStack(spacing: 13) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color.indigo, Color.purple, Color.pink],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 46, height: 46)
                        Image(systemName: recap.dominantSlot.systemImage)
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(.white)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text("本周听歌回顾")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(recap.personalityTitle)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.purple)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.purple.opacity(0.14), in: Capsule())
                        }
                        Text(recapSubtitle(for: recap))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func recapSubtitle(for recap: ListeningRecapReport) -> String {
        if let topArtist = recap.topArtists.first {
            return "近 7 天收听 \(recap.formattedListeningTime) · 最常听 \(topArtist.name)"
        }
        return "近 7 天收听 \(recap.formattedListeningTime) · 共 \(recap.totalSessions) 次播放"
    }

    @ViewBuilder
    private func recommendationsSection(client: SubsonicClient) -> some View {
        Section {
            if isLoadingRecommendations {
                HStack {
                    Spacer()
                    ProgressView("正在生成本机推荐…")
                    Spacer()
                }
                .listRowBackground(Color.clear)
            } else if let recommendationErrorMessage {
                HStack(spacing: 10) {
                    Label(recommendationErrorMessage, systemImage: "wifi.exclamationmark")
                        .font(.footnote)
                    Spacer()
                    Button("重试") { recommendationReloadRevision &+= 1 }
                        .font(.footnote.weight(.semibold))
                }
            } else if !visibleRecommendations.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 14) {
                        ForEach(Array(visibleRecommendations.enumerated()), id: \.element.id) { index, recommendation in
                            HomeSquareTrackCard(
                                title: recommendation.song.title,
                                subtitle: recommendation.song.artist.isEmpty ? "未知音乐人" : recommendation.song.artist,
                                detail: recommendation.reason.title,
                                artworkURL: client.coverURL(coverArt: recommendation.song.coverArt, size: 400),
                                size: 140
                            ) {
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
                            }
                            .onScrollVisibilityChange(threshold: 0.6) { visible in
                                if visible, visibleImpressions.insert(recommendation.id).inserted {
                                    trackRecommendation("recommendation_impression", songID: recommendation.id, index: index)
                                }
                            }
                            .contextMenu {
                                Button {
                                    behavior.setSnoozed(true, songID: recommendation.id)
                                    player.removeAutomaticUpcoming(songID: recommendation.id)
                                    trackRecommendation("recommendation_snooze", songID: recommendation.id, index: index)
                                } label: { Label("30 天内不推荐这首歌", systemImage: "moon.zzz") }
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
            }
        } header: {
            HStack {
                Text("为你推荐")
                Spacer()
                Button("刷新") { recommendationReloadRevision &+= 1 }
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
                                playHistoryItems(heavy, startingAt: item, using: client)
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
            settings: settings, session: session, limit: 12
        )
        guard stillRequested(expectedIntent: startIntent) else { return }
        guard !selection.songs.isEmpty else {
            quickShuffleError = "暂时没有可推荐的歌曲，请检查曲库或稍后再试。"
            return
        }
        let queue = selection.songs.map { client.makeNowPlayingSong(from: $0) }
        player.activeRecommendationEngine = selection.engine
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
        player.load(queue: queue, startingAt: index, source: .homeRecent)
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
                         "engine": RadioContext.version])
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
        let behaviorSig = behavior.items.map { item in
            "\(item.id):\(item.playCount):\(item.completionCount):\(item.skipCount)"
        }.joined(separator: "|")
        let favSig = favorites.songs.map(\.id).sorted().joined(separator: ",")
        let slot = ListeningTimeSlot.current().rawValue
        let muted = behavior.mutedIDs().sorted().joined(separator: ",")
        return "\(RadioContext.version)||\(slot)||\(behaviorSig)||\(favSig)||\(muted)"
    }

    private func loadRecommendations(
        using client: SubsonicClient,
        force: Bool = false
    ) async {
        let reloadRevision = recommendationReloadRevision
        let force = force || reloadRevision != handledReloadRevision
        let account = session.activeLibraryIdentifier
        guard session.isCurrentClient(client),
              !account.isEmpty,
              recommendationCache.activeServerURL == account else { return }

        let hasPersonalSignal = !favorites.songs.isEmpty
            || behavior.items.contains(where: \.hasPositiveSignal)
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
            if recommendations != cached {
                shelfID = UUID()
                visibleImpressions = []
            }
            recommendations = cached
            recommendationErrorMessage = nil
            isLoadingRecommendations = false
            return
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
                    force: force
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
            let timeProfile = behavior.listeningProfile()
            let loaded = try await PersonalizedRecommendationEngine.recommendInBackground(
                songs: candidateSongs,
                behavior: behavior.items,
                favorites: favorites.songs,
                timeOfDayProfile: timeProfile,
                excludedSongIDs: behavior.mutedIDs(),
                limit: 8
            )
            guard loadRevision == revision, session.isCurrentClient(client),
                  recommendationCache.activeServerURL == account else { return }
            shelfID = UUID()
            visibleImpressions = []
            recommendationAccount = account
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
