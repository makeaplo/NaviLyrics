import SwiftUI

struct ArtistView: View {
    let client: SubsonicClient
    let artist: SubsonicArtist

    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(LibrarySongCatalogStore.self) private var catalog
    @Environment(\.bottomBarClearance) private var bottomBarClearance
    @State private var albums: [SubsonicAlbum] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var loadRevision = 0
    @State private var requestRevision = UUID()
    @State private var showAIInsight = false
    @State private var cachedInsight: AIMusicInsight?
    @State private var isAutoGeneratingInsight = false

    private var representativeArtworkURL: URL? {
        guard let coverArt = albums.compactMap(\.coverArt).first else { return nil }
        return client.coverURL(coverArt: coverArt, size: 400)
    }

    private var artistSongCount: Int {
        let account = session.activeLibraryIdentifier
        guard !account.isEmpty else { return 0 }
        let targetName = artist.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !targetName.isEmpty else { return 0 }
        let albumIDs = Set(albums.map(\.id))
        let songs = catalog.availableSongs(for: account)
        return songs.filter { song in
            let songArtist = song.artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if songArtist == targetName { return true }
            if !albumIDs.isEmpty,
               albums.contains(where: { $0.title.caseInsensitiveCompare(song.album) == .orderedSame }) {
                return RadioContext.artistTokens(song.artist).contains(targetName)
            }
            return false
        }.count
    }

    private var statsSubtitle: String {
        var parts: [String] = []
        let albumCount = albums.isEmpty ? artist.albumCount : albums.count
        if albumCount > 0 { parts.append("\(albumCount) 张专辑") }
        let songCount = artistSongCount
        if songCount > 0 { parts.append("\(songCount) 首曲目") }
        let years = albums.compactMap(\.year).filter { $0 > 0 }
        if let earliest = years.min(), let latest = years.max() {
            parts.append(earliest == latest ? "\(earliest)" : "\(earliest)–\(latest)")
        }
        return parts.joined(separator: " · ")
    }

    private var albumSummaries: [String] {
        albums.map { album in
            if let year = album.year, year > 0 {
                return "\(album.title) (\(year))"
            }
            return album.title
        }
    }

    private var insightTarget: AIMusicInsightTarget {
        .artist(
            id: artist.id,
            name: artist.name,
            albumCount: albums.isEmpty ? artist.albumCount : albums.count,
            songCount: artistSongCount,
            albumSummaries: albumSummaries
        )
    }

