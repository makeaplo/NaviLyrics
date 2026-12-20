import SwiftUI

struct AlbumView: View {
    let client: SubsonicClient
    let album: SubsonicAlbum
    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(PlayerStore.self) private var player
    @Environment(FavoritesStore.self) private var favorites
    @Environment(\.playerPresentation) private var playerPresentation
    @Environment(\.bottomBarClearance) private var bottomBarClearance
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var songs: [SubsonicSong] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var loadRevision = 0
    @State private var requestRevision = UUID()
    @State private var showAIInsight = false
    @State private var showAddToPlaylist = false
    @State private var cachedInsight: AIMusicInsight?
    @State private var isAutoGeneratingInsight = false
    @State private var isEditorialExpanded = false
    @State private var showCompactNavTitle = false
    @State private var headerPalette: ArtworkPalette?
    @State private var resolvedArtist: SubsonicArtist?
    @State private var navigatedArtist: SubsonicArtist?

    private var matchedArtist: SubsonicArtist? {
        if let resolvedArtist { return resolvedArtist }
        let target = album.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }
        return session.cachedArtists.first {
            $0.name.localizedCaseInsensitiveCompare(target) == .orderedSame
        }
    }

    private var playingTrackIndex: Int? {
        guard let currentID = player.currentSong?.id else { return nil }
        return songs.firstIndex { $0.id == currentID }
    }

    private var uniformAudioFormat: String? {
        guard !songs.isEmpty else { return nil }
        let formats = Set(
            songs.compactMap { $0.suffix?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
                .filter { !$0.isEmpty }
        )
        return formats.count == 1 ? formats.first : nil
    }

    private var headerEyebrowText: String {
        var parts: [String] = []
        if let year = album.year, year > 0 {
            parts.append(String(year))
        }
        if !songs.isEmpty {
            parts.append("\(songs.count) 首歌曲")
        }
        if let format = uniformAudioFormat {
            let losslessFormats: Set<String> = ["FLAC", "ALAC", "WAV", "AIFF", "AIF", "APE", "DSF", "DFF", "WV"]
            parts.append(losslessFormats.contains(format) ? "无损 \(format)" : format)
        }
        return parts.joined(separator: " · ")
    }

    private var headerWashColor: Color {
        let isDark = colorScheme == .dark
        let palette = headerPalette ?? ArtworkColorExtractor.fallback(seed: album.title)
        let blended = ArtworkRGB.blend(palette.topLeading, palette.topTrailing)
        return blended.adjusted(forDarkMode: isDark, boost: isDark ? 0.85 : 0.7)
    }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                header
                    .listRowInsets(EdgeInsets(top: 10, leading: 20, bottom: 12, trailing: 20))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)

                if isLoading && songs.isEmpty {
                    HStack {
                        Spacer()
                        ProgressView("正在载入曲目…")
                            .padding(.vertical, 32)
                        Spacer()
                    }
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                } else if let errorMessage, songs.isEmpty {
                    ContentUnavailableView {
                        Label("无法载入专辑", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(errorMessage)
                    } actions: {
                        Button("重试") { loadRevision &+= 1 }
                    }
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                } else if songs.isEmpty {
                    ContentUnavailableView(
                        "专辑内没有歌曲",
                        systemImage: "music.note"
                    )
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                } else {
                    if let errorMessage {
                        LibraryRefreshNotice(message: errorMessage) { loadRevision &+= 1 }
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    }

                    if let index = playingTrackIndex, songs.indices.contains(index) {
                        playingTrackBanner(proxy: proxy, index: index)
                            .listRowInsets(EdgeInsets(top: 2, leading: 20, bottom: 8, trailing: 20))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    }

                    ForEach(songs.indices, id: \.self) { index in
                        songRow(songs[index], at: index)
                            .id(songs[index].id)
                            .listRowInsets(EdgeInsets(top: 10, leading: 20, bottom: 10, trailing: 16))
                            .listRowBackground(Color.clear)
                            .listRowSeparatorTint(NaviTheme.hairlineBorder(for: colorScheme))
                            .alignmentGuide(.listRowSeparatorLeading) { _ in 36 }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background {
                ZStack(alignment: .top) {
                    NaviTheme.canvasBackground(for: colorScheme)
                    LinearGradient(
                        colors: [
                            headerWashColor.opacity(colorScheme == .dark ? 0.62 : 0.48),
                            headerWashColor.opacity(colorScheme == .dark ? 0.22 : 0.14),
                            Color.clear,
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 440)
                }
                .ignoresSafeArea()
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                (geometry.contentOffset.y + geometry.contentInsets.top) > 250
            } action: { _, shouldShow in
                if showCompactNavTitle != shouldShow {
                    showCompactNavTitle = shouldShow
                }
            }
            .contentMargins(.bottom, bottomBarClearance + 24, for: .scrollContent)
        }
        .navigationTitle(showCompactNavTitle ? album.title : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        showAIInsight = true
                    } label: {
                        Label("AI 专辑导赏", systemImage: "sparkles")
                    }

                    if !songs.isEmpty {
                        Divider()

                        Button {
                            player.enqueue(playbackQueue(from: songs), afterCurrent: true)
                        } label: {
                            Label("下一首播放整张", systemImage: "text.line.first.and.arrowtriangle.forward")
                        }

                        Button {
                            player.enqueue(playbackQueue(from: songs), afterCurrent: false)
                        } label: {
                            Label("加入播放队列末尾", systemImage: "text.append")
                        }

                        Button {
                            showAddToPlaylist = true
                        } label: {
                            Label("整张加入歌单", systemImage: "text.badge.plus")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .accessibilityLabel("更多专辑操作")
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
        .sheet(isPresented: $showAddToPlaylist) {
            PlaylistSelectionView(client: client, songs: songs)
        }
        .navigationDestination(item: $navigatedArtist) { artist in
            ArtistView(client: client, artist: artist)
                .toolbar(.visible, for: .navigationBar)
        }
        .onAppear { reloadCachedInsight() }
        .task(id: loadRevision) { await load() }
        .task(id: album.coverArt) { await loadHeaderPalette() }
        .task(id: album.artist) {
            if !album.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resolvedArtist = await session.resolveArtist(named: album.artist)
            }
        }
        .task(id: "\(album.id)-\(songs.count)-\(settings.aiAutoAlbumInsight)") {
            await autoGenerateInsightIfNeeded()
        }
        .refreshable { await load() }
    }

    private func playingTrackBanner(proxy: ScrollViewProxy, index: Int) -> some View {
        HStack {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.35)) {
                    proxy.scrollTo(songs[index].id, anchor: .center)
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "waveform")
                        .font(.caption2.weight(.bold))
                    Text("正在听第 \(index + 1) 首 · 定位曲目")
                        .font(.caption.weight(.semibold))
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(NaviTheme.accent(for: colorScheme))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    NaviTheme.accent(for: colorScheme).opacity(colorScheme == .dark ? 0.15 : 0.10),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            Spacer()
        }
    }

    private var header: some View {
        let accent = NaviTheme.accent(for: colorScheme)
        return VStack(spacing: 16) {
            // Centered floating Apple-style cover art with cover-tinted ambient shadow
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(headerWashColor.opacity(colorScheme == .dark ? 0.52 : 0.30))
                    .frame(width: 206, height: 206)
                    .blur(radius: 26)
                    .offset(y: 16)

                LibraryArtwork(
                    url: client.coverURL(
                        coverArt: album.coverArt,
                        size: 600
                    ),
                    size: 232
                )
                .shadow(
                    color: .black.opacity(colorScheme == .dark ? 0.45 : 0.18),
                    radius: 22,
                    y: 12
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            Color.white.opacity(colorScheme == .dark ? 0.14 : 0.35),
                            lineWidth: 0.5
                        )
                )
            }
            .padding(.top, 4)

            // Centered Album Title, Clickable Artist, Crisp Eyebrow
            VStack(spacing: 5) {
                Text(album.title)
                    .font(.title2.bold())
                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)

                if let artist = matchedArtist {
                    Button {
                        navigatedArtist = artist
                    } label: {
                        HStack(spacing: 3) {
                            Text(album.artist)
                                .font(.headline.weight(.medium))
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .opacity(0.65)
                        }
                        .foregroundStyle(accent)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(album.artist.isEmpty ? "未知歌手" : album.artist)
                        .font(.headline.weight(.medium))
                        .foregroundStyle(accent.opacity(0.9))
                        .lineLimit(2)
                }

                if !headerEyebrowText.isEmpty {
                    Text(headerEyebrowText)
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                }
            }
            .padding(.horizontal, 8)

            // Restrained Apple Music Translucent Pill Actions
            HStack(spacing: 12) {
                Button {
                    playAll()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "play.fill")
                            .font(.subheadline.weight(.bold))
                        Text("播放")
                            .font(.subheadline.weight(.bold))
                    }
                    .foregroundStyle(accent)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(
                        NaviTheme.subtlePillSurface(for: colorScheme),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(songs.isEmpty)
                .opacity(songs.isEmpty ? 0.45 : 1)

                Button {
                    shufflePlay()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "shuffle")
                            .font(.subheadline.weight(.bold))
                        Text("随机播放")
                            .font(.subheadline.weight(.bold))
                    }
                    .foregroundStyle(accent)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(
                        NaviTheme.subtlePillSurface(for: colorScheme),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(songs.isEmpty)
                .opacity(songs.isEmpty ? 0.45 : 1)
            }

            // De-carded Apple Music Editor's Notes (2-line inline expandable)
            albumEditorsNoteView
        }
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private var albumEditorsNoteView: some View {
        let accent = NaviTheme.accent(for: colorScheme)
        if let insight = cachedInsight {
            let leadText = insight.subjectiveNotes.isEmpty
                ? insight.objectiveNotes
                : insight.subjectiveNotes
            VStack(alignment: .leading, spacing: 6) {
                Text(leadText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineSpacing(3.5)
                    .lineLimit(isEditorialExpanded ? nil : 2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 14) {
                    Button {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
                            isEditorialExpanded.toggle()
                        }
                    } label: {
                        Text(isEditorialExpanded ? "收起" : "更多")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(accent)
                    }
                    .buttonStyle(.plain)

                    if isEditorialExpanded {
                        Button {
                            showAIInsight = true
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "sparkles")
                                    .font(.caption2)
                                Text("查看完整导赏")
                                    .font(.caption.weight(.semibold))
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                            }
                            .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 2)
        } else if isAutoGeneratingInsight {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("正在生成专辑导赏…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.top, 2)
        } else if settings.aiConfiguration != nil {
            HStack {
                Button {
                    showAIInsight = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                            .font(.caption2.weight(.semibold))
                        Text("生成 AI 专辑导赏")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(accent.opacity(0.9))
                }
                .buttonStyle(.plain)
                Spacer()
            }
            .padding(.top, 2)
        }
    }

    private func loadHeaderPalette() async {
        guard let url = client.coverURL(coverArt: album.coverArt, size: 300),
              url.scheme != "navi-demo" else {
            headerPalette = nil
            return
        }
        if let cached = ArtworkPaletteCache.shared.palette(for: url) {
            headerPalette = cached
            return
        }
        guard let image = await ArtworkImageRepository.shared.image(for: url),
              !Task.isCancelled,
              let extracted = await ArtworkColorExtractor.extract(from: image),
              !Task.isCancelled else {
            return
        }
        ArtworkPaletteCache.shared.store(extracted, for: url)
        headerPalette = extracted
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
        let meta = songMetadata(song)
        let isPlaying = player.currentSong?.id == song.id
        return LibrarySongRow(
            song: song,
            leadingLabel: isPlaying ? nil : "\(index + 1)",
            leadingSymbol: isPlaying ? "waveform" : nil,
            metadata: meta,
            showsMetadata: !meta.isEmpty,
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
        // Only repeat format/bitrate per track when the album contains mixed formats;
        // uniform format (e.g. FLAC) is already displayed in the album header.
        if uniformAudioFormat == nil {
            if let suffix = song.suffix, !suffix.isEmpty {
                values.append(suffix.uppercased())
            }
            if let bitRate = song.bitRate, bitRate > 0 {
                values.append("\(bitRate) kbps")
            }
        }
        return values.joined(separator: " · ")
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
