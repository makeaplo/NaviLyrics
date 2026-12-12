import SwiftUI

private enum LibraryCatalogSegment: String, CaseIterable, Identifiable {
    case albums
    case artists
    case songs

    var id: String { rawValue }

    var title: String {
        switch self {
        case .albums: "专辑"
        case .artists: "音乐人"
        case .songs: "歌曲"
        }
    }
}

nonisolated enum AllSongsSortOption: String, CaseIterable, Identifiable, Sendable {
    case title
    case artist
    case album
    case defaultOrder

    var id: String { rawValue }

    var title: String {
        switch self {
        case .title: "按歌名"
        case .artist: "按音乐人"
        case .album: "按专辑"
        case .defaultOrder: "按添加顺序"
        }
    }

    func sort(_ songs: [SubsonicSong]) -> [SubsonicSong] {
        switch self {
        case .defaultOrder:
            return songs
        case .title:
            return songs.sorted {
                $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        case .artist:
            return songs.sorted {
                let cmp = $0.artist.localizedStandardCompare($1.artist)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        case .album:
            return songs.sorted {
                let cmp = $0.album.localizedStandardCompare($1.album)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        }
    }

    static func filter(_ songs: [SubsonicSong], query: String) -> [SubsonicSong] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return songs }
        return songs.filter { song in
            song.title.localizedCaseInsensitiveContains(trimmed)
                || song.artist.localizedCaseInsensitiveContains(trimmed)
                || song.album.localizedCaseInsensitiveContains(trimmed)
        }
    }
}

/// Pure structured NAS catalog browser ("音乐库"):
/// Tight top header, sleek compact pill tabs ("专辑" / "音乐人"), 2-column album grid,
/// and an iPhone Contacts-style A–Z quick-scroll rail for Artists (with Chinese Pinyin support).
struct ContentView: View {
    @Environment(NavidromeSession.self) private var session
    @Environment(FavoritesStore.self) private var favorites
    @Environment(PlayerStore.self) private var player
    @Environment(LibrarySongCatalogStore.self) private var catalog
    @Environment(\.playerPresentation) private var playerPresentation
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.bottomBarClearance) private var bottomBarClearance

    @State private var selectedSegment: LibraryCatalogSegment = .albums
    @State private var albumSort: AlbumLibrarySortOption = .recentlyAdded
    @State private var songSort: AllSongsSortOption = .title
    @State private var songFilterQuery: String = ""
    @State private var allSongs: [SubsonicSong] = []
    @State private var isLoadingAllSongs = false
    @State private var allSongsError: String?
    @State private var allSongsLoadRevision = 0
    @State private var artists: [SubsonicArtist] = []
    @State private var isLoadingArtists = false
    @State private var artistsError: String?
    @State private var artistsLoadRevision = 0
    @State private var activeScrubLetter: String?
    @State private var isIndexRailVisible = false
    @State private var indexRailHideTask: Task<Void, Never>?
    @State private var scrubHapticTrigger = 0
    @State private var showSettings = false
    @State private var flaggingTrack: FlaggableTrack?
    @State private var playlistSongsToAdd: [SubsonicSong]?
    @State private var albumsFeatherProgress: Double = 0
    @State private var artistsFeatherProgress: Double = 0
    @State private var songsFeatherProgress: Double = 0

    private let gridColumns = [
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14),
    ]

    var body: some View {
        Group {
            if let client = session.client {
                Group {
                    switch selectedSegment {
                    case .albums:
                        albumsGridView(client: client)
                    case .artists:
                        artistsIndexedView(client: client)
                    case .songs:
                        allSongsListView(client: client)
                    }
                }
                .safeAreaInset(edge: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        headerBar
                        compactSegmentBar
                    }
                    .background(
                        TopHeaderFeatherBackground(
                            visibility: activeFeatherProgress
                        )
                    )
                }
                .background(Color(uiColor: .systemGroupedBackground))
                .task(id: favorites.activeServerURL) {
                    guard !favorites.activeServerURL.isEmpty else { return }
                    await favorites.refresh(using: client)
                }
            } else {
                ProgressView("正在连接音乐库…")
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
        .sheet(item: $flaggingTrack) { track in
            TrackIssueFlagSheet(track: track, screen: "library_songs")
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

    // MARK: - Compact Header & Pill Switcher

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 12) {
            Text("音乐库")
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(.primary)

            Spacer()

            if selectedSegment == .albums {
                Menu {
                    Picker("专辑排序", selection: $albumSort) {
                        ForEach(AlbumLibrarySortOption.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                } label: {
                    headerCircleIcon("arrow.up.arrow.down")
                }
                .tint(.primary)
                .accessibilityLabel("专辑排序")
            } else if selectedSegment == .songs {
                Menu {
                    Picker("歌曲排序", selection: $songSort) {
                        ForEach(AllSongsSortOption.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                } label: {
                    headerCircleIcon("arrow.up.arrow.down")
                }
                .tint(.primary)
                .accessibilityLabel("歌曲排序")
            }

            Button {
                showSettings = true
            } label: {
                headerCircleIcon("gearshape")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("设置")
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private func headerCircleIcon(_ systemImage: String) -> some View {
        Image(systemName: systemImage)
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

    private var compactSegmentBar: some View {
        HStack(spacing: 8) {
            ForEach(LibraryCatalogSegment.allCases) { segment in
                let isSelected = selectedSegment == segment
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                        selectedSegment = segment
                    }
                } label: {
                    Text(segment.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isSelected ? Color.white : Color.primary.opacity(0.82))
                        .padding(.horizontal, 16)
                        .frame(height: 32)
                        .background(
                            Capsule(style: .continuous)
                                .fill(
                                    isSelected
                                        ? Color.accentColor
                                        : (colorScheme == .dark
                                            ? Color.white.opacity(0.10)
                                            : Color.black.opacity(0.06))
                                )
                        )
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 8)

            Text(countLabel)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }

    private var activeFeatherProgress: Double {
        switch selectedSegment {
        case .albums: albumsFeatherProgress
        case .artists: artistsFeatherProgress
        case .songs: songsFeatherProgress
        }
    }

    private var countLabel: String {
        switch selectedSegment {
        case .albums:
            let sortPrefix = albumSort == .recentlyAdded ? "最近添加 · " : ""
            return "\(sortPrefix)\(sortedAlbums.count) 张"
        case .artists:
            return artists.isEmpty ? "" : "\(artists.count) 位"
        case .songs:
            return filteredAllSongs.isEmpty ? "" : "\(filteredAllSongs.count) 首"
        }
    }

    // MARK: - Albums Grid

    private var sortedAlbums: [SubsonicAlbum] {
        switch albumSort {
        case .recentlyAdded:
            return session.albums
        case .title:
            return session.albums.sorted {
                $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        case .artist:
            return session.albums.sorted {
                let cmp = $0.artist.localizedStandardCompare($1.artist)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        case .year:
            return session.albums.sorted {
                let lhs = $0.year ?? 0
                let rhs = $1.year ?? 0
                if lhs != rhs { return lhs > rhs }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        }
    }

    private func albumsGridView(client: SubsonicClient) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let error = session.libraryErrorMessage {
                    LibraryRefreshNotice(message: error) {
                        Task { await session.refreshLibrary() }
                    }
                    .padding(.horizontal, 16)
                }

                if sortedAlbums.isEmpty {
                    ContentUnavailableView(
                        "音乐库为空",
                        systemImage: "square.stack",
                        description: Text("Navidrome 尚未返回任何专辑")
                    )
                    .padding(.top, 48)
                } else {
                    LazyVGrid(columns: gridColumns, spacing: 18) {
                        ForEach(sortedAlbums) { album in
                            NavigationLink(value: album) {
                                AlbumGridCard(
                                    album: album,
                                    artworkURL: client.coverURL(
                                        coverArt: album.coverArt,
                                        size: 400
                                    ),
                                    client: client
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 2)
                    .padding(.bottom, bottomBarClearance + 20)
                }
            }
        }
        .trackTopHeaderFeather($albumsFeatherProgress)
        .refreshable {
            await session.refreshLibrary()
            await favorites.refresh(using: client)
            allSongs = []
            allSongsLoadRevision &+= 1
        }
    }

    // MARK: - All Songs Browser

    private var filteredAllSongs: [SubsonicSong] {
        let filtered = AllSongsSortOption.filter(allSongs, query: songFilterQuery)
        return songSort.sort(filtered)
    }

    private func allSongsListView(client: SubsonicClient) -> some View {
        Group {
            if isLoadingAllSongs && allSongs.isEmpty {
                VStack {
                    Spacer()
                    ProgressView("正在整理曲库歌曲…")
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else if let allSongsError, allSongs.isEmpty {
                ContentUnavailableView {
                    Label("无法载入全部歌曲", systemImage: "music.note")
                } description: {
                    Text(allSongsError)
                } actions: {
                    Button("重试") { allSongsLoadRevision &+= 1 }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let displayedSongs = filteredAllSongs
                List {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .foregroundStyle(.secondary)
                            TextField("筛选歌名、音乐人或专辑", text: $songFilterQuery)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            if !songFilterQuery.isEmpty {
                                Button {
                                    songFilterQuery = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        if !displayedSongs.isEmpty {
                            HStack(spacing: 10) {
                                Button {
                                    playAllSongs(displayedSongs, startingAt: 0, shuffle: false, client: client)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "play.fill")
                                            .font(.subheadline.weight(.semibold))
                                        Text("播放全部")
                                            .font(.subheadline.weight(.semibold))
                                    }
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 40)
                                    .background(Color.accentColor, in: Capsule(style: .continuous))
                                    .contentShape(Capsule(style: .continuous))
                                }
                                .buttonStyle(.plain)

                                Button {
                                    playAllSongs(displayedSongs, startingAt: 0, shuffle: true, client: client)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "shuffle")
                                            .font(.subheadline.weight(.semibold))
                                        Text("随机播放")
                                            .font(.subheadline.weight(.semibold))
                                    }
                                    .foregroundStyle(Color.accentColor)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 40)
                                    .background(
                                        Color.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.12),
                                        in: Capsule(style: .continuous)
                                    )
                                    .contentShape(Capsule(style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                            .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))
                        }
                    }

                    if displayedSongs.isEmpty {
                        ContentUnavailableView(
                            songFilterQuery.isEmpty ? "暂无歌曲" : "未找到匹配歌曲",
                            systemImage: "music.note"
                        )
                        .listRowBackground(Color.clear)
                    } else {
                        Section {
                            ForEach(Array(displayedSongs.enumerated()), id: \.element.id) { index, song in
                                Button {
                                    playAllSongs(displayedSongs, startingAt: index, shuffle: false, client: client)
                                } label: {
                                    HStack(spacing: 12) {
                                        LibraryArtwork(
                                            url: client.coverURL(coverArt: song.coverArt, size: 120),
                                            size: 44
                                        )
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(song.title)
                                                .font(.body)
                                                .foregroundStyle(
                                                    player.currentSong?.id == song.id
                                                        ? Color.accentColor
                                                        : Color.primary
                                                )
                                                .lineLimit(1)
                                            Text([song.artist, song.album].filter { !$0.isEmpty }.joined(separator: " · "))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 6)
                                        if song.duration > 0 {
                                            Text(formatAllSongDuration(Int(song.duration.rounded())))
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button {
                                        player.enqueue([client.makeNowPlayingSong(from: song)], afterCurrent: true)
                                    } label: {
                                        Label("下一首播放", systemImage: "text.insert")
                                    }
                                    Button {
                                        player.enqueue([client.makeNowPlayingSong(from: song)], afterCurrent: false)
                                    } label: {
                                        Label("加入播放队尾", systemImage: "text.append")
                                    }
                                    Button {
                                        playlistSongsToAdd = [song]
                                    } label: {
                                        Label("加入歌单", systemImage: "text.badge.plus")
                                    }
                                    Button {
                                        Task {
                                            _ = await favorites.toggle(song: song, using: client)
                                        }
                                    } label: {
                                        let starred = favorites.isFavorite(songID: song.id)
                                        Label(
                                            starred ? "取消收藏" : "收藏歌曲",
                                            systemImage: starred ? "heart.slash" : "heart"
                                        )
                                    }
                                    Divider()
                                    Button {
                                        flaggingTrack = FlaggableTrack(song: song, client: client)
                                    } label: {
                                        Label("标记异常歌曲", systemImage: "flag")
                                    }
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button {
                                        playlistSongsToAdd = [song]
                                        AnalyticsEventStore.shared.trackUI("swipe_add_to_playlist", screen: "library_songs")
                                    } label: {
                                        Label("加入歌单", systemImage: "text.badge.plus")
                                    }
                                    .tint(.indigo)

                                    Button {
                                        player.enqueue([client.makeNowPlayingSong(from: song)], afterCurrent: true)
                                        AnalyticsEventStore.shared.trackUI("swipe_play_next", screen: "library_songs")
                                    } label: {
                                        Label("下一首", systemImage: "text.insert")
                                    }
                                    .tint(.orange)
                                }
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .contentMargins(.top, 4, for: .scrollContent)
                .contentMargins(.bottom, bottomBarClearance + 16, for: .scrollContent)
                .trackTopHeaderFeather($songsFeatherProgress)
                .refreshable {
                    await loadAllSongs(using: client, force: true)
                }
            }
        }
        .task(id: allSongsLoadRevision) {
            await loadAllSongs(using: client, force: false)
        }
    }

    private func loadAllSongs(using client: SubsonicClient, force: Bool) async {
        if !force, !allSongs.isEmpty { return }
        isLoadingAllSongs = true
        allSongsError = nil
        defer { isLoadingAllSongs = false }
        do {
            let fetched = try await catalog.songs(
                for: session.albums,
                using: client,
                force: force
            )
            var seenIDs = Set<String>()
            allSongs = fetched.filter { seenIDs.insert($0.id).inserted }
        } catch is CancellationError {
            return
        } catch {
            allSongsError = error.localizedDescription
        }
    }

    private func playAllSongs(
        _ songs: [SubsonicSong],
        startingAt index: Int,
        shuffle: Bool,
        client: SubsonicClient
    ) {
        guard !songs.isEmpty else { return }
        let items = songs.map { client.makeNowPlayingSong(from: $0) }
        if shuffle {
            let shuffled = items.shuffled()
            player.load(queue: shuffled, startingAt: 0, autoplay: true, source: .allSongs)
        } else {
            let safeIndex = min(max(index, 0), items.count - 1)
            player.load(queue: items, startingAt: safeIndex, autoplay: true, source: .allSongs)
        }
        AnalyticsEventStore.shared.trackUI(
            shuffle ? "all_songs_shuffle" : "all_songs_play",
            screen: "library_songs",
            properties: ["count": "\(items.count)"]
        )
        playerPresentation.wrappedValue = true
    }

    private func formatAllSongDuration(_ seconds: Int) -> String {
        let mins = seconds / 60
        let secs = seconds % 60
        return String(format: "%d:%02d", mins, secs)
    }

    // MARK: - Artists Indexed View (iPhone Contacts-Style A–Z Quick Scroll)

    private var groupedArtists: [ArtistAlphabetSection] {
        ArtistSectionIndex.group(artists)
    }

    private func artistsIndexedView(client: SubsonicClient) -> some View {
        ZStack(alignment: .trailing) {
            if isLoadingArtists && artists.isEmpty {
                VStack {
                    Spacer()
                    ProgressView("正在载入音乐人…")
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else if let artistsError, artists.isEmpty {
                ContentUnavailableView {
                    Label("无法载入音乐人", systemImage: "person.2")
                } description: {
                    Text(artistsError)
                } actions: {
                    Button("重试") { artistsLoadRevision &+= 1 }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if artists.isEmpty {
                ContentUnavailableView(
                    "暂无音乐人",
                    systemImage: "person.2"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let sections = groupedArtists
                ScrollViewReader { scrollProxy in
                    ZStack(alignment: .trailing) {
                        List {
                            ForEach(sections) { section in
                                Section {
                                    ForEach(section.artists) { artist in
                                        NavigationLink(value: artist) {
                                            ArtistRow(artist: artist)
                                        }
                                    }
                                } header: {
                                    Text(section.letter)
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(.secondary)
                                }
                                .id(section.letter)
                            }
                        }
                        .listStyle(.insetGrouped)
                        .contentMargins(.bottom, bottomBarClearance + 16, for: .scrollContent)
                        .trackTopHeaderFeather($artistsFeatherProgress)
                        .onScrollGeometryChange(for: CGFloat.self) { geometry in
                            geometry.contentOffset.y
                        } action: { oldValue, newValue in
                            guard abs(newValue - oldValue) > 2 else { return }
                            revealIndexRailTemporarily()
                        }
                        .refreshable {
                            await loadArtists(using: client, force: true)
                        }

                        // Auto-hiding floating glass A–Z index rail (hidden when idle so cards stay 100% symmetrical)
                        ArtistSectionIndexRail(
                            letters: sections.map(\.letter),
                            activeLetter: activeScrubLetter,
                            isVisible: isIndexRailVisible || activeScrubLetter != nil,
                            onSelect: { letter in
                                indexRailHideTask?.cancel()
                                isIndexRailVisible = true
                                if activeScrubLetter != letter {
                                    activeScrubLetter = letter
                                    scrubHapticTrigger &+= 1
                                    scrollProxy.scrollTo(letter, anchor: .top)
                                }
                            },
                            onEnd: {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    activeScrubLetter = nil
                                }
                                scheduleIndexRailHide()
                            }
                        )
                        .padding(.trailing, 4)
                        .padding(.bottom, bottomBarClearance + 8)

                        // Floating translucent letter HUD while scrubbing
                        if let activeScrubLetter {
                            Text(activeScrubLetter)
                                .font(.system(size: 32, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                                .frame(width: 64, height: 64)
                                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                                }
                                .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                                .allowsHitTesting(false)
                                .transition(.opacity.combined(with: .scale(scale: 0.9)))
                        }
                    }
                    .sensoryFeedback(.selection, trigger: scrubHapticTrigger)
                    .onDisappear {
                        indexRailHideTask?.cancel()
                    }
                }
            }
        }
        .task(id: artistsLoadRevision) {
            await loadArtists(using: client)
        }
    }

    private func revealIndexRailTemporarily() {
        if !isIndexRailVisible {
            withAnimation(.easeOut(duration: 0.16)) {
                isIndexRailVisible = true
            }
        }
        scheduleIndexRailHide()
    }

    private func scheduleIndexRailHide() {
        indexRailHideTask?.cancel()
        indexRailHideTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(1400))
            } catch {
                return
            }
            guard !Task.isCancelled, activeScrubLetter == nil else { return }
            withAnimation(.easeOut(duration: 0.3)) {
                isIndexRailVisible = false
            }
        }
    }

    private func loadArtists(using client: SubsonicClient, force: Bool = false) async {
        if !force, !artists.isEmpty { return }
        if !force, !session.cachedArtists.isEmpty {
            artists = session.cachedArtists
            return
        }
        isLoadingArtists = true
        artistsError = nil
        defer { isLoadingArtists = false }
        do {
            artists = try await client.artists()
        } catch is CancellationError {
            return
        } catch {
            artistsError = error.localizedDescription
        }
    }
}

/// Auto-hiding floating glass A–Z quick-scroll rail on the right edge.
/// Stays invisible while reading so list cards remain symmetrical, then glides in
/// while scrolling or when touching the right edge.
private struct ArtistSectionIndexRail: View {
    let letters: [String]
    let activeLetter: String?
    let isVisible: Bool
    let onSelect: (String) -> Void
    let onEnd: () -> Void

    var body: some View {
        VStack(spacing: 0.5) {
            ForEach(letters, id: \.self) { letter in
                Text(letter)
                    .font(.system(size: 9.5, weight: activeLetter == letter ? .heavy : .semibold))
                    .foregroundStyle(
                        activeLetter == letter
                            ? Color.white
                            : Color.primary.opacity(0.75)
                    )
                    .frame(width: 17, height: 14)
                    .background {
                        if activeLetter == letter {
                            Circle().fill(Color.accentColor)
                        }
                    }
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 2)
        .background {
            Capsule(style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay {
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                }
                .shadow(color: .black.opacity(0.28), radius: 8, y: 2)
        }
        .opacity(isVisible ? 1 : 0.001)
        .scaleEffect(x: isVisible ? 1 : 0.88, y: 1, anchor: .trailing)
        .contentShape(Rectangle())
        .overlay {
            GeometryReader { proxy in
                Color.clear
                    .frame(width: 24)
                    .frame(maxHeight: .infinity, alignment: .trailing)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                guard !letters.isEmpty else { return }
                                let height = max(proxy.size.height, 1)
                                let fraction = min(max(value.location.y / height, 0), 0.9999)
                                let index = Int(fraction * CGFloat(letters.count))
                                if letters.indices.contains(index) {
                                    onSelect(letters[index])
                                }
                            }
                            .onEnded { _ in
                                onEnd()
                            }
                    )
            }
        }
        .accessibilityHidden(true)
    }
}

private struct AlbumGridCard: View {
    let album: SubsonicAlbum
    let artworkURL: URL?
    let client: SubsonicClient

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { proxy in
                LibraryArtwork(url: artworkURL, size: proxy.size.width)
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 4)
            }
            .aspectRatio(1, contentMode: .fit)

            Text(album.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .modifier(AlbumQuickActionsModifier(album: album, client: client))
    }

    private var subtitle: String {
        let artist = album.artist.isEmpty ? "未知音乐人" : album.artist
        if let year = album.year {
            return "\(artist) · \(year)"
        }
        return artist
    }
}

struct AlbumRow: View {
    let album: SubsonicAlbum
    let artworkURL: URL?
    let quickActionClient: SubsonicClient?

    init(
        album: SubsonicAlbum,
        artworkURL: URL?,
        client: SubsonicClient? = nil
    ) {
        self.album = album
        self.artworkURL = artworkURL
        quickActionClient = client
    }

    @ViewBuilder
    var body: some View {
        if let quickActionClient {
            rowContent
                .modifier(
                    AlbumQuickActionsModifier(
                        album: album,
                        client: quickActionClient
                    )
                )
        } else {
            rowContent
        }
    }

    private var rowContent: some View {
        HStack(spacing: 12) {
            LibraryArtwork(url: artworkURL, size: 54)
            VStack(alignment: .leading, spacing: 3) {
                Text(album.title)
                    .font(.body)
                    .lineLimit(2)
                Text(album.artist.isEmpty ? "未知歌手" : album.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("打开专辑；长按查看更多操作")
    }
}

struct ArtistRow: View {
    let artist: SubsonicArtist

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(monogramColor.opacity(0.18))
                .frame(width: 44, height: 44)
                .overlay {
                    Text(monogramText)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(monogramColor)
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(artist.name)
                    .font(.body)
                    .lineLimit(1)
                Text("\(artist.albumCount) 张专辑")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("打开音乐人")
    }

    private var monogramText: String {
        let trimmed = artist.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "?" }
        return String(first).uppercased()
    }

    private var monogramColor: Color {
        let palette: [Color] = [.blue, .indigo, .purple, .pink, .teal, .orange, .cyan]
        let hash = abs(artist.name.hashValue)
        return palette[hash % palette.count]
    }
}
