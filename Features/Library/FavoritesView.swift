import SwiftUI

struct FavoritesView: View {
    let client: SubsonicClient
    @Environment(FavoritesStore.self) private var favorites
    @Environment(PlayerStore.self) private var player
    @Environment(\.playerPresentation) private var playerPresentation
    @Environment(\.bottomBarClearance) private var bottomBarClearance
    @Environment(\.colorScheme) private var colorScheme
    @State private var loadRevision = 0

    var body: some View {
        List {
            if !favorites.songs.isEmpty {
                favoritesEditorialHeader
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 12, leading: 20, bottom: 16, trailing: 20))
                    .listRowBackground(Color.clear)
            }

            if let errorMessage = favorites.errorMessage,
               !favorites.songs.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "wifi.exclamationmark")
                        .foregroundStyle(.orange)
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Button("重试") { loadRevision &+= 1 }
                        .font(.footnote.weight(.semibold))
                }
                .listRowBackground(Color.clear)
            }

            if favorites.isLoading && favorites.songs.isEmpty {
                HStack {
                    Spacer()
                    ProgressView("正在载入收藏…")
                    Spacer()
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            } else if let errorMessage = favorites.errorMessage,
                      favorites.songs.isEmpty {
                ContentUnavailableView {
                    Label("无法载入收藏", systemImage: "heart.slash")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("重试") { loadRevision &+= 1 }
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            } else if favorites.songs.isEmpty {
                ContentUnavailableView {
                    Label("还没有喜欢的歌曲", systemImage: "heart")
                } description: {
                    Text("在专辑、艺人页或播放页轻点心形按钮即可收藏。")
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            } else {
                ForEach(Array(favorites.songs.enumerated()), id: \.offset) { index, song in
                    LibrarySongRow(
                        song: song,
                        artworkURL: client.coverURL(
                            coverArt: song.coverArt,
                            size: 180
                        ),
                        leadingSymbol: player.currentSong?.id == song.id ? "speaker.wave.2.fill" : nil,
                        isFavorite: true,
                        isFavoriteUpdating: favorites.isUpdating(
                            songID: song.id
                        ),
                        client: client,
                        onPlay: { play(at: index) },
                        onToggleFavorite: { toggleFavorite(song) }
                    )
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 20))
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(NaviTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
        .contentMargins(.bottom, bottomBarClearance + 16, for: .scrollContent)
        .navigationTitle("我喜欢的歌曲")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: loadRevision) {
            await favorites.refresh(using: client)
        }
        .refreshable {
            await favorites.refresh(using: client)
        }
    }

    private var favoritesEditorialHeader: some View {
        let accent = NaviTheme.accent(for: colorScheme)
        return VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [NaviTheme.warmCoral, NaviTheme.vermilion],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 176, height: 176)
                    .shadow(color: accent.opacity(0.32), radius: 22, y: 12)
                Image(systemName: "heart.fill")
                    .font(.system(size: 64, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.96))
            }

            VStack(spacing: 4) {
                Text("我喜欢的歌曲")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                Text("\(favorites.songs.count) 首珍藏曲目")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                Button {
                    play(at: 0, shuffle: false)
                } label: {
                    Label("播放", systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(accent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(NaviTheme.subtlePillSurface(for: colorScheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    play(at: 0, shuffle: true)
                } label: {
                    Label("随机播放", systemImage: "shuffle")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(accent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(NaviTheme.subtlePillSurface(for: colorScheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
    }

    private func play(at index: Int, shuffle: Bool = false) {
        guard favorites.songs.indices.contains(index) else { return }
        let queue = favorites.songs.map { client.makeNowPlayingSong(from: $0) }
        player.load(queue: queue, startingAt: index, shuffle: shuffle, source: .favorites)
        playerPresentation.wrappedValue = true
    }

    private func toggleFavorite(_ song: SubsonicSong) {
        Task {
            _ = await favorites.toggle(song: song, using: client)
        }
    }
}
