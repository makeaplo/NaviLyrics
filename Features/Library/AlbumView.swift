import SwiftUI

struct AlbumView: View {
    let client: SubsonicClient
    let album: SubsonicAlbum
    @Environment(AppSettings.self) private var settings
    @Environment(PlayerStore.self) private var player
    @Environment(FavoritesStore.self) private var favorites
    @Environment(\.playerPresentation) private var playerPresentation
    @Environment(\.bottomBarClearance) private var bottomBarClearance

    @State private var songs: [SubsonicSong] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var loadRevision = 0
    @State private var requestRevision = UUID()
    @State private var showAIInsight = false
    @State private var cachedInsight: AIMusicInsight?
    @State private var isAutoGeneratingInsight = false

    var body: some View {
        List {
            header
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)

            if isLoading && songs.isEmpty {
                HStack {
                    Spacer()
                    ProgressView("正在载入曲目…")
                    Spacer()
                }
                .listRowBackground(Color.clear)
            } else if let errorMessage, songs.isEmpty {
                ContentUnavailableView {
                    Label("无法载入专辑", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("重试") { loadRevision &+= 1 }
                }
                .listRowBackground(Color.clear)
            } else if songs.isEmpty {
                ContentUnavailableView(
                    "专辑内没有歌曲",
                    systemImage: "music.note"
                )
                .listRowBackground(Color.clear)
            } else {
                if let errorMessage {
                    LibraryRefreshNotice(message: errorMessage) { loadRevision &+= 1 }
                }
                Section("\(songs.count) 首歌曲") {
                    ForEach(songs.indices, id: \.self) { index in
                        songRow(songs[index], at: index)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .contentMargins(.bottom, bottomBarClearance + 16, for: .scrollContent)
        .navigationTitle(album.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showAIInsight = true
                } label: {
                    Label("AI 专辑导赏", systemImage: "sparkles")
                }
            }
        }
        .sheet(isPresented: $showAIInsight) {
            AIMusicInsightSheet(
                target: .album(
                    id: album.id,
                    title: album.title,
                    artist: album.artist,
                    year: album.year,
                    trackTitles: songs.map(\.title)
                ),
                artworkURL: client.coverURL(
                    coverArt: album.coverArt,
                    size: 400
                ),
                accountKey: NaviLyricsStore.accountCacheKey(for: client),
                legacyAccountKey: NaviLyricsStore.legacyAccountCacheKey(for: client),
                onInsightReady: { cachedInsight = $0 }
            )
        }
        .onAppear { reloadCachedInsight() }
        .task(id: loadRevision) { await load() }
        .task(id: "\(album.id)-\(songs.count)-\(settings.aiAutoAlbumInsight)") {
            await autoGenerateInsightIfNeeded()
        }
        .refreshable { await load() }
    }

    private var header: some View {
        VStack(spacing: 18) {
            HStack(spacing: 16) {
                LibraryArtwork(
                    url: client.coverURL(
                        coverArt: album.coverArt,
                        size: 400
                    ),
                    size: 108
                )
                .shadow(color: .black.opacity(0.14), radius: 12, y: 6)

                VStack(alignment: .leading, spacing: 6) {
                    Text(album.title)
                        .font(.title3.bold())
                        .lineLimit(3)
                    Text(album.artist.isEmpty ? "未知歌手" : album.artist)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    if let year = album.year {
                        Text(String(year))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 12) {
                Button {
                    playAll()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill")
                        Text("播放")
                    }
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(songs.isEmpty)

                Button {
                    shufflePlay()
                } label: {
                    Label("随机播放", systemImage: "shuffle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(songs.isEmpty)
            }

            AIMusicInsightPreviewCard(
                title: "AI 专辑导赏",
                emptyPrompt: "点击生成创作背景、编曲特点与听感导赏",
                unconfiguredPrompt: "前往个人中心配置 DeepSeek API Key 以解锁专辑导赏",
                insight: cachedInsight,
                isAIConfigured: settings.aiConfiguration != nil,
                isLoading: isAutoGeneratingInsight
            ) {
                showAIInsight = true
            }
        }
        .padding(.vertical, 8)
    }

    private var insightTarget: AIMusicInsightTarget {
        .album(
            id: album.id,
            title: album.title,
            artist: album.artist,
            year: album.year,
            trackTitles: songs.map(\.title)
        )
    }

    private func reloadCachedInsight() {
        let accountKey = NaviLyricsStore.accountCacheKey(for: client)
        cachedInsight = AIMusicInsightCache.shared.load(
            accountKey: accountKey,
            legacyAccountKey: NaviLyricsStore.legacyAccountCacheKey(for: client),
            targetKey: "album-\(album.id)"
        )
        if let cachedInsight {
            AIMusicInsightCache.shared.ensureIndexed(
                target: insightTarget,
                insight: cachedInsight,
                accountKey: accountKey,
                model: settings.aiModel
            )
        }
    }

    private func autoGenerateInsightIfNeeded() async {
        guard cachedInsight == nil,
              !songs.isEmpty,
              settings.aiAutoAlbumInsight,
              !isAutoGeneratingInsight,
              let configuration = settings.aiConfiguration else {
            return
        }
        let accountKey = NaviLyricsStore.accountCacheKey(for: client)
        let target = insightTarget
        if let cached = AIMusicInsightCache.shared.load(
            accountKey: accountKey,
            legacyAccountKey: NaviLyricsStore.legacyAccountCacheKey(for: client),
            targetKey: target.cacheKey
        ) {
            cachedInsight = cached
            return
        }
        isAutoGeneratingInsight = true
        defer { isAutoGeneratingInsight = false }
        do {
            let generated = try await DeepSeekService().generateInsight(
                for: target,
                configuration: configuration
            )
            try Task.checkCancellation()
            AIMusicInsightCache.shared.save(
                generated,
                for: target,
                accountKey: accountKey,
                model: configuration.model
            )
            cachedInsight = generated
        } catch {
            // Best-effort auto-enrichment; user can tap to open full sheet and retry.
        }
    }

    private func songRow(
        _ song: SubsonicSong,
        at index: Int
    ) -> some View {
        LibrarySongRow(
            song: song,
            leadingLabel: player.currentSong?.id == song.id
                ? nil
                : "\(index + 1)",
            leadingSymbol: player.currentSong?.id == song.id
                ? "speaker.wave.2.fill"
                : nil,
            metadata: songMetadata(song),
            isFavorite: favorites.isFavorite(
                songID: song.id,
                fallback: song.isStarred
            ),
            isFavoriteUpdating: favorites.isUpdating(songID: song.id),
            client: client,
            onPlay: { play(song, at: index) },
            onToggleFavorite: { toggleFavorite(song) }
        )
    }

    private func load() async {
        let revision = UUID()
        requestRevision = revision
        isLoading = true
        errorMessage = nil
        defer { if requestRevision == revision { isLoading = false } }
        do {
            let loadedSongs = try await client.songs(inAlbum: album.id)
            try Task.checkCancellation()
            guard requestRevision == revision else { return }
            songs = loadedSongs
        } catch is CancellationError {
            return
        } catch {
            guard requestRevision == revision else { return }
            errorMessage = "加载失败：\(error.localizedDescription)"
        }
    }

    private func play(_ song: SubsonicSong, at index: Int) {
        guard songs.indices.contains(index) else { return }
        player.load(queue: playbackQueue(from: songs), startingAt: index, source: .album)
        playerPresentation.wrappedValue = true
    }

    private func playAll() {
        guard !songs.isEmpty else { return }
        player.load(queue: playbackQueue(from: songs), startingAt: 0, source: .album)
        playerPresentation.wrappedValue = true
    }

    private func shufflePlay() {
        guard !songs.isEmpty else { return }
        player.load(
            queue: playbackQueue(from: songs),
            startingAt: 0,
            shuffle: true,
            source: .album
        )
        playerPresentation.wrappedValue = true
    }

    private func toggleFavorite(_ song: SubsonicSong) {
        Task {
            _ = await favorites.toggle(song: song, using: client)
        }
    }

    private func playbackQueue(
        from songs: [SubsonicSong]
    ) -> [NowPlayingSong] {
        songs.map { client.makeNowPlayingSong(from: $0, fallbackCoverArt: album.coverArt) }
    }

    private func songMetadata(_ song: SubsonicSong) -> String {
        var values: [String] = []
        if !song.artist.isEmpty, song.artist != album.artist {
            values.append(song.artist)
        }
        if let suffix = song.suffix, !suffix.isEmpty {
            values.append(suffix.uppercased())
        }
        if let bitRate = song.bitRate, bitRate > 0 {
            values.append("\(bitRate) kbps")
        }
        return values.isEmpty ? "音频" : values.joined(separator: " · ")
    }

    private func timeString(_ time: TimeInterval) -> String {
        guard time.isFinite, time > 0 else { return "--:--" }
        return String(format: "%d:%02d", Int(time) / 60, Int(time) % 60)
    }
}

enum AlbumLibrarySortOption: String, CaseIterable, Hashable, Identifiable {
    case recentlyAdded
    case title
    case artist
    case year

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recentlyAdded:
            "最近添加"
        case .title:
            "专辑名称"
        case .artist:
            "艺术家"
        case .year:
            "发行年份"
        }
    }
}

enum AlbumLibraryLayout: String {
    case grid
    case list
}

struct AlbumLibraryView: View {
    let client: SubsonicClient

    @Environment(NavidromeSession.self) private var session
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("library.albumSort") private var sortRawValue =
        AlbumLibrarySortOption.recentlyAdded.rawValue
    @AppStorage("library.albumLayout") private var layoutRawValue =
        AlbumLibraryLayout.grid.rawValue

    private var sortOption: AlbumLibrarySortOption {
        AlbumLibrarySortOption(rawValue: sortRawValue) ?? .recentlyAdded
    }

    private var layout: AlbumLibraryLayout {
        AlbumLibraryLayout(rawValue: layoutRawValue) ?? .grid
    }

    private var sortedAlbums: [SubsonicAlbum] {
        switch sortOption {
        case .recentlyAdded:
            return session.albums
        case .title:
            return session.albums.sorted {
                $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        case .artist:
            return session.albums.sorted {
                let artistComparison = $0.artist.localizedStandardCompare($1.artist)
                if artistComparison == .orderedSame {
                    return $0.title.localizedStandardCompare($1.title)
                        == .orderedAscending
                }
                return artistComparison == .orderedAscending
            }
        case .year:
            return session.albums.sorted {
                switch ($0.year, $1.year) {
                case let (left?, right?) where left != right:
                    return left > right
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                default:
                    return $0.title.localizedStandardCompare($1.title)
                        == .orderedAscending
                }
            }
        }
    }

    var body: some View {
        Group {
            if sortedAlbums.isEmpty {
                ContentUnavailableView(
                    "没有专辑",
                    systemImage: "square.stack",
                    description: Text("音乐库中暂时没有可浏览的专辑")
                )
            } else if layout == .grid {
                gridContent
            } else {
                listContent
            }
        }
        .navigationTitle("全部专辑")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                sortMenu
                Button {
                    layoutRawValue = layout == .grid
                        ? AlbumLibraryLayout.list.rawValue
                        : AlbumLibraryLayout.grid.rawValue
                } label: {
                    Image(
                        systemName: layout == .grid
                            ? "list.bullet"
                            : "square.grid.2x2"
                    )
                }
                .accessibilityLabel(
                    layout == .grid ? "切换为列表视图" : "切换为网格视图"
                )
            }
        }
        .refreshable {
            await session.refreshLibrary()
        }
        .animation(
            reduceMotion ? nil : .snappy(duration: 0.28),
            value: layout
        )
        .animation(
            reduceMotion ? nil : .snappy(duration: 0.28),
            value: sortOption
        )
    }

    private var sortMenu: some View {
        Menu {
            Picker("排序方式", selection: sortBinding) {
                ForEach(AlbumLibrarySortOption.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
        }
        .accessibilityLabel("专辑排序")
    }

    private var sortBinding: Binding<AlbumLibrarySortOption> {
        Binding(
            get: { sortOption },
            set: { sortRawValue = $0.rawValue }
        )
    }

    private var gridContent: some View {
        ScrollView {
            LazyVGrid(
                columns: [
                    GridItem(.adaptive(minimum: 148), spacing: 16)
                ],
                spacing: 22
            ) {
                ForEach(sortedAlbums) { album in
                    NavigationLink(value: album) {
                        AlbumGridCard(
                            album: album,
                            artworkURL: client.coverURL(
                                coverArt: album.coverArt,
                                size: 400
                            )
                        )
                        .modifier(
                            AlbumQuickActionsModifier(
                                album: album,
                                client: client
                            )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .scrollIndicators(.hidden)
    }

    private var listContent: some View {
        List(sortedAlbums) { album in
            NavigationLink(value: album) {
                AlbumRow(
                    album: album,
                    artworkURL: client.coverURL(
                        coverArt: album.coverArt,
                        size: 180
                    ),
                    client: client
                )
            }
        }
        .listStyle(.insetGrouped)
    }
}

private struct AlbumGridCard: View {
    let album: SubsonicAlbum
    let artworkURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LibraryArtwork(url: artworkURL, size: 148)
                .frame(maxWidth: .infinity)

            Text(album.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)

            Text(album.artist.isEmpty ? "未知艺术家" : album.artist)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityHint("打开专辑；长按查看更多操作")
    }
}
