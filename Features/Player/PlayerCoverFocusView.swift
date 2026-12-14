import SwiftUI

/// Cover-focused rich information view inside `PlayerView`.
/// Activated by tapping the album cover in Pure Lyrics Mode; highlights the enlarged
/// cover art, clickable Artist/Album links, DeepSeek AI style tags & teaser (cached locally),
/// a compact 2-line live lyric preview, and quick actions. Automatically returns to Pure
/// Lyrics Mode after 8 seconds of inactivity (unless the track has no lyrics).
struct PlayerCoverFocusView: View {
    let song: NowPlayingSong
    let isPlaying: Bool
    let namespace: Namespace.ID
    let artworkMatchID: String
    let isFavorite: Bool
    let isFavoriteUpdating: Bool
    let hasLyrics: Bool
    let activeLyricLine: LyricLine?
    let nextLyricLine: LyricLine?
    let idleSecondsRemaining: Int
    let sleepTimerBadge: String?
    let canOpenArtist: Bool
    let canOpenAlbum: Bool
    let canPickOnlineLyrics: Bool
    let lyricsExcerpt: String?
    let accountKey: String
    let legacyAccountKey: String?
    let onReturnToLyrics: () -> Void
    let onToggleFavorite: () -> Void
    let onOpenArtist: () -> Void
    let onOpenAlbum: () -> Void
    let onOpenAIInsight: () -> Void
    let onOpenLyricsPicker: () -> Void
    let onOpenSleepTimer: () -> Void
    let onOpenQueue: () -> Void
    let onAddToPlaylist: () -> Void
    let onOpenMoreActions: () -> Void
    let onUserInteraction: () -> Void

    @Environment(AppSettings.self) private var settings
    @Environment(\.colorScheme) private var colorScheme
    @State private var insight: AIMusicInsight?
    @State private var isLoadingInsight = false

    private let aiService: any AIMusicService = DeepSeekService()

    var body: some View {
        VStack(spacing: 12) {
            topBar

            Spacer(minLength: 4)

            // Tactile album sleeve with half-pulled spinning vinyl disc — tap to return to lyrics
            Button {
                onUserInteraction()
                if hasLyrics {
                    onReturnToLyrics()
                }
            } label: {
                VinylSleeveArtworkView(
                    artworkURL: song.artworkURL,
                    sleeveSize: 204,
                    isPlaying: isPlaying,
                    isSpinEnabled: settings.coverVinylSpinEnabled,
                    namespace: namespace,
                    artworkMatchID: artworkMatchID
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(hasLyrics ? "专辑封面与黑胶唱片，点按返回全屏歌词" : "专辑封面与黑胶唱片")

            Spacer(minLength: 4)

            // Song title, favorite, and roomy clickable Artist / Album links
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 10) {
                    Text(song.title)
                        .font(.title2.bold())
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .minimumScaleFactor(0.88)
                    Spacer(minLength: 4)
                    Button {
                        onUserInteraction()
                        onToggleFavorite()
                    } label: {
                        Group {
                            if isFavoriteUpdating {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: isFavorite ? "heart.fill" : "heart")
                                    .font(.title3)
                                    .foregroundStyle(isFavorite ? NaviTheme.accent(for: colorScheme) : NaviTheme.primaryInk(for: colorScheme))
                                    .symbolEffect(.bounce, value: isFavorite)
                            }
                        }
                        .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .disabled(isFavoriteUpdating)
                }

                HStack(spacing: 6) {
                    if !song.artist.isEmpty {
                        if canOpenArtist {
                            Button {
                                onUserInteraction()
                                onOpenArtist()
                            } label: {
                                HStack(spacing: 3) {
                                    Text(song.artist)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .opacity(0.6)
                                }
                                .foregroundStyle(.primary.opacity(0.86))
                                .padding(.vertical, 3)
                            }
                            .buttonStyle(.plain)
                        } else {
                            Text(song.artist)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    if !song.artist.isEmpty, !song.album.isEmpty {
                        Text("·")
                            .font(.subheadline)
                            .foregroundStyle(.tertiary)
                    }

                    if !song.album.isEmpty {
                        if canOpenAlbum {
                            Button {
                                onUserInteraction()
                                onOpenAlbum()
                            } label: {
                                HStack(spacing: 3) {
                                    Text(song.album)
                                        .font(.subheadline)
                                        .lineLimit(1)
                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .opacity(0.55)
                                }
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 3)
                            }
                            .buttonStyle(.plain)
                        } else {
                            Text(song.album)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 0)
                }
            }

            // DeepSeek AI Style Tags & 1-Line Insight Preview
            aiInsightTeaserCard

            // Compact 2-line live lyrics strip (or find-lyrics CTA when song has no lyrics)
            miniLyricsStrip

            // Quick rich action bar
            quickActionRow
        }
        .task(id: song.id) {
            await loadOrGenerateAIInsight()
        }
    }

    private var topBar: some View {
        HStack {
            if hasLyrics {
                Button {
                    onUserInteraction()
                    onReturnToLyrics()
                } label: {
                    Label("返回歌词", systemImage: "quote.bubble")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(NaviTheme.primaryInk(for: colorScheme).opacity(0.9))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            Capsule(style: .continuous)
                                .fill(NaviTheme.coverGlassSurface(for: colorScheme))
                        )
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(NaviTheme.hairlineBorder(for: colorScheme), lineWidth: 0.5)
                        )
                }
                .buttonStyle(.plain)
            } else {
                Text("封面模式")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if hasLyrics, idleSecondsRemaining > 0 {
                Text("\(idleSecondsRemaining)s 后自动恢复歌词")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                onUserInteraction()
                onOpenMoreActions()
            } label: {
                Image(systemName: "ellipsis.circle.fill")
                    .font(.title3)
                    .symbolRenderingMode(.hierarchical)
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("更多操作")
        }
        .padding(.top, 22)
    }

    @ViewBuilder
    private var aiInsightTeaserCard: some View {
        if settings.aiEnabled {
            Button {
                onUserInteraction()
                onOpenAIInsight()
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    if let insight {
                        HStack(spacing: 6) {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(insight.tags.prefix(4), id: \.self) { tag in
                                        Text(tag)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.primary.opacity(0.92))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(
                                                Capsule(style: .continuous)
                                                    .fill(Color.white.opacity(colorScheme == .dark ? 0.14 : 0.2))
                                            )
                                    }
                                }
                            }
                            Text("AI 赏析 ›")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(NaviTheme.accent(for: colorScheme))
                                .fixedSize()
                        }

                        let teaser = insight.subjectiveNotes.isEmpty
                            ? insight.objectiveNotes
                            : insight.subjectiveNotes
                        if !teaser.isEmpty {
                            Text(teaser)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                    } else if isLoadingInsight {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("DeepSeek 正在提取风格标签与赏析…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                    } else {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkles")
                                .font(.caption)
                                .foregroundStyle(NaviTheme.accent(for: colorScheme))
                            Text(settings.aiConfiguration != nil ? "查看 DeepSeek AI 歌曲赏析" : "前往个人中心配置 DeepSeek 以解锁 AI 标签与赏析")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(NaviTheme.coverGlassSurface(for: colorScheme))
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(NaviTheme.hairlineBorder(for: colorScheme), lineWidth: 0.6)
                }
            }
            .buttonStyle(.plain)
        }
    }

