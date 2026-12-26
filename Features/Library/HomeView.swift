import SwiftUI

/// Borderless Apple Music-inspired editorial Home tab:
/// 1. Heartbeat Radio Hero + lightweight utility pills (Weekly Recap, AI Mood Playlist)
/// 2. "为你推荐" (For You — circadian subtitle, 3-row × 2-page snapping quick picks + Refresh)
/// 3. "最常循环" (Recency-weighted Heavy Rotation, playCount >= 2, large artwork carousel)
/// 4. "最近播放" (Strict chronological recent plays with unmistakable relative timestamps)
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
    @Environment(\.scenePhase) private var scenePhase

    @State private var showRecap = false
    @State private var showAIMoodPlaylist = false
    @State private var showQueueSheet = false
    @State private var playlistSongsToAdd: [SubsonicSong]?
    @State private var recommendations: [PersonalizedRecommendation] = []
    @State private var recommendationAccount = ""
    @State private var shelfID = UUID()
    @State private var visibleImpressions = Set<String>()
    @State private var dailyReunionPicks: [AppleReunionPick] = []
    @State private var visibleReunionImpressions = Set<String>()
    @State private var visibleReunionRowIDs = Set<String>()
    @State private var reunionRowDwellTasks: [String: Task<Void, Never>] = [:]
    @State private var isLoadingRecommendations = false
    private var reunionStore: AppleReunionStore { AppleReunionStore.shared }
    @State private var recommendationErrorMessage: String?
    @State private var recommendationReloadRevision = 0
    @State private var handledReloadRevision = 0
    @State private var recommendationRefreshSalt: UInt64 = 0
    @State private var recommendationEngine = PersonalizedRecommendationEngine.forYouVersion
    @State private var loadRevision = UUID()
    @State private var isStartingShuffle = false
    @State private var quickShuffleError: String?
    @State private var headerFeatherProgress: Double = 0
    @State private var viewportWidth: CGFloat = 393

    private var accent: Color {
        NaviTheme.accent(for: colorScheme)
    }

    private var primaryInk: Color {
        NaviTheme.primaryInk(for: colorScheme)
    }

    private var forYouPageWidth: CGFloat {
        min(max(268, viewportWidth - 54), 380)
    }

    var body: some View {
        Group {
            if let client = session.client {
                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        if let error = session.libraryErrorMessage {
                            LibraryRefreshNotice(message: error) {
                                Task { await session.refreshLibrary() }
                            }
                            .padding(.horizontal, 20)
                        }

                        heroSection(client: client)

                        forYouSection(client: client)

                        heavyRotationSection(client: client)

                        recentPlaysSection(client: client)
                    }
                    .padding(.top, 8)
                }
                .scrollIndicators(.hidden)
                .background(NaviTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
                .contentMargins(.bottom, bottomBarClearance + 24, for: .scrollContent)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { newWidth in
                    if newWidth > 0, abs(viewportWidth - newWidth) > 0.5 {
                        viewportWidth = newWidth
                    }
                }
                .trackTopHeaderFeather($headerFeatherProgress)
                .safeAreaInset(edge: .top, spacing: 0) {
                    homeHeaderBar
                        .background(TopHeaderFeatherBackground(visibility: headerFeatherProgress))
                }
                .task(id: recommendationRequest) {
                    await loadRecommendations(using: client)
                }
                .task(id: reunionRefreshKey) {
                    await refreshDailyReunionPicks(using: client)
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        syncAllVisibleReunionRowDwells()
                    } else {
                        cancelAllReunionRowDwells()
                    }
                }
                .onDisappear {
                    visibleReunionRowIDs.removeAll()
                    cancelAllReunionRowDwells()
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
                    await refreshDailyReunionPicks(using: client)
                }
            } else {
                ProgressView("正在连接音乐库…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(NaviTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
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

    // MARK: - Top Greeting Header

    private var homeHeaderBar: some View {
        HStack(alignment: .center, spacing: 10) {
            Text(NaviTheme.greeting())
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(primaryInk)
            Spacer()
            // Reserve trailing space for the fixed RootView PersonalCenterButton
            Color.clear.frame(width: 34, height: 34)
        }
        .frame(height: 44)
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    // MARK: - Block 1: Heartbeat Hero + Lightweight Utility Pills

    private func heroSection(client: SubsonicClient) -> some View {
        let recap = weeklyRecapPreview
        return VStack(spacing: 10) {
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
                    AnalyticsEventStore.shared.trackUI("open_recap", screen: "home")
                    showRecap = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chart.bar.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(accent)
                        if recap.totalSessions > 0 {
                            Text("本周 · \(recap.compactListeningTime)")
                                .font(.footnote.weight(.semibold).monospacedDigit())
                                .foregroundStyle(primaryInk)
                                .lineLimit(1)
                                .minimumScaleFactor(0.84)
                        } else {
                            Text("本周回顾")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(primaryInk)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(
                        NaviTheme.subtlePillSurface(for: colorScheme),
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    showAIMoodPlaylist = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(accent)
                        Text("AI 氛围歌单")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(primaryInk)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(
                        NaviTheme.subtlePillSurface(for: colorScheme),
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(session.albums.isEmpty)
                .opacity(session.albums.isEmpty ? 0.5 : 1)
            }
        }
        .padding(.horizontal, 20)
    }

    private var weeklyRecapPreview: ListeningRecapReport {
        ListeningRecapEngine.buildRecap(
            period: .weekly,
            sessions: AnalyticsEventStore.shared.archivedListeningSessions,
            fallbackHistory: history.items
        )
    }

    // MARK: - Block 2: For You ("为你推荐")

    @ViewBuilder
    private func forYouSection(client: SubsonicClient) -> some View {
        let displayedPicks = Array(visibleRecommendations.prefix(6))
        let reunionPicks = settings.appleReunionEnabled && !session.isDemoMode ? dailyReunionPicks : []
        if !displayedPicks.isEmpty || !reunionPicks.isEmpty || isLoadingRecommendations || recommendationErrorMessage != nil {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("为你推荐")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(primaryInk)

                    Text("· \(ListeningTimeSlot.current().homeRecommendationsTitle)")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    if !displayedPicks.isEmpty || isLoadingRecommendations {
                        Button {
                            recommendationRefreshSalt &+= 1
                            recommendationReloadRevision &+= 1
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.trianglehead.2.clockwise")
                                    .font(.system(size: 11, weight: .semibold))
                                Text("换一组")
                                    .font(.subheadline.weight(.medium))
                            }
                            .foregroundStyle(accent)
                        }
                        .buttonStyle(.plain)
                        .disabled(isLoadingRecommendations)
                        .opacity(isLoadingRecommendations ? 0.45 : 1)
                    }
                }
                .padding(.horizontal, 20)

                if isLoadingRecommendations && displayedPicks.isEmpty && reunionPicks.isEmpty {
                    HStack {
                        Spacer()
                        ProgressView("正在挑选此刻合拍的歌…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .frame(height: 112)
                } else if let recommendationErrorMessage, displayedPicks.isEmpty && reunionPicks.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "wifi.exclamationmark")
                            .foregroundStyle(.orange)
                        Text(recommendationErrorMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer(minLength: 8)
                        Button("重试") { recommendationReloadRevision &+= 1 }
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(accent)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(
                        NaviTheme.subtlePillSurface(for: colorScheme),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .padding(.horizontal, 20)
                } else if !reunionPicks.isEmpty {
                    let pageOne = Array(displayedPicks.prefix(3))
                    if pageOne.isEmpty {
                        reunionPageContent(reunionPicks, client: client)
                            .padding(.horizontal, 20)
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(alignment: .top, spacing: 14) {
                                VStack(alignment: .leading, spacing: 0) {
                                    Text("此刻合拍")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.bottom, 4)
                                    ForEach(Array(pageOne.enumerated()), id: \.element.id) { rowIndex, rec in
                                        recommendationRow(rec, index: rowIndex, client: client)
                                        if rowIndex < pageOne.count - 1 {
                                            rowDivider(leadingInset: 62)
                                        }
                                    }
                                }
                                .frame(width: forYouPageWidth, alignment: .leading)

                                reunionPageContent(reunionPicks, client: client)
                                    .frame(width: forYouPageWidth, alignment: .leading)
                            }
                            .padding(.horizontal, 20)
                            .scrollTargetLayout()
                        }
                        .scrollTargetBehavior(.viewAligned)
                    }
                } else {
                    let pages = recommendationPages(from: displayedPicks)
                    if pages.count == 1, let singlePage = pages.first {
                        VStack(spacing: 0) {
                            ForEach(Array(singlePage.enumerated()), id: \.element.id) { rowIndex, rec in
                                recommendationRow(rec, index: rowIndex, client: client)
                                if rowIndex < singlePage.count - 1 {
                                    rowDivider(leadingInset: 62)
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(alignment: .top, spacing: 14) {
                                ForEach(Array(pages.enumerated()), id: \.offset) { pageIndex, page in
                                    VStack(spacing: 0) {
                                        ForEach(Array(page.enumerated()), id: \.element.id) { rowIndex, rec in
                                            let globalIndex = pageIndex * 3 + rowIndex
                                            recommendationRow(rec, index: globalIndex, client: client)
                                            if rowIndex < page.count - 1 {
                                                rowDivider(leadingInset: 62)
                                            }
                                        }
                                    }
                                    .frame(width: forYouPageWidth, alignment: .leading)
                                }
                            }
                            .padding(.horizontal, 20)
                            .scrollTargetLayout()
                        }
                        .scrollTargetBehavior(.viewAligned)
                    }
                }
            }
        } else if !session.albums.isEmpty {
            // Cold-start fallback for brand-new installs with zero history/favorites yet
            let discoveryAlbums = Array(session.albums.prefix(12).suffix(6))
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("为你推荐")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(primaryInk)
                    Text("· 先挑一张听听")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 20)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(discoveryAlbums) { album in
                            NavigationLink(value: album) {
                                VStack(alignment: .leading, spacing: 6) {
                                    LibraryArtwork(
                                        url: client.coverURL(coverArt: album.coverArt, size: 320),
                                        size: 136
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 136 * 0.13)
                                            .strokeBorder(NaviTheme.hairlineBorder(for: colorScheme), lineWidth: 0.5)
                                    )
                                    .shadow(
                                        color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.14),
                                        radius: 10,
                                        y: 5
                                    )

                                    Text(album.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(primaryInk)
                                        .lineLimit(1)

                                    Text(album.artist.isEmpty ? "未知音乐人" : album.artist)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .frame(width: 136, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 4)
                }
                .scrollClipDisabled()
            }
        }
    }

    private func recommendationPages(
        from picks: [PersonalizedRecommendation]
    ) -> [[PersonalizedRecommendation]] {
        stride(from: 0, to: picks.count, by: 3).map { start in
            Array(picks[start..<min(start + 3, picks.count)])
        }
    }

    private func recommendationRow(
        _ recommendation: PersonalizedRecommendation,
        index: Int,
        client: SubsonicClient
    ) -> some View {
        let artistName = recommendation.song.artist.isEmpty ? "未知音乐人" : recommendation.song.artist
        let reasonTag = recommendation.reason.shortTag

        return HStack(spacing: 4) {
            Button {
                let snapshot = visibleRecommendations
                guard let selected = snapshot.firstIndex(where: { $0.id == recommendation.id }) else { return }
                trackRecommendation("recommendation_click", songID: recommendation.id, index: selected)
                let queue = snapshot.map { client.makeNowPlayingSong(from: $0.song) }
                player.load(
                    queue: queue,
                    startingAt: selected,
                    source: .homeRecommend,
                    recommendationEngine: recommendationEngine,
                    shelfID: shelfID.uuidString
                )
                playerPresentation.wrappedValue = true
            } label: {
                HStack(spacing: 12) {
                    LibraryArtwork(
                        url: client.coverURL(coverArt: recommendation.song.coverArt, size: 200),
                        size: 50
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 50 * 0.13)
                            .strokeBorder(NaviTheme.hairlineBorder(for: colorScheme), lineWidth: 0.5)
                    )

                    VStack(alignment: .leading, spacing: 3) {
                        Text(recommendation.song.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(primaryInk)
                            .lineLimit(1)

                        HStack(spacing: 4) {
                            Text(artistName)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if !reasonTag.isEmpty {
                                Text("·")
                                    .foregroundStyle(.tertiary)
                                Text(reasonTag)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .layoutPriority(1)
                            }
                        }
                        .font(.caption)
                    }

                    Spacer(minLength: 4)
                }
                .padding(.vertical, 8)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            Menu {
                recommendationMenuItems(recommendation, index: index, client: client)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary.opacity(0.75))
                    .frame(width: 30, height: 36)
                    .contentShape(.rect)
            }
            .accessibilityLabel("更多操作")
        }
        .onAppear {
            if visibleImpressions.insert(recommendation.id).inserted {
                trackRecommendation("recommendation_impression", songID: recommendation.id, index: index)
            }
        }
        .contextMenu {
            recommendationMenuItems(recommendation, index: index, client: client)
        }
    }

    @ViewBuilder
    private func recommendationMenuItems(
        _ recommendation: PersonalizedRecommendation,
        index: Int,
        client: SubsonicClient
    ) -> some View {
        Button {
            player.enqueue(
                [client.makeNowPlayingSong(from: recommendation.song)],
                afterCurrent: true,
                source: .homeRecommend,
                recommendationEngine: recommendationEngine,
                rank: index + 1
            )
        } label: {
            Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        Button {
            playlistSongsToAdd = [recommendation.song]
        } label: {
            Label("加入歌单", systemImage: "text.badge.plus")
        }
        Divider()
        Button {
            behavior.setSnoozed(true, songID: recommendation.id)
            player.removeAutomaticUpcoming(songID: recommendation.id)
            trackRecommendation("recommendation_snooze", songID: recommendation.id, index: index)
        } label: {
            Label("30 天内不推荐这首歌", systemImage: "moon.zzz")
        }
    }

    private func reunionPageContent(
        _ picks: [AppleReunionPick],
        client: SubsonicClient
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            reunionPageEyebrow
                .padding(.bottom, 4)
            ForEach(Array(picks.enumerated()), id: \.element.id) { rowIndex, pick in
                reunionRow(pick, index: rowIndex, client: client)
                if rowIndex < picks.count - 1 {
                    rowDivider(leadingInset: 62)
                }
            }
        }
    }

    private func cancelAllReunionRowDwells() {
        for task in reunionRowDwellTasks.values {
            task.cancel()
        }
        reunionRowDwellTasks.removeAll()
    }

    private func syncAllVisibleReunionRowDwells() {
        let activeIDs = Set(dailyReunionPicks.map(\.id))
        visibleReunionRowIDs.formIntersection(activeIDs)
        for id in Array(reunionRowDwellTasks.keys) where !visibleReunionRowIDs.contains(id) {
            reunionRowDwellTasks[id]?.cancel()
            reunionRowDwellTasks.removeValue(forKey: id)
        }
        for (index, pick) in dailyReunionPicks.enumerated() where visibleReunionRowIDs.contains(pick.id) {
            scheduleReunionRowDwell(for: pick, index: index)
        }
    }

    private func handleReunionRowVisibilityChange(
        _ visible: Bool,
        for pick: AppleReunionPick,
        index: Int
    ) {
        if visible {
            visibleReunionRowIDs.insert(pick.id)
            scheduleReunionRowDwell(for: pick, index: index)
        } else {
            visibleReunionRowIDs.remove(pick.id)
            reunionRowDwellTasks[pick.id]?.cancel()
            reunionRowDwellTasks.removeValue(forKey: pick.id)
        }
    }

    private func scheduleReunionRowDwell(
        for pick: AppleReunionPick,
        index: Int
    ) {
        guard scenePhase == .active,
              settings.appleReunionEnabled,
              !session.isDemoMode,
              visibleReunionRowIDs.contains(pick.id),
              !visibleReunionImpressions.contains(pick.id),
              reunionRowDwellTasks[pick.id] == nil else {
            return
        }
        let targetID = pick.id
        reunionRowDwellTasks[targetID] = Task { @MainActor in
            defer { reunionRowDwellTasks.removeValue(forKey: targetID) }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled,
                  scenePhase == .active,
                  visibleReunionRowIDs.contains(targetID),
                  dailyReunionPicks.contains(where: { $0.id == targetID }) else {
                return
            }
            reunionStore.recordExposure(songID: targetID)
            if visibleReunionImpressions.insert(targetID).inserted {
                trackReunion("reunion_impression", pick: pick, index: index)
            }
        }
    }

    private var reunionPageEyebrow: some View {
        HStack(spacing: 5) {
            Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(accent)
            Text("久违重逢")
                .font(.caption.weight(.semibold))
                .foregroundStyle(accent)
            Text("· 每日旧爱")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
    }

    private func reunionRow(
        _ pick: AppleReunionPick,
        index: Int,
        client: SubsonicClient
    ) -> some View {
        let isCurrent = player.currentSong?.id == pick.id
        let artistName = pick.song.artist.isEmpty ? "未知音乐人" : pick.song.artist

        return HStack(spacing: 4) {
            Button {
                let song = client.makeNowPlayingSong(from: pick.song)
                player.playInsertedNow(
                    song,
                    source: .homeRediscover,
                    recommendationEngine: AppleReunionEngine.strategyVersion,
                    rank: index + 1,
                    slotKind: pick.slotKind.rawValue
                )
                trackReunion("reunion_click", pick: pick, index: index)
                playerPresentation.wrappedValue = true
            } label: {
                HStack(spacing: 12) {
                    LibraryArtwork(
                        url: client.coverURL(coverArt: pick.song.coverArt, size: 200),
                        size: 50
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 50 * 0.13)
                            .strokeBorder(NaviTheme.hairlineBorder(for: colorScheme), lineWidth: 0.5)
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(pick.song.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isCurrent ? accent : primaryInk)
                            .lineLimit(1)

                        Text(artistName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        Text(pick.reasonText)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)
                }
                .padding(.vertical, 8)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            Menu {
                reunionMenuItems(pick, index: index, client: client)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary.opacity(0.75))
                    .frame(width: 30, height: 36)
                    .contentShape(.rect)
            }
            .accessibilityLabel("更多操作")
        }
        // Per-row visibility guard: only count exposure & 7-day cooldown for a specific track
        // once that individual row stays >=50% visible in the foreground for >=1s.
        .onScrollVisibilityChange(threshold: 0.5) { visible in
            handleReunionRowVisibilityChange(visible, for: pick, index: index)
        }
        .contextMenu {
            reunionMenuItems(pick, index: index, client: client)
        }
    }

    @ViewBuilder
    private func reunionMenuItems(
        _ pick: AppleReunionPick,
        index: Int,
        client: SubsonicClient
    ) -> some View {
        Button {
            player.enqueue(
                [client.makeNowPlayingSong(from: pick.song)],
                afterCurrent: true,
                source: .homeRediscover,
                recommendationEngine: AppleReunionEngine.strategyVersion,
                rank: index + 1,
                slotKind: pick.slotKind.rawValue
            )
            trackReunion("reunion_play_next", pick: pick, index: index)
        } label: {
            Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        Button {
            playlistSongsToAdd = [pick.song]
            trackReunion("reunion_add_playlist", pick: pick, index: index)
        } label: {
            Label("加入歌单", systemImage: "text.badge.plus")
        }
        Divider()
        Button {
            behavior.setSnoozed(true, songID: pick.id)
            player.removeAutomaticUpcoming(songID: pick.id)
            trackReunion("reunion_snooze", pick: pick, index: index)
        } label: {
            Label("30 天内不推荐这首歌", systemImage: "moon.zzz")
        }
        Button(role: .destructive) {
            reunionStore.markWrongMatch(songID: pick.id)
            trackReunion("reunion_wrong_match", pick: pick, index: index)
        } label: {
            Label("标记匹配错了", systemImage: "exclamationmark.triangle")
        }
    }

    // MARK: - Block 3: Heavy Rotation ("最常循环")

    @ViewBuilder
    private func heavyRotationSection(client: SubsonicClient) -> some View {
        let heavy = HomeDiscoveryEngine.heavyRotationItems(
            from: history.items,
            excluding: player.currentSong?.id,
            limit: 8
        )
        if !heavy.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                editorialSectionHeader(
                    title: "最常循环",
                    route: .history(.mostPlayed)
                )

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(heavy) { item in
                            HomeSquareTrackCard(
                                title: item.title,
                                subtitle: item.artist.isEmpty ? "未知音乐人" : item.artist,
                                detail: "循环 \(item.playCount) 次",
                                artworkURL: client.coverURL(coverArt: item.artworkIdentifier, size: 320),
                                size: 136
                            ) {
                                playHistoryItems(heavy, startingAt: item, using: client, source: .homeHeavyRotation)
                            }
                            .contextMenu {
                                historyMenuItems(item, client: client, screen: "home_heavy")
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 4)
                }
                .scrollClipDisabled()
            }
        }
    }

    // MARK: - Block 4: Recently Played ("最近播放")

    @ViewBuilder
    private func recentPlaysSection(client: SubsonicClient) -> some View {
        let recent = history.recentItems(limit: 4)
        if !recent.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                editorialSectionHeader(
                    title: "最近播放",
                    route: .history(.recent)
                )

                VStack(spacing: 0) {
                    ForEach(Array(recent.enumerated()), id: \.element.id) { index, item in
                        recentPlayRow(item, in: recent, client: client)
                        if index < recent.count - 1 {
                            rowDivider(leadingInset: 60)
                        }
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    private func recentPlayRow(
        _ item: ListeningHistoryItem,
        in list: [ListeningHistoryItem],
        client: SubsonicClient
    ) -> some View {
        let isCurrent = player.currentSong?.id == item.id
        let subtitle = [item.artist, item.album]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")

        return HStack(spacing: 4) {
            Button {
                playHistoryItems(list, startingAt: item, using: client, source: .homeRecent)
            } label: {
                HStack(spacing: 12) {
                    LibraryArtwork(
                        url: client.coverURL(coverArt: item.artworkIdentifier, size: 180),
                        size: 48
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 48 * 0.13)
                            .strokeBorder(NaviTheme.hairlineBorder(for: colorScheme), lineWidth: 0.5)
                    )

                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isCurrent ? accent : primaryInk)
                            .lineLimit(1)

                        Text(subtitle.isEmpty ? "未知音乐人" : subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    if isCurrent {
                        HStack(spacing: 3) {
                            Image(systemName: "waveform")
                                .font(.system(size: 10, weight: .bold))
                            Text("正在播放")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(accent)
                    } else {
                        Text(HomeDiscoveryEngine.relativePlayedLabel(from: item.lastPlayedAt))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.vertical, 8)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            Menu {
                historyMenuItems(item, client: client, screen: "home_recent")
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary.opacity(0.75))
                    .frame(width: 30, height: 36)
                    .contentShape(.rect)
            }
            .accessibilityLabel("更多操作")
        }
        .contextMenu {
            historyMenuItems(item, client: client, screen: "home_recent")
        }
    }

    @ViewBuilder
    private func historyMenuItems(
        _ item: ListeningHistoryItem,
        client: SubsonicClient,
        screen: String
    ) -> some View {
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
            AnalyticsEventStore.shared.trackUI("menu_play_next", screen: screen)
        } label: {
            Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
        }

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
            AnalyticsEventStore.shared.trackUI("menu_add_to_playlist", screen: screen)
        } label: {
            Label("加入歌单", systemImage: "text.badge.plus")
        }
    }

    // MARK: - Editorial Section Chrome

    private func editorialSectionHeader(title: String, route: LibraryRoute) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(primaryInk)

            Spacer()

            NavigationLink(value: route) {
                HStack(spacing: 3) {
                    Text("查看全部")
                        .font(.subheadline.weight(.medium))
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                }
                .foregroundStyle(accent)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
    }

    private func rowDivider(leadingInset: CGFloat) -> some View {
        Rectangle()
            .fill(NaviTheme.hairlineBorder(for: colorScheme))
            .frame(height: 0.5)
            .padding(.leading, leadingInset)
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

    // MARK: - Recommendations

    private func trackReunion(_ event: String, pick: AppleReunionPick, index: Int) {
        guard !session.isDemoMode else { return }
        AnalyticsEventStore.shared.trackUI(
            event,
            screen: "home",
            properties: [
                "songID": pick.id,
                "rank": "\(index + 1)",
                "slotKind": pick.slotKind.rawValue,
                "engine": AppleReunionEngine.strategyVersion,
                "qualifyingDays": "\(pick.entry.qualifyingDays)",
                "lastQualifyingDate": pick.entry.lastQualifyingDate,
            ]
        )
    }

    private var reunionRefreshKey: String {
        let account = session.activeLibraryIdentifier
        let dayKey = AppleReunionEngine.localDayKey(for: Date())
        let snapshotID = reunionStore.activeAccount == account ? (reunionStore.payload?.snapshotID ?? "") : ""
        let muted = behavior.mutedIDs().sorted().joined(separator: ",")
        return [
            settings.appleReunionEnabled ? "1" : "0",
            session.isDemoMode ? "demo" : "live",
            account,
            dayKey,
            snapshotID,
            "\(reunionStore.stateRevision)",
            "\(catalog.availableSongs(for: account).count)",
            "\(history.items.count)",
            "\(AnalyticsEventStore.shared.archivedListeningSessions.count)",
            player.currentSong?.id ?? "",
            muted,
        ].joined(separator: "|")
    }

    private func refreshDailyReunionPicks(using client: SubsonicClient) async {
        let account = session.activeLibraryIdentifier
        guard settings.appleReunionEnabled,
              !session.isDemoMode,
              !account.isEmpty,
              session.isCurrentClient(client) else {
            dailyReunionPicks = []
            return
        }
        reunionStore.activate(account: account)
        guard reunionStore.hasImportedData else {
            dailyReunionPicks = []
            return
        }
        var librarySongs = catalog.availableSongs(for: account)
        if librarySongs.isEmpty, !session.albums.isEmpty {
            if let loaded = try? await catalog.songs(for: session.albums, using: client, force: false, onProgress: { _, _ in }) {
                librarySongs = loaded
            }
        }
        guard !Task.isCancelled, session.isCurrentClient(client) else { return }
        let localPlayed = Set(AnalyticsEventStore.shared.archivedListeningSessions.map(\.songID))
        let resolved = reunionStore.resolveDailyPicks(
            catalogSongs: librarySongs,
            localPlayedSongIDs: localPlayed,
            historyItems: history.items,
            excludedSongIDs: behavior.mutedIDs(),
            currentlyPlayingSongID: player.currentSong?.id,
            limit: 3
        )
        if resolved.map(\.id) != dailyReunionPicks.map(\.id) {
            visibleReunionImpressions = []
            cancelAllReunionRowDwells()
        }
        dailyReunionPicks = resolved
        syncAllVisibleReunionRowDwells()
    }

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

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 5) {
                LibraryArtwork(url: artworkURL, size: size)
                    .overlay(
                        RoundedRectangle(cornerRadius: size * 0.13)
                            .strokeBorder(NaviTheme.hairlineBorder(for: colorScheme), lineWidth: 0.5)
                    )
                    .shadow(
                        color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.14),
                        radius: 10,
                        y: 5
                    )

                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                    .lineLimit(1)
                    .padding(.top, 2)

                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Text(detail)
                    .font(.caption2.weight(.medium).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .frame(width: size, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}
