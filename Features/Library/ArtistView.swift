import SwiftUI
import UIKit

nonisolated struct RankedArtistSong: Identifiable, Hashable, Sendable {
    let song: SubsonicSong
    let playCount: Int
    let isFavorite: Bool

    var id: String { song.id }
}

struct ArtistView: View {
    let client: SubsonicClient
    let artist: SubsonicArtist

    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(LibrarySongCatalogStore.self) private var catalog
    @Environment(PlayerStore.self) private var player
    @Environment(FavoritesStore.self) private var favorites
    @Environment(PlaybackBehaviorStore.self) private var behavior
    @Environment(ListeningHistoryStore.self) private var history
    @Environment(\.playerPresentation) private var playerPresentation
    @Environment(\.bottomBarClearance) private var bottomBarClearance
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var albums: [SubsonicAlbum] = []
    @State private var fallbackSongs: [SubsonicSong] = []
    @State private var artistInfo: SubsonicArtistInfo?
    @State private var portraitImage: UIImage?
    @State private var fallbackArtworkImage: UIImage?
    @State private var heroPalette: ArtworkPalette?
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var loadRevision = 0
    @State private var requestRevision = UUID()
    @State private var showAIInsight = false
    @State private var showAllAlbumsGrid = false
    @State private var showCompactNavTitle = false
    @State private var cachedInsight: AIMusicInsight?
    @State private var isAutoGeneratingInsight = false