    var body: some View {
        List {
            header
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)

            if isLoading && albums.isEmpty {
                HStack {
                    Spacer()
                    ProgressView("正在载入专辑…")
                    Spacer()
                }
                .listRowBackground(Color.clear)
            } else if let errorMessage, albums.isEmpty {
                ContentUnavailableView {
                    Label("无法载入艺人", systemImage: "person.fill")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("重试") { loadRevision &+= 1 }
                }
                .listRowBackground(Color.clear)
            } else if albums.isEmpty {
                ContentUnavailableView(
                    "没有找到专辑",
                    systemImage: "square.stack"
                )
                .listRowBackground(Color.clear)
            } else {
                if let errorMessage {
                    LibraryRefreshNotice(message: errorMessage) { loadRevision &+= 1 }
                }
                Section("专辑 · \(albums.count)") {
                    ForEach(albums) { album in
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
                }
            }
        }
        .listStyle(.insetGrouped)
        .contentMargins(.bottom, bottomBarClearance + 16, for: .scrollContent)
        .navigationTitle(artist.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showAIInsight = true
                } label: {
                    Label("AI 艺人档案", systemImage: "sparkles")
                }
            }
        }
        .sheet(isPresented: $showAIInsight) {
            AIMusicInsightSheet(
                target: insightTarget,
                artworkURL: representativeArtworkURL,
                accountKey: NaviLyricsStore.accountCacheKey(for: client),
                legacyAccountKey: NaviLyricsStore.legacyAccountCacheKey(for: client),
                onInsightReady: { cachedInsight = $0 }
            )
        }
        .onAppear { reloadCachedInsight() }
        .task(id: loadRevision) { await load() }
        .task(id: "\(artist.id)-\(albums.count)-\(settings.aiAutoArtistInsight)") {
            await autoGenerateInsightIfNeeded()
        }
        .refreshable { await load() }
    }

    private var header: some View {
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                LibraryArtwork(url: representativeArtworkURL, size: 84)
                    .shadow(color: .black.opacity(0.12), radius: 10, y: 5)

                VStack(alignment: .leading, spacing: 5) {
                    Text(artist.name)
                        .font(.title3.bold())
                        .lineLimit(2)
                    if !statsSubtitle.isEmpty {
                        Text(statsSubtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }

            AIMusicInsightPreviewCard(
                title: "AI 艺人档案",
                emptyPrompt: "点击生成歌手简介、风格脉络与代表作导赏",
                unconfiguredPrompt: "前往个人中心配置 DeepSeek API Key 以解锁艺人简介",
                insight: cachedInsight,
                isAIConfigured: settings.aiConfiguration != nil,
                isLoading: isAutoGeneratingInsight
            ) {
                showAIInsight = true
            }
        }
        .padding(.vertical, 6)
    }

    private func reloadCachedInsight() {
        let accountKey = NaviLyricsStore.accountCacheKey(for: client)
        cachedInsight = AIMusicInsightCache.shared.load(
            accountKey: accountKey,
            legacyAccountKey: NaviLyricsStore.legacyAccountCacheKey(for: client),
            targetKey: insightTarget.cacheKey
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
              !albums.isEmpty,
              settings.aiAutoArtistInsight,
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

    private func load() async {
        let revision = UUID()
        requestRevision = revision
        isLoading = true
        errorMessage = nil
        defer { if requestRevision == revision { isLoading = false } }
        do {
            let loadedAlbums = try await client.albums(byArtist: artist.id)
            try Task.checkCancellation()
            guard requestRevision == revision else { return }
            albums = loadedAlbums
        } catch is CancellationError {
            return
        } catch {
            guard requestRevision == revision else { return }
            errorMessage = "加载失败：\(error.localizedDescription)"
        }
    }
}

struct ArtistLibraryView: View {
    let client: SubsonicClient

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var artists: [SubsonicArtist] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var loadRevision = 0
    @State private var requestRevision = UUID()

    private var groupedArtists: [ArtistGroup] {
        let grouped = Dictionary(
            grouping: artists.sorted {
                $0.name.localizedStandardCompare($1.name)
                    == .orderedAscending
            },
            by: sectionKey(for:)
        )
        return grouped.keys.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }.compactMap { key in
            guard let artists = grouped[key] else { return nil }
            return ArtistGroup(key: key, artists: artists)
        }
    }

    var body: some View {
        Group {
            if isLoading && artists.isEmpty {
                ProgressView("正在载入艺术家…")
            } else if let errorMessage, artists.isEmpty {
                ContentUnavailableView {
                    Label("无法载入艺术家", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("重试") { loadRevision &+= 1 }
                }
            } else if artists.isEmpty {
                ContentUnavailableView(
                    "没有找到艺术家",
                    systemImage: "person.2",
                    description: Text("音乐库中暂时没有可浏览的艺术家")
                )
            } else {
                VStack(spacing: 0) {
                    if let errorMessage {
                        LibraryRefreshNotice(message: errorMessage) { loadRevision &+= 1 }
                            .padding(.horizontal)
                    }
                    artistDirectory
                }
            }
        }
        .navigationTitle("全部艺术家")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: loadRevision) { await load() }
        .refreshable { await load() }
    }

    private var artistDirectory: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                letterPicker { key in
                    withAnimation(
                        reduceMotion ? nil : .easeInOut(duration: 0.2)
                    ) {
                        proxy.scrollTo(key, anchor: .top)
                    }
                }

                ScrollView {
                    LazyVStack(
                        alignment: .leading,
                        spacing: 0,
                        pinnedViews: [.sectionHeaders]
                    ) {
                        ForEach(groupedArtists) { group in
                            Section {
                                ForEach(group.artists) { artist in
                                    NavigationLink(value: artist) {
                                        ArtistRow(artist: artist)
                                            .padding(.horizontal, 16)
                                            .padding(.vertical, 7)
                                    }
                                    .buttonStyle(.plain)
                                }
                            } header: {
                                Text(group.key)
                                    .font(.headline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 8)
                                    .background(.regularMaterial)
                                    .id(group.id)
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    private func letterPicker(
        onSelect: @escaping (String) -> Void
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(groupedArtists) { group in
                    Button(group.key) {
                        onSelect(group.id)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tint)
                    .frame(minWidth: 30, minHeight: 30)
                    .background(.quaternary, in: Capsule())
                    .accessibilityLabel("跳转到\(group.key)")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(.bar)
    }

    private func load() async {
        let revision = UUID()
        requestRevision = revision
        isLoading = true
        errorMessage = nil
        defer { if requestRevision == revision { isLoading = false } }
        do {
            let loadedArtists = try await client.artists()
            try Task.checkCancellation()
            guard requestRevision == revision else { return }
            artists = loadedArtists
        } catch is CancellationError {
            return
        } catch {
            guard requestRevision == revision else { return }
            errorMessage = "加载失败：\(error.localizedDescription)"
        }
    }

    private func sectionKey(for artist: SubsonicArtist) -> String {
        guard let first = artist.name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .first else {
            return "#"
        }
        let key = String(first).uppercased()
        return key.rangeOfCharacter(from: .letters) == nil ? "#" : key
    }
}

private struct ArtistGroup: Identifiable {
    let key: String
    let artists: [SubsonicArtist]

    var id: String { key }
}
