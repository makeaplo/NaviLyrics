import SwiftUI

/// Dedicated Search tab for querying songs, albums, artists, and playlists
/// across the connected Navidrome library.
struct SearchTabView: View {
    @Binding var isSearchActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(NavidromeSession.self) private var session
    @Environment(PlayerStore.self) private var player
    @Environment(FavoritesStore.self) private var favorites
    @Environment(\.playerPresentation) private var playerPresentation
    @Environment(\.bottomBarClearance) private var bottomBarClearance
    @Environment(\.colorScheme) private var colorScheme

    init(isSearchActive: Binding<Bool> = .constant(false)) {
        _isSearchActive = isSearchActive
    }

    @State private var searchText = ""
    @State private var isSearchFieldPresented = false
    @State private var searchResults = SubsonicSearchResults()
    @State private var isSearching = false
    @State private var searchErrorMessage: String?
    @State private var activeSearchQuery = ""
    @State private var searchRevision = 0
    @State private var completedSearchRequest: LibrarySearchRequest?
    @State private var searchLoadRevision = UUID()
    @State private var pageTask: Task<Void, Never>?
    @State private var isLoadingMore = false
    @State private var pageErrorMessage: String?
    @State private var searchScope: LibrarySearchScope = .all

    var body: some View {
        Group {
            if let client = session.client {
                if normalizedSearchQuery.isEmpty {
                    idleSearchView(client: client)
                } else {
                    searchResultList(client: client)
                }
            } else {
                ProgressView("正在连接音乐库…")
            }
        }
        .background(SearchActiveBridge(isSearchFieldPresented: isSearchFieldPresented, isSearchActive: $isSearchActive))
        .navigationTitle("搜索")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(
            text: $searchText,
            isPresented: $isSearchFieldPresented,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "搜索歌曲、歌手、专辑或歌单"
        )
        .onSubmit(of: .search) { searchRevision &+= 1 }
        .task(id: searchRequest) {
            guard let client = session.client else { return }
            await searchIfNeeded(using: client)
        }
        .onDisappear { pageTask?.cancel() }
    }