    private var miniLyricsStrip: some View {
        Button {
            onUserInteraction()
            if hasLyrics {
                onReturnToLyrics()
            } else if canPickOnlineLyrics {
                onOpenLyricsPicker()
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                if hasLyrics, let line = activeLyricLine {
                    Text(line.text)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary.opacity(0.92))
                        .lineLimit(1)
                    if let translation = line.translation, !translation.isEmpty,
                       settings.lyricsTranslationEnabled {
                        Text(translation)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if let next = nextLyricLine {
                        Text(next.text)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "quote.bubble")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(canPickOnlineLyrics ? "暂无歌词 · 点此联网挑选 LRCLIB 歌词" : "暂无歌词")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
    }

    private var quickActionRow: some View {
        HStack(spacing: 8) {
            if canPickOnlineLyrics {
                quickActionButton(
                    title: "换歌词",
                    systemImage: "globe",
                    isHighlighted: false
                ) {
                    onUserInteraction()
                    onOpenLyricsPicker()
                }
            }

            quickActionButton(
                title: sleepTimerBadge ?? "定时",
                systemImage: "moon.zzz.fill",
                isHighlighted: sleepTimerBadge != nil
            ) {
                onUserInteraction()
                onOpenSleepTimer()
            }

            quickActionButton(
                title: "队列",
                systemImage: "list.bullet",
                isHighlighted: false
            ) {
                onUserInteraction()
                onOpenQueue()
            }

            quickActionButton(
                title: "加歌单",
                systemImage: "text.badge.plus",
                isHighlighted: false
            ) {
                onUserInteraction()
                onAddToPlaylist()
            }
        }
    }

    private func quickActionButton(
        title: String,
        systemImage: String,
        isHighlighted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 15, weight: .semibold))
                Text(title)
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(
                isHighlighted
                    ? NaviTheme.accent(for: colorScheme)
                    : NaviTheme.primaryInk(for: colorScheme).opacity(0.9)
            )
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(
                        isHighlighted
                            ? NaviTheme.accent(for: colorScheme).opacity(0.18)
                            : NaviTheme.coverGlassSurface(for: colorScheme)
                    )
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(NaviTheme.hairlineBorder(for: colorScheme), lineWidth: 0.5)
            }
        }
        .buttonStyle(.plain)
    }

    private func loadOrGenerateAIInsight() async {
        let target = AIMusicInsightTarget.song(
            id: song.id,
            title: song.title,
            artist: song.artist,
            album: song.album,
            lyricsExcerpt: lyricsExcerpt
        )
        if let cached = AIMusicInsightCache.shared.load(
            accountKey: accountKey,
            legacyAccountKey: legacyAccountKey,
            targetKey: target.cacheKey
        ) {
            AIMusicInsightCache.shared.ensureIndexed(
                target: target,
                insight: cached,
                accountKey: accountKey,
                model: settings.aiModel
            )
            insight = cached
            isLoadingInsight = false
            return
        }

        insight = nil
        guard settings.aiAutoSongInsight,
              let configuration = settings.aiConfiguration else {
            isLoadingInsight = false
            return
        }

        isLoadingInsight = true
        defer { isLoadingInsight = false }
        do {
            let generated = try await aiService.generateInsight(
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
            insight = generated
        } catch {
            // Best-effort auto-enrichment; user can tap to open full sheet and retry.
        }
    }
}