    private var sortedAlbums: [SubsonicAlbum] {
        albums.sorted { lhs, rhs in
            switch (lhs.year, rhs.year) {
            case let (l?, r?) where l != r:
                return l > r
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
        }
    }

    private var representativeArtworkURL: URL? {
        guard let coverArt = sortedAlbums.compactMap(\.coverArt).first
            ?? albums.compactMap(\.coverArt).first else {
            return nil
        }
        return client.coverURL(coverArt: coverArt, size: 600)
    }

    private var artistSongs: [SubsonicSong] {
        let account = session.activeLibraryIdentifier
        if !account.isEmpty {
            let targetName = artist.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !targetName.isEmpty {
                let albumTitles = Set(albums.map { $0.title.lowercased() })
                let catalogMatches = catalog.availableSongs(for: account).filter { song in
                    let songArtist = song.artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if songArtist == targetName { return true }
                    if !albumTitles.isEmpty, albumTitles.contains(song.album.lowercased()) {
                        return RadioContext.artistTokens(song.artist).contains(targetName)
                    }
                    return false
                }
                if !catalogMatches.isEmpty {
                    return catalogMatches
                }
            }
        }
        return fallbackSongs
    }

    private var artistSongCount: Int {
        artistSongs.count
    }

    private var topSongs: [RankedArtistSong] {
        let behaviorByID = Dictionary(uniqueKeysWithValues: behavior.items.map { ($0.id, $0) })
        let historyByID = Dictionary(uniqueKeysWithValues: history.items.map { ($0.id, $0) })
        let favIDs = Set(favorites.songs.map(\.id))
        return Self.rankTopSongs(
            songs: artistSongs,
            behaviorByID: behaviorByID,
            historyByID: historyByID,
            favoriteIDs: favIDs,
            limit: 5
        )
    }

    nonisolated static func rankTopSongs(
        songs: [SubsonicSong],
        behaviorByID: [String: PlaybackBehaviorSummary],
        historyByID: [String: ListeningHistoryItem],
        favoriteIDs: Set<String>,
        limit: Int = 5
    ) -> [RankedArtistSong] {
        guard !songs.isEmpty, limit > 0 else { return [] }
        var seen = Set<String>()
        let unique = songs.filter { seen.insert($0.id).inserted }
        let scored = unique.map { song -> (ranked: RankedArtistSong, score: Double) in
            let beh = behaviorByID[song.id]
            let hist = historyByID[song.id]
            let plays = max(beh?.playCount ?? 0, hist?.playCount ?? 0)
            let completions = beh?.completionCount ?? 0
            let isFav = favoriteIDs.contains(song.id) || song.isStarred
            let score = Double(plays) * 3.0
                + Double(completions) * 4.0
                + (isFav ? 8.0 : 0.0)
                + Double(song.year ?? 0) * 0.0001
            return (
                RankedArtistSong(song: song, playCount: plays, isFavorite: isFav),
                score
            )
        }
        .sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.ranked.song.title.localizedStandardCompare(rhs.ranked.song.title) == .orderedAscending
        }
        return Array(scored.prefix(limit).map(\.ranked))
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
        sortedAlbums.map { album in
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

    private var accent: Color {
        NaviTheme.accent(for: colorScheme)
    }

    private var heroWashColor: Color {
        let isDark = colorScheme == .dark
        let palette = heroPalette ?? ArtworkColorExtractor.fallback(seed: artist.name)
        let blended = ArtworkRGB.blend(palette.topLeading, palette.topTrailing)
        return blended.adjusted(forDarkMode: isDark, boost: isDark ? 0.85 : 0.72)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                posterHero

                if isLoading && albums.isEmpty {
                    HStack {
                        Spacer()
                        ProgressView("正在载入专辑…")
                            .padding(.vertical, 48)
                        Spacer()
                    }
                } else if let errorMessage, albums.isEmpty {
                    ContentUnavailableView {
                        Label("无法载入艺人", systemImage: "person.fill")
                    } description: {
                        Text(errorMessage)
                    } actions: {
                        Button("重试") { loadRevision &+= 1 }
                    }
                    .padding(.vertical, 32)
                } else if albums.isEmpty {
                    ContentUnavailableView(
                        "没有找到专辑",
                        systemImage: "square.stack"
                    )
                    .padding(.vertical, 32)
                } else {
                    if let errorMessage {
                        LibraryRefreshNotice(message: errorMessage) { loadRevision &+= 1 }
                            .padding(.horizontal, 20)
                            .padding(.top, 12)
                    }

                    if !topSongs.isEmpty {
                        topSongsSection
                    }

                    albumsSection

                    aboutArtistSection
                }
            }
        }
        .ignoresSafeArea(edges: .top)
        .scrollIndicators(.hidden)
        .background(NaviTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
        .contentMargins(.bottom, bottomBarClearance + 24, for: .scrollContent)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y > 230
        } action: { _, shouldShow in
            if showCompactNavTitle != shouldShow {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    showCompactNavTitle = shouldShow
                }
            }
        }
        .navigationTitle(showCompactNavTitle ? artist.name : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(showCompactNavTitle ? .visible : .hidden, for: .navigationBar)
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
                artworkURL: artistInfo?.preferredPortraitURL ?? representativeArtworkURL,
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

    // MARK: - M2 Stretchy Poster Hero

    private var posterHero: some View {
        let baseHeight: CGFloat = 356
        return GeometryReader { geo in
            let minY = geo.frame(in: .global).minY
            let pullStretch = max(minY, 0)
            let heroHeight = baseHeight + pullStretch

            ZStack(alignment: .bottom) {
                heroArtworkBackdrop(width: geo.size.width, height: heroHeight)

                // Seamless scrim bleeding into the canvas background
                LinearGradient(
                    stops: [
                        .init(color: Color.black.opacity(0.32), location: 0.0),
                        .init(color: Color.black.opacity(0.05), location: 0.34),
                        .init(color: NaviTheme.canvasBackground(for: colorScheme).opacity(0.72), location: 0.78),
                        .init(color: NaviTheme.canvasBackground(for: colorScheme), location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )

                HStack(alignment: .bottom, spacing: 14) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(artist.name)
                            .font(.system(size: 32, weight: .bold))
                            .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                            .lineLimit(2)
                            .minimumScaleFactor(0.78)
                            .shadow(
                                color: colorScheme == .dark ? .black.opacity(0.35) : .clear,
                                radius: 8,
                                y: 2
                            )

                        if !statsSubtitle.isEmpty {
                            Text(statsSubtitle)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(NaviTheme.primaryInk(for: colorScheme).opacity(0.70))
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 8)

                    Button {
                        playArtistTopSongs(shuffle: false)
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.system(size: 19, weight: .bold))
                            .foregroundStyle(.white)
                            .offset(x: 1.5)
                            .frame(width: 48, height: 48)
                            .background(accent, in: Circle())
                            .shadow(color: accent.opacity(0.40), radius: 14, y: 6)
                    }
                    .buttonStyle(.plain)
                    .disabled(artistSongs.isEmpty)
                    .opacity(artistSongs.isEmpty ? 0.45 : 1)
                    .accessibilityLabel("播放\(artist.name)热门曲目")
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 18)
            }
            .frame(width: geo.size.width, height: heroHeight)
            .offset(y: minY > 0 ? -minY : 0)
        }
        .frame(height: baseHeight)
    }

    @ViewBuilder
    private func heroArtworkBackdrop(width: CGFloat, height: CGFloat) -> some View {
        if let portraitImage {
            Image(uiImage: portraitImage)
                .resizable()
                .scaledToFill()
                .frame(width: width, height: height, alignment: .top)
                .clipped()
        } else if let fallbackArtworkImage {
            ZStack {
                Image(uiImage: fallbackArtworkImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .blur(radius: 34)
                    .scaleEffect(1.18)
                    .opacity(colorScheme == .dark ? 0.72 : 0.48)
                    .clipped()

                // Framed circular artist portrait emblem using representative album cover
                Image(uiImage: fallbackArtworkImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 148, height: 148)
                    .clipShape(Circle())
                    .overlay(
                        Circle()
                            .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.22 : 0.55), lineWidth: 1)
                    )
                    .shadow(color: heroWashColor.opacity(0.55), radius: 24, y: 10)
                    .offset(y: -18)
            }
            .frame(width: width, height: height)
            .clipped()
        } else {
            LinearGradient(
                colors: [
                    heroWashColor.opacity(colorScheme == .dark ? 0.82 : 0.56),
                    heroWashColor.opacity(colorScheme == .dark ? 0.28 : 0.16),
                    NaviTheme.canvasBackground(for: colorScheme),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .frame(width: width, height: height)
        }
    }

    // MARK: - Top 5 Most Played Songs

    private var topSongsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("最常听的 TA 的歌")
                    .font(.title3.bold())
                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                Spacer()
                if artistSongs.count > 1 {
                    Button {
                        playArtistTopSongs(shuffle: true)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "shuffle")
                                .font(.caption2.weight(.bold))
                            Text("随机播放")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(accent)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)

            VStack(spacing: 0) {
                ForEach(Array(topSongs.enumerated()), id: \.element.id) { index, entry in
                    let isPlayingSong = player.currentSong?.id == entry.song.id
                    Button {
                        playTopSong(at: index)
                    } label: {
                        HStack(spacing: 12) {
                            LibraryArtwork(
                                url: client.coverURL(coverArt: entry.song.coverArt, size: 160),
                                size: 46
                            )
                            .shadow(color: .black.opacity(colorScheme == .dark ? 0.28 : 0.10), radius: 6, y: 2)

                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.song.title)
                                    .font(.subheadline.weight(isPlayingSong ? .semibold : .medium))
                                    .foregroundStyle(isPlayingSong ? accent : NaviTheme.primaryInk(for: colorScheme))
                                    .lineLimit(1)

                                Text(entry.song.album.isEmpty ? artist.name : entry.song.album)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 8)

                            if isPlayingSong {
                                Image(systemName: "waveform")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(accent)
                            } else if entry.playCount > 0 {
                                Text("播放 \(entry.playCount) 次")
                                    .font(.caption2.weight(.medium).monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            } else if entry.isFavorite {
                                Image(systemName: "heart.fill")
                                    .font(.caption2)
                                    .foregroundStyle(accent.opacity(0.85))
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 9)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .modifier(
                        SongQuickActionsModifier(
                            song: entry.song,
                            client: client,
                            isFavorite: favorites.isFavorite(
                                songID: entry.song.id,
                                fallback: entry.song.isStarred
                            ),
                            enableTrailingSwipeActions: false
                        )
                    )

                    if index < topSongs.count - 1 {
                        Divider()
                            .overlay(NaviTheme.hairlineBorder(for: colorScheme))
                            .padding(.leading, 78)
                    }
                }
            }
        }
    }

    // MARK: - Horizontal Album Gallery (with optional Grid Expand)

    private var albumsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("专辑")
                    .font(.title3.bold())
                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))

                Text("\(sortedAlbums.count)")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)

                Spacer()

                if sortedAlbums.count > 4 {
                    Button {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) {
                            showAllAlbumsGrid.toggle()
                        }
                    } label: {
                        Text(showAllAlbumsGrid ? "横向画廊" : "展开全部")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(accent)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 24)

            if showAllAlbumsGrid {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 152), spacing: 14)],
                    spacing: 18
                ) {
                    ForEach(sortedAlbums) { album in
                        artistAlbumTile(album, coverSize: 158)
                    }
                }
                .padding(.horizontal, 20)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(sortedAlbums) { album in
                            artistAlbumTile(album, coverSize: 152)
                                .frame(width: 152)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func artistAlbumTile(_ album: SubsonicAlbum, coverSize: CGFloat) -> some View {
        NavigationLink(value: album) {
            VStack(alignment: .leading, spacing: 7) {
                LibraryArtwork(
                    url: client.coverURL(coverArt: album.coverArt, size: 420),
                    size: coverSize
                )
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.30 : 0.12), radius: 10, y: 5)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(NaviTheme.hairlineBorder(for: colorScheme), lineWidth: 0.5)
                )

                Text(album.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if let year = album.year, year > 0 {
                    Text(String(year))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .modifier(AlbumQuickActionsModifier(album: album, client: client))
    }

    // MARK: - Editorial About Artist Section

    private var aboutArtistSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("关于艺人")
                    .font(.title3.bold())
                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                Spacer()
                Button {
                    showAIInsight = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles")
                            .font(.caption2.weight(.semibold))
                        Text(cachedInsight != nil ? "完整档案" : "AI 档案")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(accent)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.top, 26)

            Button {
                showAIInsight = true
            } label: {
                VStack(alignment: .leading, spacing: 10) {
                    if let insight = cachedInsight {
                        if !insight.listeningMood.isEmpty {
                            Text(insight.listeningMood)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(accent)
                        }
                        Text(insight.objectiveNotes.isEmpty ? insight.subjectiveNotes : insight.objectiveNotes)
                            .font(.subheadline)
                            .foregroundStyle(NaviTheme.primaryInk(for: colorScheme).opacity(0.84))
                            .lineSpacing(4)
                            .lineLimit(5)
                            .multilineTextAlignment(.leading)

                        if !insight.tags.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(insight.tags.prefix(5), id: \.self) { tag in
                                        Text(tag)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 9)
                                            .padding(.vertical, 4)
                                            .background(
                                                NaviTheme.subtlePillSurface(for: colorScheme),
                                                in: Capsule()
                                            )
                                    }
                                }
                            }
                        }
                    } else if isAutoGeneratingInsight {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在整理 \(artist.name) 的音乐档案…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else if let bio = artistInfo?.biography, !bio.isEmpty {
                        Text(bio)
                            .font(.subheadline)
                            .foregroundStyle(NaviTheme.primaryInk(for: colorScheme).opacity(0.82))
                            .lineSpacing(4)
                            .lineLimit(5)
                            .multilineTextAlignment(.leading)

                        if settings.aiConfiguration != nil {
                            Label("点击生成 AI 深度赏析", systemImage: "sparkles")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(accent)
                        }
                    } else {
                        HStack(spacing: 8) {
                            Image(systemName: "sparkles")
                                .foregroundStyle(accent)
                            Text(
                                settings.aiConfiguration != nil
                                    ? "点击生成歌手简介、风格脉络与代表作导赏"
                                    : "前往个人中心开启 AI 助手即可查看艺人档案"
                            )
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(
                    NaviTheme.cardSurface(for: colorScheme),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(NaviTheme.hairlineBorder(for: colorScheme), lineWidth: 0.6)
                )
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
        }
    }

    // MARK: - Playback Helpers

    private func playArtistTopSongs(shuffle: Bool) {
        let queueSongs = orderedArtistPlaybackSongs()
        guard !queueSongs.isEmpty else { return }
        let items = queueSongs.map { client.makeNowPlayingSong(from: $0) }
        player.load(queue: items, startingAt: 0, shuffle: shuffle, source: .artist)
        playerPresentation.wrappedValue = true
    }

    private func playTopSong(at index: Int) {
        let queueSongs = orderedArtistPlaybackSongs()
        guard queueSongs.indices.contains(index) else { return }
        let items = queueSongs.map { client.makeNowPlayingSong(from: $0) }
        player.load(queue: items, startingAt: index, source: .artist)
        playerPresentation.wrappedValue = true
    }

    private func orderedArtistPlaybackSongs() -> [SubsonicSong] {
        let top = topSongs.map(\.song)
        let topIDs = Set(top.map(\.id))
        let rest = artistSongs.filter { !topIDs.contains($0.id) }
        return top + rest
    }

    // MARK: - Data Loading & Insight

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

        async let albumsFetch = client.albums(byArtist: artist.id)
        async let infoFetch: SubsonicArtistInfo? = try? client.artistInfo(id: artist.id)

        do {
            let loadedAlbums = try await albumsFetch
            let loadedInfo = await infoFetch
            try Task.checkCancellation()
            guard requestRevision == revision else { return }
            albums = loadedAlbums
            artistInfo = loadedInfo

            await loadHeroVisuals(info: loadedInfo, revision: revision)
            if artistSongs.isEmpty, !sortedAlbums.isEmpty {
                await loadFallbackSongsFromAlbums(revision: revision)
            }
        } catch is CancellationError {
            return
        } catch {
            guard requestRevision == revision else { return }
            errorMessage = "加载失败：\(error.localizedDescription)"
        }
    }

    private func loadHeroVisuals(info: SubsonicArtistInfo?, revision: UUID) async {
        if let portraitURL = info?.preferredPortraitURL,
           let img = await ArtworkImageRepository.shared.image(for: portraitURL),
           !Task.isCancelled,
           requestRevision == revision {
            portraitImage = img
            if let extracted = await ArtworkColorExtractor.extract(from: img),
               requestRevision == revision {
                heroPalette = extracted
            }
            return
        }
        guard let fallbackURL = representativeArtworkURL,
              fallbackURL.scheme != "navi-demo",
              let img = await ArtworkImageRepository.shared.image(for: fallbackURL),
              !Task.isCancelled,
              requestRevision == revision else {
            return
        }
        fallbackArtworkImage = img
        if let cached = ArtworkPaletteCache.shared.palette(for: fallbackURL) {
            heroPalette = cached
        } else if let extracted = await ArtworkColorExtractor.extract(from: img),
                  requestRevision == revision {
            ArtworkPaletteCache.shared.store(extracted, for: fallbackURL)
            heroPalette = extracted
        }
    }

    private func loadFallbackSongsFromAlbums(revision: UUID) async {
        var collected: [SubsonicSong] = []
        for album in sortedAlbums.prefix(3) {
            guard !Task.isCancelled, requestRevision == revision else { return }
            if let albumSongs = try? await client.songs(inAlbum: album.id) {
                collected.append(contentsOf: albumSongs)
            }
        }
        guard !Task.isCancelled, requestRevision == revision else { return }
        fallbackSongs = collected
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
