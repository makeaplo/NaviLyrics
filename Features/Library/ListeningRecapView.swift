import SwiftUI

/// Rich Weekly / Monthly Listening Recap view with 24-hour listening heatmap,
/// Top Songs & Artists, DeepSeek AI personalized listening portrait, and
/// 1-tap save Top tracks as a real Navidrome playlist.
struct ListeningRecapView: View {
    let client: SubsonicClient

    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(PlayerStore.self) private var player
    @Environment(ListeningHistoryStore.self) private var history
    @Environment(LibrarySongCatalogStore.self) private var catalog
    @Environment(\.playerPresentation) private var playerPresentation
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var selectedPeriod: RecapPeriod = .weekly
    @State private var aiSummary: String?
    @State private var isLoadingAISummary = false
    @State private var isSavingPlaylist = false
    @State private var saveResultMessage: String?

    private var report: ListeningRecapReport {
        ListeningRecapEngine.buildRecap(
            period: selectedPeriod,
            sessions: AnalyticsEventStore.shared.archivedListeningSessions,
            fallbackHistory: history.items
        )
    }

    private var alternatePeriod: RecapPeriod {
        selectedPeriod == .weekly ? .monthly : .weekly
    }

    private var periodBadgeTitle: String {
        selectedPeriod == .weekly ? "近 7 天" : "近 30 天"
    }

    private var switchPeriodPrompt: String {
        selectedPeriod == .weekly ? "切到近 30 天" : "切回近 7 天"
    }

    private var standoutHoursSet: Set<Int> {
        Set(report.standoutNonDominantHours)
    }

