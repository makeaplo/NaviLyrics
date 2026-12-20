import SwiftUI

struct ForYouView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(PlayerStore.self) private var player
    @Environment(ListeningHistoryStore.self) private var history
    @Environment(PlaybackBehaviorStore.self) private var behavior
    @Environment(FavoritesStore.self) private var favorites
    @Environment(PersonalizedRecommendationCache.self)
    private var recommendationCache
    @Environment(LibrarySongCatalogStore.self) private var catalog
    @Environment(\.playerPresentation) private var playerPresentation
    @State private var recommendations: [PersonalizedRecommendation] = []
    @State private var isLoadingRecommendations = false
    @State private var recommendationErrorMessage: String?
    @State private var recommendationReloadRevision = 0
    @State private var handledReloadRevision = 0
    @State private var recommendationRefreshSalt: UInt64 = 0
    @State private var loadRevision = UUID()
    @State private var loadedRecommendationCount = 0
    @State private var totalRecommendationAlbums = 0

    var body: some View {
        Group {
            if let client = session.client {
                List {
                    if player.currentSong != nil {
                        continuePlayingSection
                    }

                    recommendationsSection(client: client)
                    historySection(
                        title: "最近播放",
                        kind: .recent,
                        items: history.recentItems(),
                        client: client
                    )
                    historySection(
                        title: "本机常听",
                        kind: .mostPlayed,
                        items: history.mostPlayedItems(),
                        client: client
                    )
                }
                .listStyle(.insetGrouped)
                .task(id: recommendationRequest) {
                    await loadRecommendations(using: client)
                }
                .task(id: favorites.activeServerURL) {
                    guard !favorites.activeServerURL.isEmpty else {
                        return
                    }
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
        .navigationTitle("为你")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func recommendationsSection(client: SubsonicClient) -> some View {
        Section {
            if isLoadingRecommendations {
                HStack {
                    Spacer()
                    ProgressView(recommendationLoadingTitle)
                    Spacer()
                }
                .listRowBackground(Color.clear)
            } else if let recommendationErrorMessage {
                HStack(spacing: 10) {
                    Label(
                        recommendationErrorMessage,
                        systemImage: "wifi.exclamationmark"
                    )
                    Spacer(minLength: 8)
                    Button("重试") {
                        recommendationReloadRevision &+= 1
                    }
                    .font(.footnote.weight(.semibold))
                }
                .font(.footnote)
            } else if visibleRecommendations.isEmpty {
                Text("播放几首歌或收藏歌曲后，这里会出现只属于你的推荐。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
            }
            if !visibleRecommendations.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 14) {
                        ForEach(visibleRecommendations) { recommendation in
                            RecommendationCard(
                                recommendation: recommendation,
                                artworkURL: client.coverURL(
                                    coverArt: recommendation.song.coverArt,
                                    size: 400
                                )
                            ) {
                                playRecommendation(
                                    recommendation,
                                    using: client
                                )
                            }
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 6)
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
                Button("刷新") {
                    recommendationRefreshSalt &+= 1
                    recommendationReloadRevision &+= 1
                }
                .font(.caption.weight(.semibold))
                .disabled(isLoadingRecommendations)
            }
        } footer: {
            if !visibleRecommendations.isEmpty {
                Text("推荐只使用本机播放和收藏记录，不会上传到 Navidrome。")
            }
        }
    }

    private var recommendationRequest: String {
        let albumSignature = session.albums.map(\.id).joined(separator: ",")
        let signalSignature = recommendationSignalSignature
        return [
            session.activeLibraryIdentifier,
            albumSignature,
            signalSignature,
            "\(recommendationReloadRevision)",
            "\(recommendationCache.clearRevision)",
        ].joined(separator: "||")
    }

    private var recommendationSignalSignature: String {
        let account = session.activeLibraryIdentifier
        let behaviorSignature = behavior.items.map { item in
            [
                item.id,
                "\(item.playCount)",
                "\(item.completionCount)",
                "\(item.skipCount)",
                "\(item.lastPlayedAt?.timeIntervalSince1970 ?? 0)",
            ].joined(separator: ":")
        }.joined(separator: "|")
        let favoriteSignature = favorites.songs
            .map(\.id)
            .sorted()
            .joined(separator: ",")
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
        return [
            PersonalizedRecommendationEngine.forYouVersion,
            museID,
            "\(recommendationRefreshSalt)",
            slot,
            behaviorSignature,
            favoriteSignature,
            muted,
        ].joined(separator: "||")
    }

    private var visibleRecommendations: [PersonalizedRecommendation] {
        guard let currentSongID = player.currentSong?.id else {
            return recommendations
        }
        return recommendations.filter { $0.song.id != currentSongID }
    }

    private func loadRecommendations(
        using client: SubsonicClient,
        force: Bool = false,
        forceCatalogReload: Bool = false
    ) async {
        let reloadRevision = recommendationReloadRevision
        let force = force || reloadRevision != handledReloadRevision
        let account = session.activeLibraryIdentifier
        guard account == client.accountIdentity, recommendationCache.activeServerURL == account else { return }
        let revision = UUID()
        loadRevision = revision
        let request = recommendationRequest
        defer {
            if loadRevision == revision { isLoadingRecommendations = false }
        }
        let librarySignature = account + "|" + session.albums.map(\.id).joined(separator: ",")
        let signalSignature = recommendationSignalSignature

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

        if !force,
           let cachedRecommendations = recommendationCache
                .cachedRecommendations(
                    librarySignature: librarySignature,
                    signalSignature: signalSignature
                ) {
            recommendations = cachedRecommendations
            recommendationErrorMessage = nil
            isLoadingRecommendations = false
            return
        }

        isLoadingRecommendations = true
        recommendationErrorMessage = nil
        loadedRecommendationCount = 0
        totalRecommendationAlbums = 0
        let candidateSongs: [SubsonicSong]
        if session.albums.isEmpty {
            candidateSongs = []
        } else {
            do {
                let loaded = try await catalog.songs(
                    for: session.albums,
                    using: client,
                    force: forceCatalogReload
                ) { done, total in
                    guard loadRevision == revision,
                          session.activeLibraryIdentifier == account else {
                        return
                    }
                    loadedRecommendationCount = done
                    totalRecommendationAlbums = total
                }
                try Task.checkCancellation()
                guard loadRevision == revision,
                      session.activeLibraryIdentifier == account,
                      recommendationRequest == request else {
                    return
                }
                candidateSongs = loaded
            } catch is CancellationError {
                return
            } catch {
                guard loadRevision == revision,
                      session.activeLibraryIdentifier == account,
                      recommendationRequest == request else {
                    return
                }
                recommendationErrorMessage =
                    "推荐加载失败：\(error.localizedDescription)"
                isLoadingRecommendations = false
                return
            }
        }

        do {
            let timeProfile = behavior.listeningProfile()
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
            guard loadRevision == revision, session.activeLibraryIdentifier == account,
                  recommendationRequest == request else { return }
            recommendations = loaded
        } catch {
            return
        }
        recommendationCache.save(
            recommendations,
            librarySignature: librarySignature,
            signalSignature: signalSignature
        )
        recommendationErrorMessage = nil
        isLoadingRecommendations = false
        handledReloadRevision = reloadRevision
    }

    private var recommendationLoadingTitle: String {
        if totalRecommendationAlbums > 0 {
            return "正在加载推荐素材：\(loadedRecommendationCount)/\(totalRecommendationAlbums) 张专辑"
        }
        if loadedRecommendationCount > 0 {
            return "正在索引曲库：已读取 \(loadedRecommendationCount) 首歌曲"
        }
        return "正在生成推荐…"
    }

    private func playRecommendation(
        _ recommendation: PersonalizedRecommendation,
        using client: SubsonicClient
    ) {
        player.load(song: client.makeNowPlayingSong(from: recommendation.song), source: .homeRecommend)
        playerPresentation.wrappedValue = true
    }

    private var continuePlayingSection: some View {
        Section("继续播放") {
            Button {
                player.play()
                playerPresentation.wrappedValue = true
            } label: {
                HStack(spacing: 12) {
                    LibraryArtwork(
                        url: player.currentSong?.artworkURL,
                        size: 52
                    )
                    VStack(alignment: .leading, spacing: 3) {
                        Text(player.currentSong?.title ?? "")
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Text(
                            player.currentSong?.artist.isEmpty == false
                                ? player.currentSong?.artist ?? ""
                                : "未知歌手"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("继续播放")
        }
    }

    @ViewBuilder
    private func historySection(
        title: String,
        kind: ListeningHistoryListKind,
        items: [ListeningHistoryItem],
        client: SubsonicClient
    ) -> some View {
        Section {
            if items.isEmpty {
                Text(kind.emptyMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
            } else {
                ForEach(items) { item in
                    Button {
                        playHistoryItem(
                            item,
                            from: items,
                            using: client
                        )
                    } label: {
                        ListeningHistoryRow(
                            item: item,
                            artworkURL: client.coverURL(
                                coverArt: item.artworkIdentifier,
                                size: 180
                            ),
                            kind: kind,
                            isCurrent: player.currentSong?.id == item.id
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        } header: {
            HStack {
                Text(title)
                Spacer()
                if !items.isEmpty {
                    NavigationLink(value: LibraryRoute.history(kind)) {
                        Text("查看全部")
                            .font(.caption.weight(.semibold))
                    }
                    .accessibilityLabel("查看全部\(title)")
                }
            }
        }
    }

    private func playHistoryItem(
        _ item: ListeningHistoryItem,
        from items: [ListeningHistoryItem],
        using client: SubsonicClient
    ) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else {
            return
        }
        player.load(
            queue: playbackQueue(from: items, using: client),
            startingAt: index,
            source: .homeRecent
        )
        playerPresentation.wrappedValue = true
    }

    private func playbackQueue(
        from items: [ListeningHistoryItem],
        using client: SubsonicClient
    ) -> [NowPlayingSong] {
        items.map { item in
            NowPlayingSong(
                id: item.id,
                title: item.title,
                artist: item.artist,
                album: item.album,
                duration: item.duration,
                streamURL: client.streamURL(songID: item.id),
                artworkURL: client.coverURL(
                    coverArt: item.artworkIdentifier,
                    size: 900
                ),
                artworkIdentifier: item.artworkIdentifier,
                suffix: item.suffix,
                bitRate: item.bitRate
            )
        }
    }
}

enum ListeningHistoryListKind: Hashable {
    case recent
    case mostPlayed

    var title: String {
        switch self {
        case .recent:
            "最近播放"
        case .mostPlayed:
            "最常循环"
        }
    }

    var emptyMessage: String {
        switch self {
        case .recent:
            "播放几首歌后，这里会显示最近播放。"
        case .mostPlayed:
            "反复听过几首歌后，这里会显示你最常循环的曲目。"
        }
    }
}

struct SmartSongListView: View {
    let kind: ListeningHistoryListKind
    let client: SubsonicClient
    @Environment(ListeningHistoryStore.self) private var history
    @Environment(PlayerStore.self) private var player
    @Environment(\.playerPresentation) private var playerPresentation
    @Environment(\.bottomBarClearance) private var bottomBarClearance
    @Environment(\.colorScheme) private var colorScheme

    private var items: [ListeningHistoryItem] {
        switch kind {
        case .recent:
            history.recentItems(
                limit: ListeningHistoryStore.maximumStoredItems
            )
        case .mostPlayed:
            HomeDiscoveryEngine.heavyRotationItems(
                from: history.items,
                limit: ListeningHistoryStore.maximumStoredItems
            )
        }
    }

    var body: some View {
        List {
            if items.isEmpty {
                ContentUnavailableView {
                    Label(kind.title, systemImage: "clock.arrow.circlepath")
                } description: {
                    Text(kind.emptyMessage)
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(items) { item in
                        Button {
                            play(item)
                        } label: {
                            ListeningHistoryRow(
                                item: item,
                                artworkURL: client.coverURL(
                                    coverArt: item.artworkIdentifier,
                                    size: 180
                                ),
                                kind: kind,
                                isCurrent: player.currentSong?.id == item.id
                            )
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 7, leading: 20, bottom: 7, trailing: 20))
                    }
                } header: {
                    Text("\(items.count) 首歌曲")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .textCase(nil)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(NaviTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
        .contentMargins(.bottom, bottomBarClearance + 16, for: .scrollContent)
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func play(_ item: ListeningHistoryItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else {
            return
        }
        let queue = items.map { item in
            NowPlayingSong(
                id: item.id,
                title: item.title,
                artist: item.artist,
                album: item.album,
                duration: item.duration,
                streamURL: client.streamURL(songID: item.id),
                artworkURL: client.coverURL(
                    coverArt: item.artworkIdentifier,
                    size: 900
                ),
                artworkIdentifier: item.artworkIdentifier,
                suffix: item.suffix,
                bitRate: item.bitRate
            )
        }
        player.load(
            queue: queue,
            startingAt: index,
            source: kind == .mostPlayed ? .homeHeavyRotation : .homeRecent
        )
        playerPresentation.wrappedValue = true
    }
}

private struct ListeningHistoryRow: View {
    let item: ListeningHistoryItem
    let artworkURL: URL?
    let kind: ListeningHistoryListKind
    let isCurrent: Bool

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let accent = NaviTheme.accent(for: colorScheme)
        HStack(spacing: 12) {
            LibraryArtwork(url: artworkURL, size: 48)
                .overlay(
                    RoundedRectangle(cornerRadius: 48 * 0.13)
                        .strokeBorder(NaviTheme.hairlineBorder(for: colorScheme), lineWidth: 0.5)
                )
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isCurrent ? accent : NaviTheme.primaryInk(for: colorScheme))
                    .lineLimit(1)
                Text(secondaryText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if isCurrent && kind == .recent {
                HStack(spacing: 3) {
                    Image(systemName: "waveform")
                        .font(.system(size: 10, weight: .bold))
                    Text("正在播放")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(accent)
            } else if kind == .mostPlayed {
                Text("循环 \(item.playCount) 次")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            } else {
                Text(HomeDiscoveryEngine.relativePlayedLabel(from: item.lastPlayedAt))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityHint("播放并从此处继续列表")
    }

    private var secondaryText: String {
        [item.artist, item.album]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}

private struct RecommendationCard: View {
    let recommendation: PersonalizedRecommendation
    let artworkURL: URL?
    let onPlay: () -> Void

    var body: some View {
        Button(action: onPlay) {
            VStack(alignment: .leading, spacing: 8) {
                LibraryArtwork(url: artworkURL, size: 148)

                Text(recommendation.song.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(minHeight: 36, alignment: .top)

                Text(
                    recommendation.song.artist.isEmpty
                        ? "未知艺术家"
                        : recommendation.song.artist
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

                Text(recommendation.reason.title)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
                    .frame(minHeight: 28, alignment: .top)
            }
            .frame(width: 148, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("播放这首推荐歌曲")
    }
}
