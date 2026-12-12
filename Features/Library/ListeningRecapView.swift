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

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    Picker("回顾周期", selection: $selectedPeriod) {
                        ForEach(RecapPeriod.allCases) { period in
                            Text(period.shortTitle).tag(period)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)

                    heroCard

                    if report.totalSessions > 0 {
                        aiPortraitCard
                        hourlyActivityCard
                        if !report.topSongs.isEmpty {
                            topSongsCard
                        }
                        if !report.topArtists.isEmpty {
                            topArtistsCard
                        }
                        savePlaylistSection
                    } else {
                        ContentUnavailableView(
                            "本周还没有听歌记录",
                            systemImage: "music.quarternote.3",
                            description: Text("听几首喜欢的歌，你的专属听歌回顾和 AI 听歌画像就会在这里生成。")
                        )
                        .padding(.top, 24)
                    }
                }
                .padding(.vertical, 12)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("听歌回顾")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task(id: report.cacheSignature) {
                await loadAISummary(force: false)
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - Hero Card

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(report.dominantSlot.greeting, systemImage: report.dominantSlot.systemImage)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.white.opacity(0.18), in: Capsule())
                Spacer()
                Text(report.period.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.8))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(report.personalityTitle)
                    .font(.title2.bold())
                    .foregroundStyle(.white)
                Text(report.personalitySubtitle)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.88))
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 0) {
                metricBlock(value: report.formattedListeningTime, label: "累计收听")
                metricBlock(value: "\(report.totalSessions)", label: "播放次数")
                metricBlock(value: "\(report.uniqueArtistCount)", label: "音乐人")
                metricBlock(
                    value: "\(Int((report.averageCompletionRatio * 100).rounded()))%",
                    label: "平均完播"
                )
            }
            .padding(.top, 4)
        }
        .padding(18)
        .background(
            LinearGradient(
                colors: heroGradientColors,
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
        .padding(.horizontal, 16)
    }

    private var heroGradientColors: [Color] {
        switch report.dominantSlot {
        case .morning: [Color(red: 0.95, green: 0.56, blue: 0.25), Color(red: 0.85, green: 0.28, blue: 0.45)]
        case .afternoon: [Color(red: 0.14, green: 0.54, blue: 0.92), Color(red: 0.28, green: 0.32, blue: 0.86)]
        case .evening: [Color(red: 0.62, green: 0.24, blue: 0.78), Color(red: 0.92, green: 0.34, blue: 0.48)]
        case .lateNight: [Color(red: 0.16, green: 0.18, blue: 0.44), Color(red: 0.42, green: 0.16, blue: 0.52)]
        }
    }

    private func metricBlock(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.headline.monospacedDigit())
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.76))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - AI Portrait Card

    private var aiPortraitCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("AI 听歌画像", systemImage: "sparkles")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.purple)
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
                    .foregroundStyle(.primary)
                    .lineSpacing(4)
            } else if settings.aiConfiguration == nil {
                Text("在「设置 → AI 助手」配置 DeepSeek API Key 后，这里会自动为你生成专属的周期听歌评语。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 16)
    }

    // MARK: - 24h Distribution Card

    private var hourlyActivityCard: some View {
        let maxCount = max(report.hourlyCounts.max() ?? 1, 1)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("24 小时听歌节律")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("最活跃：\(report.dominantSlot.title)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(alignment: .bottom, spacing: 4) {
                ForEach(0..<24, id: \.self) { hour in
                    let count = report.hourlyCounts[hour]
                    let ratio = CGFloat(count) / CGFloat(maxCount)
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(
                            count > 0
                                ? Color.accentColor.opacity(0.35 + 0.65 * Double(ratio))
                                : Color.primary.opacity(0.08)
                        )
                        .frame(maxWidth: .infinity)
                        .frame(height: max(4, ratio * 62))
                }
            }
            .frame(height: 66, alignment: .bottom)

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
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 16)
    }

    // MARK: - Top Songs & Artists

    private var topSongsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("最常单曲 Top \(report.topSongs.count)")
                .font(.subheadline.weight(.semibold))

            ForEach(Array(report.topSongs.enumerated()), id: \.element.id) { index, song in
                Button {
                    playRecapSong(at: index)
                } label: {
                    HStack(spacing: 12) {
                        Text("\(index + 1)")
                            .font(.headline.monospacedDigit())
                            .foregroundStyle(index == 0 ? Color.accentColor : Color.secondary)
                            .frame(width: 22)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(song.title)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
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
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 16)
    }

    private var topArtistsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("最爱音乐人 Top \(report.topArtists.count)")
                .font(.subheadline.weight(.semibold))

            ForEach(Array(report.topArtists.enumerated()), id: \.element.id) { index, artist in
                HStack(spacing: 12) {
                    Text("\(index + 1)")
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(index == 0 ? Color.accentColor : Color.secondary)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(artist.name)
                            .font(.body.weight(.medium))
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
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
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