    private var secondaryPeakBarColor: Color {
        colorScheme == .dark
            ? Color(red: 0.74, green: 0.67, blue: 0.96)
            : Color(red: 0.44, green: 0.35, blue: 0.76)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    heroSummarySection

                    if report.totalSessions > 0 {
                        hourlyActivityCard
                        if !report.topSongs.isEmpty {
                            topSongsCard
                        }
                        if !report.topArtists.isEmpty {
                            topArtistsCard
                        }
                        aiPortraitCard
                        savePlaylistSection
                    } else {
                        ContentUnavailableView(
                            selectedPeriod == .weekly ? "近 7 天还没有听歌记录" : "近 30 天还没有听歌记录",
                            systemImage: "music.quarternote.3",
                            description: Text("听几首喜欢的歌，你的专属听歌回顾和 AI 听歌画像就会在这里生成。")
                        )
                        .padding(.top, 24)
                    }
                }
                .padding(.vertical, 12)
            }
            .background {
                ZStack(alignment: .top) {
                    NaviTheme.canvasBackground(for: colorScheme)
                    LinearGradient(
                        colors: [
                            heroAmbientTint.opacity(colorScheme == .dark ? 0.38 : 0.16),
                            Color.clear,
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 300)
                }
                .ignoresSafeArea()
            }
            .navigationTitle("听歌回顾")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(periodBadgeTitle) {
                        withAnimation(.snappy(duration: 0.25)) {
                            selectedPeriod = alternatePeriod
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHint("点击切换到\(alternatePeriod.shortTitle)")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .foregroundStyle(NaviTheme.accent(for: colorScheme))
                }
            }
            .task(id: report.cacheSignature) {
                await loadAISummary(force: false)
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - Editorial Hero Summary

    private var heroSummarySection: some View {
        let accent = NaviTheme.accent(for: colorScheme)
        return VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Label(report.personalityTitle, systemImage: report.dominantSlot.systemImage)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(accent)

                Button {
                    withAnimation(.snappy(duration: 0.25)) {
                        selectedPeriod = alternatePeriod
                    }
                } label: {
                    Text(switchPeriodPrompt)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)
            }

            durationDisplay
                .frame(maxWidth: .infinity, alignment: .leading)

            Divider()
                .overlay(NaviTheme.hairlineBorder(for: colorScheme))

            HStack(spacing: 0) {
                metricBlock(value: "\(report.totalSessions)", label: "播放次数")
                metricBlock(value: "\(report.uniqueArtistCount)", label: "音乐人")
                metricBlock(
                    value: "\(Int((report.averageCompletionRatio * 100).rounded()))%",
                    label: "平均播放进度"
                )
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }

    @ViewBuilder
    private var durationDisplay: some View {
        if report.listeningHours > 0 {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("\(report.listeningHours)")
                    .font(.system(size: 52, weight: .bold, design: .serif))
                    .italic()
                    .monospacedDigit()
                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                Text("小时")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 8)

                if report.listeningRemainingMinutes > 0 {
                    Text("\(report.listeningRemainingMinutes)")
                        .font(.system(size: 52, weight: .bold, design: .serif))
                        .italic()
                        .monospacedDigit()
                        .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                    Text("分钟")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
        } else {
            let mins = max(report.totalMinutes, report.totalSessions > 0 ? 1 : 0)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text("\(mins)")
                    .font(.system(size: 52, weight: .bold, design: .serif))
                    .italic()
                    .monospacedDigit()
                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                Text("分钟")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var heroAmbientTint: Color {
        switch report.dominantSlot {
        case .morning: Color(red: 0.90, green: 0.48, blue: 0.24)
        case .afternoon: Color(red: 0.22, green: 0.46, blue: 0.82)
        case .evening: Color(red: 0.72, green: 0.30, blue: 0.48)
        case .lateNight: Color(red: 0.32, green: 0.22, blue: 0.56)
        }
    }

    private func metricBlock(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value)
                .font(.title3.weight(.bold).monospacedDigit())
                .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - AI Portrait Card

    private var aiPortraitCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("AI 听歌画像", systemImage: "sparkles")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NaviTheme.accent(for: colorScheme))
                Spacer()
                if settings.aiConfiguration != nil, !isLoadingAISummary {
                    Button {
                        Task { await loadAISummary(force: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }

            if isLoadingAISummary {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("DeepSeek 正在整理你的听歌画像…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else if let aiSummary {
                Text(aiSummary)
                    .font(.subheadline)
                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme).opacity(0.92))
                    .lineSpacing(4)
            } else if settings.aiConfiguration == nil {
                Text("在「个人中心 → AI 助手」配置 DeepSeek API Key 后，这里会自动为你生成专属的周期听歌评语。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            NaviTheme.cardSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(NaviTheme.hairlineBorder(for: colorScheme), lineWidth: 0.5)
        )
        .padding(.horizontal, 16)
    }

    // MARK: - 24h Distribution Card

    private var hourlyActivityCard: some View {
        let maxCount = max(report.hourlyCounts.max() ?? 1, 1)
        let accent = NaviTheme.accent(for: colorScheme)
        let standout = standoutHoursSet
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("24 小时听歌分布")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                Spacer()
                Text("按播放次数")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(alignment: .bottom, spacing: 4) {
                ForEach(0..<24, id: \.self) { hour in
                    let count = report.hourlyCounts[hour]
                    let ratio = CGFloat(count) / CGFloat(maxCount)
                    let barColor: Color = {
                        guard count > 0 else {
                            return Color.primary.opacity(0.08)
                        }
                        if standout.contains(hour) {
                            return secondaryPeakBarColor.opacity(0.6 + 0.4 * Double(ratio))
                        }
                        if ListeningTimeSlot.slot(forHour: hour) == report.dominantSlot {
                            return accent.opacity(0.45 + 0.55 * Double(ratio))
                        }
                        return Color.secondary.opacity(0.32 + 0.35 * Double(ratio))
                    }()
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(barColor)
                        .frame(maxWidth: .infinity)
                        .frame(height: max(4, ratio * 74))
                }
            }
            .frame(height: 78, alignment: .bottom)

            HStack {
                Text("00:00")
                Spacer()
                Text("06:00")
                Spacer()
                Text("12:00")
                Spacer()
                Text("18:00")
                Spacer()
                Text("23:00")
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)

            if !report.hourlyDistributionSummary.isEmpty {
                Text(report.hourlyDistributionSummary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)
                    .padding(.top, 2)
            }
        }
        .padding(16)
        .background(
            NaviTheme.cardSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(NaviTheme.hairlineBorder(for: colorScheme), lineWidth: 0.5)
        )
        .padding(.horizontal, 16)
    }

    // MARK: - Top Songs & Artists

    private var topSongsCard: some View {
        let catalogSongs = catalog.availableSongs(for: session.activeLibraryIdentifier)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("反复听的歌")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                Spacer()
                Text("Top \(report.topSongs.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ForEach(Array(report.topSongs.enumerated()), id: \.element.id) { index, song in
                let coverArt = history.items.first(where: { $0.id == song.id })?.artworkIdentifier
                    ?? catalogSongs.first(where: { $0.id == song.id })?.coverArt
                Button {
                    playRecapSong(at: index)
                } label: {
                    HStack(spacing: 12) {
                        LibraryArtwork(
                            url: client.coverURL(coverArt: coverArt, size: 180),
                            size: 44
                        )

                        VStack(alignment: .leading, spacing: 2) {
                            Text(song.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                                .lineLimit(1)
                            Text([song.artist, song.album].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Text("\(song.playCount) 次")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .background(
            NaviTheme.cardSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(NaviTheme.hairlineBorder(for: colorScheme), lineWidth: 0.5)
        )
        .padding(.horizontal, 16)
    }

    private var topArtistsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("最爱音乐人 Top \(report.topArtists.count)")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))

            ForEach(Array(report.topArtists.enumerated()), id: \.element.id) { index, artist in
                HStack(spacing: 12) {
                    Text("\(index + 1)")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(index == 0 ? NaviTheme.accent(for: colorScheme) : Color.secondary)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(artist.name)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                            .lineLimit(1)
                        Text("\(artist.uniqueSongCount) 首不同曲目 · 约 \(max(1, Int((artist.totalPlayedSeconds / 60).rounded()))) 分钟")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(artist.playCount) 次")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 3)
            }
        }
        .padding(16)
        .background(
            NaviTheme.cardSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(NaviTheme.hairlineBorder(for: colorScheme), lineWidth: 0.5)
        )
        .padding(.horizontal, 16)
    }

    // MARK: - Save as Navidrome Playlist

    private var savePlaylistSection: some View {
        VStack(spacing: 8) {
            Button {
                Task { await saveTopTracksAsPlaylist() }
            } label: {
                HStack(spacing: 8) {
                    if isSavingPlaylist {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "plus.rectangle.on.folder.fill")
                    }
                    Text("将 Top 曲目保存为 Navidrome 歌单")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(Color.accentColor, in: Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(isSavingPlaylist || report.topSongs.isEmpty)

            if let saveResultMessage {
                Text(saveResultMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    // MARK: - Actions

    private func loadAISummary(force: Bool) async {
        guard report.totalSessions > 0,
              let config = settings.aiConfiguration else {
            aiSummary = nil
            return
        }
        let cacheKey = "recap.aiSummary.\(report.cacheSignature)"
        if !force, let cached = UserDefaults.standard.string(forKey: cacheKey), !cached.isEmpty {
            aiSummary = cached
            return
        }
        isLoadingAISummary = true
        defer { isLoadingAISummary = false }
        do {
            let service = DeepSeekCreativeService()
            let text = try await service.generateRecapSummary(report: report, configuration: config)
            aiSummary = text
            UserDefaults.standard.set(text, forKey: cacheKey)
        } catch {
            if aiSummary == nil {
                aiSummary = "暂时无法生成 AI 评语：\(error.localizedDescription)"
            }
        }
    }

    private func playRecapSong(at index: Int) {
        let queue: [NowPlayingSong] = report.topSongs.map { song in
            let historyMatch = history.items.first(where: { $0.id == song.id })
            return NowPlayingSong(
                id: song.id,
                title: song.title,
                artist: song.artist,
                album: song.album,
                duration: historyMatch?.duration ?? 0,
                streamURL: client.streamURL(songID: song.id),
                artworkURL: client.coverURL(coverArt: historyMatch?.artworkIdentifier, size: 600),
                artworkIdentifier: historyMatch?.artworkIdentifier,
                suffix: historyMatch?.suffix,
                bitRate: historyMatch?.bitRate
            )
        }
        guard queue.indices.contains(index) else { return }
        player.load(queue: queue, startingAt: index, autoplay: true, source: .homeHeavyRotation)
        AnalyticsEventStore.shared.trackUI("recap_play_song", screen: "recap")
        dismiss()
        playerPresentation.wrappedValue = true
    }

    private func saveTopTracksAsPlaylist() async {
        isSavingPlaylist = true
        saveResultMessage = nil
        defer { isSavingPlaylist = false }
        let formatter = DateFormatter()
        formatter.dateFormat = selectedPeriod == .weekly ? "MM-dd" : "yyyy-MM"
        let dateLabel = formatter.string(from: Date())
        let name = selectedPeriod == .weekly
            ? "NaviLyrics 周报 · \(dateLabel)"
            : "NaviLyrics 月报 · \(dateLabel)"
        do {
            try await client.createPlaylist(
                name: name,
                songIDs: report.topSongs.map(\.id)
            )
            AnalyticsEventStore.shared.trackUI("recap_save_playlist", screen: "recap")
            saveResultMessage = "已保存歌单「\(name)」，可在歌单页查看。"
        } catch {
            saveResultMessage = "保存失败：\(error.localizedDescription)"
        }
    }
}
