import SwiftUI

struct PlaylistsView: View {
    let client: SubsonicClient

    @Environment(FavoritesStore.self) private var favorites
    @Environment(PlayerStore.self) private var player
    @Environment(\.playerPresentation) private var playerPresentation
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bottomBarClearance) private var bottomBarClearance
    @State private var playlists: [SubsonicPlaylist] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var loadRevision = 0
    @State private var requestRevision = UUID()
    @State private var showCreatePlaylist = false
    @State private var showAIMoodPlaylist = false
    @State private var editingPlaylist: SubsonicPlaylist?
    @State private var playlistToDelete: SubsonicPlaylist?
    @State private var operationErrorMessage: String?
    @State private var headerFeatherProgress: Double = 0

    var body: some View {
        List {
            favoritesHeroSection

            if isLoading && playlists.isEmpty {
                HStack {
                    Spacer()
                    ProgressView("正在载入播放列表…")
                    Spacer()
                }
                .listRowBackground(Color.clear)
            } else if let errorMessage, playlists.isEmpty {
                ContentUnavailableView {
                    Label("无法载入播放列表", systemImage: "music.note.list")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("重试") { loadRevision &+= 1 }
                }
                .listRowBackground(Color.clear)
            } else if playlists.isEmpty {
                ContentUnavailableView(
                    "还没有播放列表",
                    systemImage: "music.note.list"
                )
                .listRowBackground(Color.clear)
            } else {
                if let errorMessage {
                    LibraryRefreshNotice(message: errorMessage) { loadRevision &+= 1 }
                }
                Section("播放列表 · \(playlists.count)") {
                    ForEach(playlists) { playlist in
                        NavigationLink(value: playlist) {
                            PlaylistRow(
                                playlist: playlist,
                                artworkURL: client.coverURL(
                                    coverArt: playlist.coverArt,
                                    size: 180
                                )
                            )
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                playlistToDelete = playlist
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            Button {
                                editingPlaylist = playlist
                            } label: {
                                Label("重命名", systemImage: "pencil")
                            }
                            .tint(.orange)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(NaviTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
        .contentMargins(.top, 4, for: .scrollContent)
        .contentMargins(.bottom, bottomBarClearance + 16, for: .scrollContent)
        .trackTopHeaderFeather($headerFeatherProgress)
        .safeAreaInset(edge: .top, spacing: 0) {
            playlistsHeaderBar
                .background(TopHeaderFeatherBackground(visibility: headerFeatherProgress))
        }
        .task(id: loadRevision) {
            await favorites.refresh(using: client)
            await load()
        }
        .refreshable {
            await favorites.refresh(using: client)
            await load()
        }
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showCreatePlaylist) {
            PlaylistEditorView(client: client) {
                loadRevision &+= 1
            }
        }
        .sheet(isPresented: $showAIMoodPlaylist) {
            AIMoodPlaylistSheet(client: client) {
                loadRevision &+= 1
            }
        }
        .sheet(item: $editingPlaylist) { playlist in
            PlaylistEditorView(client: client, playlist: playlist) {
                loadRevision &+= 1
            }
        }
        .alert(
            "删除播放列表？",
            isPresented: Binding(
                get: { playlistToDelete != nil },
                set: { isPresented in
                    if !isPresented { playlistToDelete = nil }
                }
            )
        ) {
            Button("删除", role: .destructive) {
                guard let playlist = playlistToDelete else { return }
                playlistToDelete = nil
                Task { await delete(playlist) }
            }
            Button("取消", role: .cancel) {
                playlistToDelete = nil
            }
        } message: {
            Text("删除后无法在 NaviLyrics 中恢复此播放列表。")
        }
        .alert(
            "播放列表操作失败",
            isPresented: Binding(
                get: { operationErrorMessage != nil },
                set: { isPresented in
                    if !isPresented { operationErrorMessage = nil }
                }
            )
        ) {
            Button("好", role: .cancel) {
                operationErrorMessage = nil
            }
        } message: {
            Text(operationErrorMessage ?? "请稍后重试。")
        }
    }

    private var playlistsHeaderBar: some View {
        HStack(alignment: .center, spacing: 10) {
            Text("歌单")
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(.primary)
            Spacer()
            Button {
                showAIMoodPlaylist = true
            } label: {
                Image(systemName: "sparkles")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.purple)
                    .frame(width: 34, height: 34)
                    .background(
                        Circle()
                            .fill(Color.purple.opacity(colorScheme == .dark ? 0.22 : 0.12))
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("AI 氛围歌单")

            Button {
                showCreatePlaylist = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 16, weight: .semibold))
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
            .accessibilityLabel("新建歌单")

            // Reserve trailing space for the fixed RootView PersonalCenterButton
            Color.clear.frame(width: 34, height: 34)
        }
        .frame(height: 44)
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    private var favoritesHeroSection: some View {
        Section {
            HStack(spacing: 12) {
                NavigationLink(value: LibraryRoute.favorites) {
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(
                                    LinearGradient(
                                        colors: [NaviTheme.warmCoral, NaviTheme.vermilion],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                                .frame(width: 56, height: 56)
                            Image(systemName: "heart.fill")
                                .font(.title2)
                                .foregroundStyle(.white)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("我喜欢的歌曲")
                                .font(.headline)
                                .foregroundStyle(.primary)
                            Text("\(favorites.songs.count) 首收藏歌曲")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !favorites.songs.isEmpty {
                    Button {
                        let queue = favorites.songs.map { client.makeNowPlayingSong(from: $0) }
                        player.load(queue: queue, startingAt: 0, source: .favorites)
                        playerPresentation.wrappedValue = true
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(NaviTheme.brandAccent, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("播放我喜欢的歌曲")
                }
            }
            .padding(.vertical, 3)
        }
    }

    private func load() async {
        let revision = UUID()
        requestRevision = revision
        isLoading = true
        errorMessage = nil
        defer { if requestRevision == revision { isLoading = false } }
        do {
            let loadedPlaylists = try await client.playlists()
            try Task.checkCancellation()
            guard requestRevision == revision else { return }
            playlists = loadedPlaylists
        } catch is CancellationError {
            return
        } catch {
            guard requestRevision == revision else { return }
            errorMessage = "加载失败：\(error.localizedDescription)"
        }
    }

    private func delete(_ playlist: SubsonicPlaylist) async {
        do {
            try await client.deletePlaylist(id: playlist.id)
            try Task.checkCancellation()
            loadRevision &+= 1
        } catch is CancellationError {
            return
        } catch {
            operationErrorMessage = "删除失败：\(error.localizedDescription)"
        }
    }
}

struct PlaylistDetailView: View {
    let playlist: SubsonicPlaylist
    let client: SubsonicClient

    @Environment(PlayerStore.self) private var player
    @Environment(FavoritesStore.self) private var favorites
    @Environment(\.playerPresentation) private var playerPresentation
    @Environment(\.bottomBarClearance) private var bottomBarClearance
    @Environment(\.colorScheme) private var colorScheme
    @State private var songs: [SubsonicSong] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var loadRevision = 0
    @State private var requestRevision = UUID()
    @State private var showSongPicker = false
    @State private var showAIInsight = false
    @State private var operationErrorMessage: String?
    @State private var updatingSongIndex: Int?
    @State private var isMutatingPlaylist = false
    @State private var editMode: EditMode = .inactive
    @State private var pendingSongRemoval: PendingPlaylistSongRemoval?
    @State private var pendingSortOption: PlaylistSongSortOption?
    @State private var playlistSongsToAdd: [SubsonicSong]?

    var body: some View {
        List {
            header
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 12, leading: 20, bottom: 16, trailing: 20))
                .listRowBackground(Color.clear)

            if isLoading && songs.isEmpty {
                HStack {
                    Spacer()
                    ProgressView("正在载入曲目…")
                    Spacer()
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            } else if let errorMessage, songs.isEmpty {
                ContentUnavailableView {
                    Label("无法载入歌单", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("重试") { loadRevision &+= 1 }
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            } else if songs.isEmpty {
                ContentUnavailableView(
                    "歌单为空",
                    systemImage: "music.note"
                )
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            } else {
                if let errorMessage {
                    LibraryRefreshNotice(message: errorMessage) { loadRevision &+= 1 }
                        .listRowBackground(Color.clear)
                }
                Section {
                    ForEach(songs.indices, id: \.self) { index in
                        let song = songs[index]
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
                            isFavoriteUpdating: favorites.isUpdating(
                                songID: song.id
                            ),
                            client: client,
                            enableTrailingSwipeActions: false,
                            onPlay: { play(at: index) },
                            onToggleFavorite: {
                                toggleFavorite(song)
                            }
                        )
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 20))
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                pendingSongRemoval = PendingPlaylistSongRemoval(
                                    index: index,
                                    song: song
                                )
                            } label: {
                                if updatingSongIndex == index {
                                    ProgressView()
                                        .tint(.white)
                                } else {
                                    Label("移除", systemImage: "minus.circle")
                                }
                            }
                            .disabled(isMutatingPlaylist || updatingSongIndex != nil)

                            Button {
                                playlistSongsToAdd = [song]
                                AnalyticsEventStore.shared.trackUI("swipe_add_to_playlist", screen: "playlist_detail")
                            } label: {
                                Label("加入歌单", systemImage: "text.badge.plus")
                            }
                            .tint(.indigo)
                        }
                    }
                    .onMove(perform: moveSongs)
                    .onDelete(perform: requestDeleteSongs)
                } header: {
                    HStack {
                        Text("\(songs.count) 首歌曲")
                        if isMutatingPlaylist {
                            Spacer()
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                } footer: {
                    if editMode == .active {
                        Text("拖动右侧手柄可调整曲目顺序，变更将自动同步到服务器。")
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(NaviTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
        .contentMargins(.bottom, bottomBarClearance + 16, for: .scrollContent)
        .environment(\.editMode, $editMode)
        .navigationTitle(playlist.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if editMode == .active {
                    Button("完成") {
                        withAnimation { editMode = .inactive }
                    }
                    .disabled(isMutatingPlaylist)
                } else {
                    Button {
                        showAIInsight = true
                    } label: {
                        Label("AI 歌单解读", systemImage: "sparkles")
                    }

                    Menu {
                        Button {
                            withAnimation { editMode = .active }
                        } label: {
                            Label("手动拖动排序", systemImage: "line.3.horizontal")
                        }
                        .disabled(songs.count < 2)

                        Section("重排并保存到服务器") {
                            Button {
                                pendingSortOption = .title
                            } label: {
                                Label("按标题重排", systemImage: "textformat")
                            }
                            .disabled(songs.count < 2)

                            Button {
                                pendingSortOption = .artist
                            } label: {
                                Label("按歌手重排", systemImage: "person")
                            }
                            .disabled(songs.count < 2)

                            Button {
                                pendingSortOption = .album
                            } label: {
                                Label("按专辑重排", systemImage: "square.stack")
                            }
                            .disabled(songs.count < 2)

                            Button {
                                pendingSortOption = .reverse
                            } label: {
                                Label("反转当前顺序", systemImage: "arrow.up.arrow.down")
                            }
                            .disabled(songs.count < 2)
                        }
                    } label: {
                        Label("编辑歌单顺序", systemImage: "arrow.up.arrow.down.circle")
                    }
                    .disabled(isLoading || isMutatingPlaylist || songs.count < 2)

                    Button {
                        showSongPicker = true
                    } label: {
                        Label("添加歌曲", systemImage: "plus")
                    }
                    .disabled(isLoading || isMutatingPlaylist)
                }
            }
        }
        .task(id: loadRevision) { await load() }
        .refreshable { await load() }
        .sheet(isPresented: $showAIInsight) {
            AIMusicInsightSheet(
                target: .playlist(
                    id: playlist.id,
                    name: playlist.name,
                    songCount: displayedSongCount,
                    sampleTracks: songs.map {
                        $0.artist.isEmpty ? $0.title : "\($0.title) - \($0.artist)"
                    }
                ),
                artworkURL: client.coverURL(
                    coverArt: playlist.coverArt,
                    size: 400
                ),
                accountKey: NaviLyricsStore.accountCacheKey(for: client),
                legacyAccountKey: NaviLyricsStore.legacyAccountCacheKey(for: client)
            )
        }
        .sheet(isPresented: $showSongPicker) {
            PlaylistSongPickerView(
                client: client,
                playlistID: playlist.id,
                existingSongIDs: Set(songs.map(\.id))
            ) {
                loadRevision &+= 1
            }
        }
        .sheet(
            isPresented: Binding(
                get: { playlistSongsToAdd != nil },
                set: { if !$0 { playlistSongsToAdd = nil } }
            )
        ) {
            if let toAdd = playlistSongsToAdd {
                PlaylistSelectionView(client: client, songs: toAdd)
            }
        }
        .alert(
            "从歌单移除歌曲？",
            isPresented: Binding(
                get: { pendingSongRemoval != nil },
                set: { isPresented in
                    if !isPresented { pendingSongRemoval = nil }
                }
            )
        ) {
            Button("移除", role: .destructive) {
                guard let removal = pendingSongRemoval else { return }
                pendingSongRemoval = nil
                Task { await removeSong(removal) }
            }
            Button("取消", role: .cancel) {
                pendingSongRemoval = nil
            }
        } message: {
            if let removal = pendingSongRemoval {
                Text("将从「\(playlist.name)」中移除「\(removal.song.title)」，不会删除服务器上的音频文件。")
            }
        }
        .alert(
            "重排并保存到服务器？",
            isPresented: Binding(
                get: { pendingSortOption != nil },
                set: { isPresented in
                    if !isPresented { pendingSortOption = nil }
                }
            )
        ) {
            Button("确认重排并保存") {
                guard let option = pendingSortOption else { return }
                pendingSortOption = nil
                applySort(option)
            }
            Button("取消", role: .cancel) {
                pendingSortOption = nil
            }
        } message: {
            if let option = pendingSortOption {
                Text("将「\(playlist.name)」中的曲目\(option.displayTitle)，并直接同步到音乐服务器。")
            }
        }
        .alert(
            "歌单操作失败",
            isPresented: Binding(
                get: { operationErrorMessage != nil },
                set: { isPresented in
                    if !isPresented { operationErrorMessage = nil }
                }
            )
        ) {
            Button("好", role: .cancel) {
                operationErrorMessage = nil
            }
        } message: {
            Text(operationErrorMessage ?? "请稍后重试。")
        }
    }

    private var header: some View {
        let accent = NaviTheme.accent(for: colorScheme)
        return VStack(spacing: 14) {
            LibraryArtwork(
                url: client.coverURL(
                    coverArt: playlist.coverArt,
                    size: 600
                ),
                size: 196
            )
            .shadow(color: .black.opacity(0.24), radius: 22, y: 12)

            VStack(spacing: 4) {
                Text(playlist.name)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                Text("\(displayedSongCount) 首歌曲")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                Button {
                    playAll()
                } label: {
                    Label("播放", systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(accent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(NaviTheme.subtlePillSurface(for: colorScheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(songs.isEmpty)

                Button {
                    shufflePlay()
                } label: {
                    Label("随机播放", systemImage: "shuffle")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(accent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(NaviTheme.subtlePillSurface(for: colorScheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(songs.isEmpty)
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
    }

    private func load() async {
        let revision = UUID()
        requestRevision = revision
        isLoading = true
        errorMessage = nil
        defer { if requestRevision == revision { isLoading = false } }
        do {
            let loadedSongs = try await client.songs(inPlaylist: playlist.id)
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

    private var displayedSongCount: Int {
        isLoading ? max(songs.count, playlist.songCount) : songs.count
    }

    private func removeSong(_ removal: PendingPlaylistSongRemoval) async {
        guard songs.indices.contains(removal.index),
              songs[removal.index].id == removal.song.id,
              updatingSongIndex == nil,
              !isMutatingPlaylist else {
            return
        }
        updatingSongIndex = removal.index
        isMutatingPlaylist = true
        defer {
            updatingSongIndex = nil
            isMutatingPlaylist = false
        }
        do {
            try await client.updatePlaylist(
                id: playlist.id,
                songIndicesToRemove: [removal.index]
            )
            try Task.checkCancellation()
            loadRevision &+= 1
        } catch is CancellationError {
            return
        } catch {
            operationErrorMessage = "移除失败：\(error.localizedDescription)"
        }
    }

    private func requestDeleteSongs(at offsets: IndexSet) {
        guard let index = offsets.first,
              songs.indices.contains(index),
              !isMutatingPlaylist else {
            return
        }
        pendingSongRemoval = PendingPlaylistSongRemoval(
            index: index,
            song: songs[index]
        )
    }

    private func moveSongs(from source: IndexSet, to destination: Int) {
        guard !isMutatingPlaylist else { return }
        var updated = songs
        updated.move(fromOffsets: source, toOffset: destination)
        commitReorder(to: updated)
    }

    private func applySort(_ kind: PlaylistSongSortOption) {
        guard !isMutatingPlaylist, songs.count >= 2 else { return }
        let updated: [SubsonicSong]
        switch kind {
        case .title:
            updated = songs.sorted {
                let cmp = $0.title.localizedStandardCompare($1.title)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return $0.artist.localizedStandardCompare($1.artist) == .orderedAscending
            }
        case .artist:
            updated = songs.sorted {
                let cmp = $0.artist.localizedStandardCompare($1.artist)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        case .album:
            updated = songs.sorted {
                let cmp = $0.album.localizedStandardCompare($1.album)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        case .reverse:
            updated = Array(songs.reversed())
        }
        commitReorder(to: updated)
    }

    private func commitReorder(to updatedSongs: [SubsonicSong]) {
        guard updatedSongs.map(\.id) != songs.map(\.id) else { return }
        let previousSongs = songs
        songs = updatedSongs
        isMutatingPlaylist = true
        Task {
            defer { isMutatingPlaylist = false }
            do {
                try await client.reorderPlaylist(
                    id: playlist.id,
                    name: playlist.name,
                    songIDs: updatedSongs.map(\.id)
                )
            } catch is CancellationError {
                songs = previousSongs
            } catch {
                songs = previousSongs
                operationErrorMessage = "排序保存失败：\(error.localizedDescription)"
            }
        }
    }

    private func play(at index: Int) {
        guard songs.indices.contains(index) else { return }
        player.load(queue: playbackQueue(from: songs), startingAt: index, source: .playlist)
        playerPresentation.wrappedValue = true
    }

    private func playAll() {
        guard !songs.isEmpty else { return }
        player.load(queue: playbackQueue(from: songs), startingAt: 0, source: .playlist)
        playerPresentation.wrappedValue = true
    }

    private func shufflePlay() {
        guard !songs.isEmpty else { return }
        player.load(queue: playbackQueue(from: songs), startingAt: 0, shuffle: true, source: .playlist)
        playerPresentation.wrappedValue = true
    }

    private func playbackQueue(
        from songs: [SubsonicSong]
    ) -> [NowPlayingSong] {
        songs.map { client.makeNowPlayingSong(from: $0) }
    }

    private func toggleFavorite(_ song: SubsonicSong) {
        Task {
            _ = await favorites.toggle(song: song, using: client)
        }
    }

    private func songMetadata(_ song: SubsonicSong) -> String {
        var values: [String] = []
        if !song.artist.isEmpty {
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
}

private struct PendingPlaylistSongRemoval: Identifiable {
    let id = UUID()
    let index: Int
    let song: SubsonicSong
}

private enum PlaylistSongSortOption {
    case title
    case artist
    case album
    case reverse

    var displayTitle: String {
        switch self {
        case .title: "按标题重排"
        case .artist: "按歌手重排"
        case .album: "按专辑重排"
        case .reverse: "反转当前顺序"
        }
    }
}

struct PlaylistEditorView: View {
    let client: SubsonicClient
    let playlist: SubsonicPlaylist?
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(
        client: SubsonicClient,
        playlist: SubsonicPlaylist? = nil,
        onSaved: @escaping () -> Void
    ) {
        self.client = client
        self.playlist = playlist
        self.onSaved = onSaved
        _name = State(initialValue: playlist?.name ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("播放列表名称", text: $name)
                        .textInputAutocapitalization(.sentences)
                } footer: {
                    Text("名称会同步保存到 Navidrome。")
                }
            }
            .navigationTitle(playlist == nil ? "新建播放列表" : "重命名")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await save() }
                    } label: {
                        if isSaving {
                            ProgressView()
                        } else {
                            Text("保存")
                        }
                    }
                    .disabled(trimmedName.isEmpty || isSaving)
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
                Button("好", role: .cancel) {
                    errorMessage = nil
                }
            } message: {
                Text(errorMessage ?? "请稍后重试。")
            }
        }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func save() async {
        guard !trimmedName.isEmpty, !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            if let playlist {
                try await client.updatePlaylist(
                    id: playlist.id,
                    name: trimmedName
                )
            } else {
                try await client.createPlaylist(name: trimmedName)
            }
            try Task.checkCancellation()
            onSaved()
            dismiss()
        } catch is CancellationError {
            return
        } catch {
            errorMessage = "保存失败：\(error.localizedDescription)"
        }
    }
}

struct PlaylistSongPickerView: View {
    let client: SubsonicClient
    let playlistID: String
    let existingSongIDs: Set<String>
    let onChanged: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var results = SubsonicSearchResults()
    @State private var isSearching = false
    @State private var errorMessage: String?
    @State private var addErrorMessage: String?
    @State private var activeQuery = ""
    @State private var searchRevision = 0
    @State private var searchLoadRevision = UUID()
    @State private var pageTask: Task<Void, Never>?
    @State private var addingSongIDs: Set<String> = []
    @State private var addedSongIDs: Set<String> = []

    var body: some View {
        NavigationStack {
            List {
                let songs = results.songs.filter {
                    !existingSongIDs.contains($0.id)
                        && !addedSongIDs.contains($0.id)
                }

                if isSearching && results.isEmpty {
                    HStack {
                        Spacer()
                        ProgressView("正在搜索…")
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                } else if let errorMessage, results.isEmpty {
                    ContentUnavailableView {
                        Label("搜索失败", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(errorMessage)
                    } actions: {
                        Button("重试") { searchRevision &+= 1 }
                    }
                    .listRowBackground(Color.clear)
                } else if normalizedQuery.isEmpty {
                    ContentUnavailableView(
                        "搜索歌曲",
                        systemImage: "magnifyingglass",
                        description: Text("搜索后选择歌曲加入此播放列表。")
                    )
                    .listRowBackground(Color.clear)
                } else if songs.isEmpty {
                    ContentUnavailableView.search(text: normalizedQuery)
                        .listRowBackground(Color.clear)
                } else {
                    Section("歌曲 · \(songs.count)") {
                        ForEach(songs) { song in
                            Button {
                                add(song)
                            } label: {
                                SongPickerRow(
                                    song: song,
                                    artworkURL: client.coverURL(
                                        coverArt: song.coverArt,
                                        size: 180
                                    ),
                                    isAdding: addingSongIDs.contains(song.id)
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(addingSongIDs.contains(song.id))
                        }
                    }
                }
                if let errorMessage, !results.isEmpty {
                    LibraryRefreshNotice(message: errorMessage) { searchRevision &+= 1 }
                }
                if results.hasMore {
                    Button(isSearching ? "正在载入…" : "载入更多歌曲") {
                        guard pageTask == nil, !isSearching else { return }
                        pageTask = Task { await search(loadMore: true) }
                    }
                    .frame(minHeight: 44)
                    .disabled(isSearching)
                }
            }
            .navigationTitle("添加歌曲")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "搜索歌曲、歌手或专辑"
            )
            .onSubmit(of: .search) { searchRevision &+= 1 }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task(id: searchRequest) { await search() }
            .onDisappear { pageTask?.cancel() }
            .alert(
                "添加失败",
                isPresented: Binding(
                    get: { addErrorMessage != nil },
                    set: { isPresented in
                        if !isPresented { addErrorMessage = nil }
                    }
                )
            ) {
                Button("好", role: .cancel) {
                    addErrorMessage = nil
                }
            } message: {
                Text(addErrorMessage ?? "请稍后重试。")
            }
        }
    }

    private var normalizedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var searchRequest: PlaylistSongSearchRequest {
        PlaylistSongSearchRequest(
            query: normalizedQuery,
            revision: searchRevision
        )
    }

    private func search(loadMore: Bool = false) async {
        guard !Task.isCancelled else { return }
        if !loadMore {
            pageTask?.cancel()
            pageTask = nil
        }
        let revision = UUID()
        searchLoadRevision = revision
        let query = normalizedQuery
        guard !query.isEmpty else {
            activeQuery = ""
            results = SubsonicSearchResults()
            errorMessage = nil
            isSearching = false
            return
        }

        if activeQuery != query { results = SubsonicSearchResults() }
        activeQuery = query
        isSearching = true
        errorMessage = nil
        defer {
            if searchLoadRevision == revision {
                isSearching = false
                if loadMore { pageTask = nil }
            }
        }
        do {
            if !loadMore { try await Task.sleep(for: .milliseconds(250)) }
            let loadedResults = try await client.search(
                query: query, after: loadMore ? results : nil, songsOnly: true
            )
            try Task.checkCancellation()
            guard searchLoadRevision == revision, normalizedQuery == query else { return }
            results = loadedResults
        } catch is CancellationError {
            return
        } catch {
            guard searchLoadRevision == revision, normalizedQuery == query else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func add(_ song: SubsonicSong) {
        guard !existingSongIDs.contains(song.id),
              !addedSongIDs.contains(song.id),
              addingSongIDs.insert(song.id).inserted else {
            return
        }
        Task {
            defer { addingSongIDs.remove(song.id) }
            do {
                try await client.updatePlaylist(
                    id: playlistID,
                    songIDsToAdd: [song.id]
                )
                try Task.checkCancellation()
                addedSongIDs.insert(song.id)
                onChanged()
            } catch is CancellationError {
                return
            } catch {
                addErrorMessage = "添加失败：\(error.localizedDescription)"
            }
        }
    }
}

private struct PlaylistSongSearchRequest: Hashable {
    let query: String
    let revision: Int
}

private struct SongPickerRow: View {
    let song: SubsonicSong
    let artworkURL: URL?
    let isAdding: Bool

    var body: some View {
        HStack(spacing: 12) {
            LibraryArtwork(url: artworkURL, size: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(song.title)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text([song.artist, song.album]
                    .filter { !$0.isEmpty }
                    .joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if isAdding {
                ProgressView()
            } else {
                Image(systemName: "plus.circle")
                    .foregroundStyle(.tint)
            }
        }
        .contentShape(.rect)
    }
}

struct PlaylistRow: View {
    let playlist: SubsonicPlaylist
    let artworkURL: URL?

    var body: some View {
        HStack(spacing: 12) {
            LibraryArtwork(url: artworkURL, size: 54)
            VStack(alignment: .leading, spacing: 3) {
                Text(playlist.name)
                    .font(.body)
                    .lineLimit(2)
                Text("\(playlist.songCount) 首歌曲")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("打开歌单")
    }
}