    private func idleSearchView(client: SubsonicClient) -> some View {
        List {
            if !session.albums.isEmpty {
                Section("探索专辑") {
                    ForEach(Array(session.albums.prefix(6))) { album in
                        NavigationLink(value: album) {
                            AlbumRow(
                                album: album,
                                artworkURL: client.coverURL(coverArt: album.coverArt, size: 180),
                                client: client
                            )
                        }
                    }
                }
            } else {
                ContentUnavailableView(
                    "搜索音乐库",
                    systemImage: "magnifyingglass",
                    description: Text("输入歌曲名、音乐人、专辑或歌单名称")
                )
                .listRowBackground(Color.clear)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(NaviTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
        .contentMargins(.bottom, bottomBarClearance + 16, for: .scrollContent)
    }

    private func searchResultList(client: SubsonicClient) -> some View {
        List {
            searchScopeBar

            if let warning = searchResults.warningMessage {
                LibraryRefreshNotice(message: warning) { searchRevision &+= 1 }
            }

            if isSearching && !hasVisibleSearchResults {
                HStack {
                    Spacer()
                    ProgressView("正在搜索…")
                    Spacer()
                }
                .listRowBackground(Color.clear)
            } else if let searchErrorMessage {
                ContentUnavailableView {
                    Label("搜索失败", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(searchErrorMessage)
                } actions: {
                    Button("重试") { searchRevision &+= 1 }
                }
                .listRowBackground(Color.clear)
            } else if !hasVisibleSearchResults {
                ContentUnavailableView {
                    Label("没有\(searchScope.title)结果", systemImage: "magnifyingglass")
                } description: {
                    Text("可以切换分类或修改搜索词")
                }
                .listRowBackground(Color.clear)
            } else {
                searchSections(client: client)
            }

            if let pageErrorMessage {
                Text(pageErrorMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if searchResults.hasMore {
                Button {
                    loadMoreSearchResults(using: client)
                } label: {
                    HStack {
                        Spacer()
                        if isLoadingMore { ProgressView() }
                        Text(isLoadingMore ? "正在载入…" : "载入更多结果")
                        Spacer()
                    }
                    .frame(minHeight: 44)
                }
                .disabled(isLoadingMore || isSearching)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(NaviTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
        .contentMargins(.bottom, bottomBarClearance + 16, for: .scrollContent)
        .refreshable { await searchIfNeeded(using: client, force: true) }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isSearching)
    }

    private var visibleScopes: [LibrarySearchScope] {
        let nonEmptyCategories = LibrarySearchScope.allCases.filter {
            $0 != .all && scopeCount(for: $0) > 0
        }
        guard nonEmptyCategories.count > 1 else {
            return []
        }
        var scopes: [LibrarySearchScope] = [.all]
        scopes.append(contentsOf: nonEmptyCategories)
        if !scopes.contains(searchScope) {
            scopes.append(searchScope)
        }
        return scopes
    }

    @ViewBuilder
    private var searchScopeBar: some View {
        let scopes = visibleScopes
        if !scopes.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(scopes) { scope in
                        Button {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                                searchScope = scope
                            }
                        } label: {
                            Text("\(scope.title) \(scopeCount(for: scope))")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(searchScope == scope ? Color.white : Color.primary)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 32)
                                .background(
                                    searchScope == scope
                                        ? Color.accentColor
                                        : Color.secondary.opacity(0.12),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
        }
    }

    @ViewBuilder
    private func searchSections(client: SubsonicClient) -> some View {
        if searchScope.showsSongs, !searchResults.songs.isEmpty {
            let groupedItems = SearchSongVersionGrouper.group(searchResults.songs)
            Section("歌曲 · \(searchResults.songs.count)") {
                ForEach(groupedItems) { item in
                    switch item {
                    case let .single(song, index):
                        LibrarySongRow(
                            song: song,
                            artworkURL: client.coverURL(coverArt: song.coverArt, size: 180),
                            isFavorite: favorites.isFavorite(songID: song.id, fallback: song.isStarred),
                            isFavoriteUpdating: favorites.isUpdating(songID: song.id),
                            client: client,
                            onPlay: { playSearchResult(at: index, using: client) },
                            onToggleFavorite: { toggleFavorite(song, using: client) }
                        )
                    case let .group(_, baseTitle, artist, entries):
                        VStack(alignment: .leading, spacing: 2) {
                            Text(baseTitle)
                                .font(.headline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                            Text(
                                [artist.isEmpty ? nil : artist, "\(entries.count) 个版本"]
                                    .compactMap { $0 }
                                    .joined(separator: " · ")
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        }
                        .padding(.top, 4)
                        .padding(.bottom, 2)
                        .listRowSeparator(.hidden, edges: .bottom)

                        ForEach(entries) { entry in
                            searchVersionRow(entry, using: client)
                        }
                    }
                }
            }
        }

        if searchScope.showsAlbums, !searchResults.albums.isEmpty {
            Section("专辑 · \(searchResults.albums.count)") {
                ForEach(searchResults.albums) { album in
                    NavigationLink(value: album) {
                        AlbumRow(
                            album: album,
                            artworkURL: client.coverURL(coverArt: album.coverArt, size: 180),
                            client: client
                        )
                    }
                }
            }
        }

        if searchScope.showsArtists, !searchResults.artists.isEmpty {
            Section("音乐人 · \(searchResults.artists.count)") {
                ForEach(searchResults.artists) { artist in
                    NavigationLink(value: artist) {
                        ArtistRow(artist: artist)
                    }
                }
            }
        }

        if searchScope.showsPlaylists, !searchResults.playlists.isEmpty {
            Section("歌单 · \(searchResults.playlists.count)") {
                ForEach(searchResults.playlists) { playlist in
                    NavigationLink(value: playlist) {
                        PlaylistRow(
                            playlist: playlist,
                            artworkURL: client.coverURL(coverArt: playlist.coverArt, size: 180)
                        )
                    }
                }
            }
        }
    }

    private var normalizedSearchQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var searchRequest: LibrarySearchRequest {
        LibrarySearchRequest(
            connectionID: session.client?.connectionID,
            query: normalizedSearchQuery,
            revision: searchRevision
        )
    }

    private var hasVisibleSearchResults: Bool {
        switch searchScope {
        case .all: !searchResults.isEmpty
        case .songs: !searchResults.songs.isEmpty
        case .albums: !searchResults.albums.isEmpty
        case .artists: !searchResults.artists.isEmpty
        case .playlists: !searchResults.playlists.isEmpty
        }
    }

    private func scopeCount(for scope: LibrarySearchScope) -> Int {
        switch scope {
        case .all:
            searchResults.songs.count + searchResults.albums.count
                + searchResults.artists.count + searchResults.playlists.count
        case .songs: searchResults.songs.count
        case .albums: searchResults.albums.count
        case .artists: searchResults.artists.count
        case .playlists: searchResults.playlists.count
        }
    }

    private func searchIfNeeded(using client: SubsonicClient, force: Bool = false) async {
        let request = searchRequest
        let query = request.query
        guard !query.isEmpty else {
            pageTask?.cancel()
            activeSearchQuery = ""
            searchResults = SubsonicSearchResults()
            searchErrorMessage = nil
            pageErrorMessage = nil
            isSearching = false
            isLoadingMore = false
            completedSearchRequest = nil
            return
        }
        if !force, completedSearchRequest == request { return }

        pageTask?.cancel()
        isLoadingMore = false
        pageErrorMessage = nil
        let revision = UUID()
        searchLoadRevision = revision
        isSearching = true
        searchErrorMessage = nil
        defer { if searchLoadRevision == revision { isSearching = false } }

        if !force {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, searchLoadRevision == revision else { return }
        }

        do {
            let loaded = try await client.search(query: query)
            try Task.checkCancellation()
            guard searchLoadRevision == revision else { return }
            activeSearchQuery = query
            searchResults = loaded
            completedSearchRequest = request
            if searchScope != .all, scopeCount(for: searchScope) == 0, !loaded.isEmpty {
                searchScope = .all
            }
        } catch is CancellationError {
            return
        } catch {
            guard searchLoadRevision == revision else { return }
            searchErrorMessage = error.localizedDescription
        }
    }

    private func loadMoreSearchResults(using client: SubsonicClient) {
        guard !isLoadingMore, !isSearching, searchResults.hasMore else { return }
        let query = activeSearchQuery
        guard !query.isEmpty else { return }
        let previous = searchResults
        let revision = searchLoadRevision
        isLoadingMore = true
        pageErrorMessage = nil

        pageTask?.cancel()
        pageTask = Task {
            defer { if searchLoadRevision == revision { isLoadingMore = false } }
            do {
                let updated = try await client.search(query: query, after: previous)
                try Task.checkCancellation()
                guard searchLoadRevision == revision, activeSearchQuery == query else { return }
                searchResults = updated
            } catch is CancellationError {
                return
            } catch {
                guard searchLoadRevision == revision else { return }
                pageErrorMessage = "载入更多结果失败：\(error.localizedDescription)"
            }
        }
    }

    private func playSearchResult(at index: Int, using client: SubsonicClient) {
        guard searchResults.songs.indices.contains(index) else { return }
        let queue = searchResults.songs.map { client.makeNowPlayingSong(from: $0) }
        player.load(queue: queue, startingAt: index, source: .search)
        playerPresentation.wrappedValue = true
    }

    private func searchVersionRow(
        _ entry: SearchSongVersionGrouper.VersionEntry,
        using client: SubsonicClient
    ) -> some View {
        let song = entry.song
        let isFav = favorites.isFavorite(songID: song.id, fallback: song.isStarred)
        return HStack(spacing: 8) {
            Button {
                playSearchResult(at: entry.originalIndex, using: client)
            } label: {
                HStack(spacing: 10) {
                    LibraryArtwork(
                        url: client.coverURL(coverArt: song.coverArt, size: 180),
                        size: 48
                    )
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.versionLabel)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Text(entry.detailSubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Text(Self.timeString(song.duration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                "\(song.title)，\(entry.versionLabel)，\(entry.detailSubtitle)，\(Self.timeString(song.duration))"
            )
            .accessibilityHint("播放该版本；长按查看更多操作")

            FavoriteButton(
                isFavorite: isFav,
                isUpdating: favorites.isUpdating(songID: song.id)
            ) {
                toggleFavorite(song, using: client)
            }
        }
        .modifier(
            SongQuickActionsModifier(
                song: song,
                client: client,
                isFavorite: isFav,
                enableTrailingSwipeActions: true
            )
        )
    }

    private static func timeString(_ time: TimeInterval) -> String {
        guard time.isFinite, time > 0 else { return "--:--" }
        return String(format: "%d:%02d", Int(time) / 60, Int(time) % 60)
    }

    private func toggleFavorite(_ song: SubsonicSong, using client: SubsonicClient) {
        Task { _ = await favorites.toggle(song: song, using: client) }
    }
}

private enum LibrarySearchScope: String, CaseIterable, Hashable, Identifiable {
    case all
    case songs
    case albums
    case artists
    case playlists

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "全部"
        case .songs: "歌曲"
        case .albums: "专辑"
        case .artists: "音乐人"
        case .playlists: "歌单"
        }
    }

    var showsSongs: Bool { self == .all || self == .songs }
    var showsAlbums: Bool { self == .all || self == .albums }
    var showsArtists: Bool { self == .all || self == .artists }
    var showsPlaylists: Bool { self == .all || self == .playlists }
}

private struct LibrarySearchRequest: Hashable {
    let connectionID: UUID?
    let query: String
    let revision: Int
}

private struct SearchActiveBridge: View {
    let isSearchFieldPresented: Bool
    @Binding var isSearchActive: Bool
    @Environment(\.isSearching) private var isSearching

    var body: some View {
        Color.clear
            .onChange(of: isSearching || isSearchFieldPresented, initial: true) { _, active in
                isSearchActive = active
            }
            .onDisappear {
                isSearchActive = false
            }
    }
}
