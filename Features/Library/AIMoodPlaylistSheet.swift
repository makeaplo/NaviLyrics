import SwiftUI

/// DeepSeek AI Mood Playlist Builder:
/// Picks 100% real songs from the user's own NAS library matching a mood chip
/// or custom natural-language scene, with 1-tap playback or Save to Navidrome.
struct AIMoodPlaylistSheet: View {
    let client: SubsonicClient
    var onPlaylistSaved: (() -> Void)? = nil

    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(PlayerStore.self) private var player
    @Environment(LibrarySongCatalogStore.self) private var catalog
    @Environment(\.playerPresentation) private var playerPresentation
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    @State private var customPrompt = ""
    @State private var selectedPresetID: String?
    @State private var isGenerating = false
    @State private var errorMessage: String?
    @State private var result: AIMoodPlaylistResult?
    @State private var isSavingPlaylist = false
    @State private var savedBanner: String?

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(MoodPreset.presets) { preset in
                            let selected = selectedPresetID == preset.id
                            Button {
                                selectedPresetID = preset.id
                                customPrompt = preset.prompt
                            } label: {
                                VStack(spacing: 6) {
                                    Image(systemName: preset.systemImage)
                                        .font(.system(size: 16, weight: .semibold))
                                    Text(preset.title)
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(selected ? Color.white : Color.primary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(
                                    selected
                                        ? Color.purple
                                        : (colorScheme == .dark
                                            ? Color.white.opacity(0.08)
                                            : Color.black.opacity(0.05)),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))

                    TextField("描述此刻想听的氛围、场景或风格…", text: $customPrompt, axis: .vertical)
                        .lineLimit(2...4)

                    Button {
                        Task { await generatePlaylist() }
                    } label: {
                        HStack(spacing: 8) {
                            if isGenerating {
                                ProgressView().tint(.white)
                            } else {
                                Image(systemName: "sparkles")
                            }
                            Text(isGenerating ? "DeepSeek 正在从你的曲库选曲…" : "生成 AI 氛围歌单")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(
                            canGenerate ? Color.purple : Color.gray.opacity(0.4),
                            in: Capsule(style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canGenerate)
                    .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))
                } header: {
                    Text("选择氛围或描述心情")
                } footer: {
                    Text("只会从你 NAS 曲库里的真实曲目中精选编排，绝不虚构歌曲。")
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }

                if let result {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(result.suggestedName)
                                .font(.headline)
                            Text(result.atmosphereNote)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)

                        HStack(spacing: 10) {
                            Button {
                                playCurated(result, startingAt: 0)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "play.fill")
                                    Text("立即播放")
                                }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .frame(height: 40)
                                .background(Color.accentColor, in: Capsule(style: .continuous))
                            }
                            .buttonStyle(.plain)

                            Button {
                                Task { await saveToNavidrome(result) }
                            } label: {
                                HStack(spacing: 6) {
                                    if isSavingPlaylist {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Image(systemName: "plus.rectangle.on.folder")
                                    }
                                    Text("存为歌单")
                                }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                                .frame(maxWidth: .infinity)
                                .frame(height: 40)
                                .background(
                                    Color.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.12),
                                    in: Capsule(style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(isSavingPlaylist)
                        }
                        .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))

                        if let savedBanner {
                            Label(savedBanner, systemImage: "checkmark.circle.fill")
                                .font(.footnote)
                                .foregroundStyle(.green)
                        }
                    } header: {
                        Text("精选结果 · \(result.tracks.count) 首")
                    }

                    Section {
                        ForEach(Array(result.tracks.enumerated()), id: \.element.id) { index, item in
                            Button {
                                playCurated(result, startingAt: index)
                            } label: {
                                HStack(spacing: 12) {
                                    LibraryArtwork(
                                        url: client.coverURL(coverArt: item.song.coverArt, size: 120),
                                        size: 44
                                    )
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.song.title)
                                            .font(.body)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text("\(item.song.artist) · \(item.reason)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("AI 氛围歌单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var canGenerate: Bool {
        !isGenerating
            && !customPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && settings.aiConfiguration != nil
    }

    private func generatePlaylist() async {
        guard let config = settings.aiConfiguration else {
            errorMessage = "请先在「设置 → AI 助手」填入 DeepSeek API Key。"
            return
        }
        let prompt = customPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }

        isGenerating = true
        errorMessage = nil
        savedBanner = nil
        defer { isGenerating = false }

        do {
            let songs = try await catalog.songs(for: session.albums, using: client)
            let service = DeepSeekCreativeService()
            let curated = try await service.generateMoodPlaylist(
                moodPrompt: prompt,
                catalog: songs,
                configuration: config,
                desiredCount: 14
            )
            result = curated
            AnalyticsEventStore.shared.trackUI(
                "ai_mood_playlist_generated",
                screen: "ai_mood_playlist",
                properties: ["count": "\(curated.tracks.count)"]
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func playCurated(_ curated: AIMoodPlaylistResult, startingAt index: Int) {
        let queue = curated.tracks.map { client.makeNowPlayingSong(from: $0.song) }
        guard queue.indices.contains(index) else { return }
        player.load(queue: queue, startingAt: index, autoplay: true, source: .playlist)
        AnalyticsEventStore.shared.trackUI("ai_mood_playlist_play", screen: "ai_mood_playlist")
        dismiss()
        playerPresentation.wrappedValue = true
    }

    private func saveToNavidrome(_ curated: AIMoodPlaylistResult) async {
        isSavingPlaylist = true
        savedBanner = nil
        defer { isSavingPlaylist = false }
        do {
            try await client.createPlaylist(
                name: curated.suggestedName,
                songIDs: curated.tracks.map(\.song.id)
            )
            AnalyticsEventStore.shared.trackUI("ai_mood_playlist_saved", screen: "ai_mood_playlist")
            savedBanner = "已保存「\(curated.suggestedName)」到 Navidrome 歌单"
            onPlaylistSaved?()
        } catch {
            errorMessage = "保存歌单失败：\(error.localizedDescription)"
        }
    }
}
