import SwiftUI

struct PlayerView: View {
    let namespace: Namespace.ID
    @Environment(AppSettings.self) private var settings
    @Environment(PlayerStore.self) private var player
    @Environment(NavidromeSession.self) private var session
    @Environment(\.colorScheme) private var colorScheme
    @State private var lyricsStore: NaviLyricsStore?
    @State private var currentTime: TimeInterval = 0
    @State private var highlightedLyricID: LyricLine.ID?
    @State private var isScrubbing = false
    @State private var scrubTime: TimeInterval = 0
    @State private var lyricsReloadRevision = 0
    @State private var handledLyricsReloadRevision = 0
    @State private var showQueue = false

    init(namespace: Namespace.ID) {
        self.namespace = namespace
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                playerBackground
                VStack(spacing: 0) {
                    songInfo
                    lyricsArea
                    controls
                }
                // Timed lyrics are assembled from many attributed runs
                // and can report an ideal width larger than the device.
                .frame(
                    width: max(proxy.size.width - 32, 1),
                    height: proxy.size.height
                )
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
            .onChange(of: player.progress, initial: true) { _, time in
                guard !isScrubbing else { return }
                currentTime = time
                updateHighlight(at: time)
            }
            .onChange(
                of: player.currentSong?.id,
                initial: true
            ) { _, _ in
                isScrubbing = false
                currentTime = player.progress
                scrubTime = player.progress
                highlightedLyricID = nil
            }
        }
        .environment(
            \.effectiveLyricsRefreshRate,
            settings.lyricsHighFrameRateEnabled ? .standard : .efficient
        )
        .task(id: lyricsLoadRequest) {
            await loadLyrics()
        }
        .onChange(of: player.nextSong?.id, initial: true) { _, _ in
            prefetchNextLyrics()
        }
        .sheet(isPresented: $showQueue) {
            PlayerQueueView()
                .presentationDetents([.medium, .large])
        }
    }

    // MARK: 歌曲信息

    private var songInfo: some View {
        HStack(spacing: 14) {
            LibraryArtwork(
                url: player.currentSong?.artworkURL,
                size: 54
            )
            .matchedGeometryEffect(
                id: NowPlayingAnimation.artworkID,
                in: namespace
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(player.currentSong?.title ?? "未在播放")
                    .font(.title3.bold())
                    .lineLimit(1)
                Text(songSubtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)

            Button {
                showQueue = true
            } label: {
                Image(systemName: "list.bullet")
                    .font(.title3)
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.plain)
            .disabled(player.queue.isEmpty)
            .accessibilityLabel("播放队列")
        }
        .padding(.vertical, 10)
    }

    private var songSubtitle: String {
        guard let song = player.currentSong else { return "" }
        return [song.artist, song.album]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    private var playerBackground: some View {
        ZStack {
            backgroundBaseColor
            if let artworkURL = player.currentSong?.artworkURL {
                GeometryReader { geometry in
                    LibraryArtwork(
                        url: artworkURL,
                        size: max(geometry.size.width, geometry.size.height)
                    )
                    .blur(radius: 72)
                    .scaleEffect(1.25)
                    .opacity(artworkOpacity)
                    .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                }
            }
            LinearGradient(
                colors: backgroundGradientColors,
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .ignoresSafeArea()
        .clipped()
        .accessibilityHidden(true)
    }

    private var backgroundBaseColor: Color {
        colorScheme == .dark
            ? .black
            : Color(uiColor: .systemBackground)
    }

    private var artworkOpacity: Double {
        colorScheme == .dark ? 0.42 : 0.16
    }

    private var backgroundGradientColors: [Color] {
        if colorScheme == .dark {
            return [
                .black.opacity(0.22),
                .black.opacity(0.62),
                .black.opacity(0.92),
            ]
        }
        return [
            Color(uiColor: .systemBackground).opacity(0.12),
            Color(uiColor: .systemBackground).opacity(0.54),
            Color(uiColor: .systemBackground).opacity(0.9),
        ]
    }

    // MARK: 歌词区

    @ViewBuilder
    private var lyricsArea: some View {
        if player.currentSong == nil {
            ContentUnavailableView(
                "选择一首歌",
                systemImage: "text.quote",
                description: Text("从音乐库打开歌曲后显示歌词")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let lyricsStore {
            Group {
                if lyricsStore.isLoading {
                    ProgressView("正在载入歌词…")
                } else if lyricsStore.lyrics.isEmpty {
                    ContentUnavailableView {
                        Label("暂无歌词", systemImage: "quote.bubble")
                    } description: {
                        Text(lyricsStore.errorMessage ?? "当前歌曲暂无歌词")
                    } actions: {
                        Button("重试") { lyricsReloadRevision &+= 1 }
                            .buttonStyle(.bordered)
                    }
                } else {
                    AppleMusicLyricsView(
                        lyrics: lyricsStore.lyrics,
                        errorMessage: lyricsStore.errorMessage,
                        highlightedLyricID: highlightedLyricID,
                        isActive: player.isPlaying,
                        isInterfaceHidden: false,
                        bottomOverlayHeight: 0,
                        onInterfaceInteraction: {},
                        onInterfaceVisibilityChange: { _ in },
                        onInitialFocusPrepared: {}
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ProgressView("正在准备歌词…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: 控制

    private var controls: some View {
        VStack(spacing: 10) {
            if let errorMessage = player.playbackErrorMessage {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(errorMessage)
                        .font(.footnote)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Button("重试") { player.retryPlayback() }
                        .font(.footnote.weight(.semibold))
                        .frame(minHeight: 44)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
            } else if player.isRestoringPlayback {
                Label("正在恢复播放位置…", systemImage: "clock.arrow.circlepath")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Slider(
                value: progressBinding,
                in: 0...max(player.duration, 1),
                onEditingChanged: handleScrubbing
            )
            .tint(colorScheme == .dark ? .white : .accentColor)
            .disabled(player.currentSong == nil || player.duration <= 0)
            .accessibilityLabel("播放进度")
            .accessibilityValue(timeString(displayedTime))

            HStack {
                Text(timeString(displayedTime))
                Spacer()
                Text(player.duration > 0 ? "−\(timeString(max(player.duration - displayedTime, 0)))" : "--:--")
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(
                colorScheme == .dark
                    ? Color.white.opacity(0.68)
                    : Color.secondary
            )

            HStack(spacing: 0) {
                playbackModeButton(
                    systemImage: "shuffle",
                    isActive: player.isShuffleEnabled,
                    accessibilityLabel: player.isShuffleEnabled ? "随机播放：开启" : "随机播放：关闭"
                ) {
                    player.toggleShuffle()
                }

                Spacer(minLength: 8)

                Button {
                    player.playPrevious()
                } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.title2)
                        .frame(width: 44, height: 44)
                }
                .disabled(!player.canPlayPrevious)
                .accessibilityLabel("上一首")

                Spacer(minLength: 8)

                Button {
                    player.togglePlayPause()
                } label: {
                    ZStack {
                        Image(
                            systemName: player.isPlaying
                                ? "pause.circle.fill"
                                : "play.circle.fill"
                        )
                        .font(.system(size: 58))
                        if player.isBuffering || player.isRestoringPlayback {
                            Circle()
                                .fill(
                                    colorScheme == .dark
                                        ? Color.black.opacity(0.48)
                                        : Color.white.opacity(0.72)
                                )
                                .frame(width: 44, height: 44)
                            ProgressView()
                                .tint(
                                    colorScheme == .dark
                                        ? .white
                                        : .accentColor
                                )
                        }
                    }
                }
                .disabled(!player.canTogglePlayback)
                .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
                .accessibilityValue(player.isRestoringPlayback ? "正在恢复播放位置" : (player.isBuffering ? "正在缓冲" : ""))

                Spacer(minLength: 8)

                Button {
                    player.playNext()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.title2)
                        .frame(width: 44, height: 44)
                }
                .disabled(!player.canPlayNext)
                .accessibilityLabel("下一首")

                Spacer(minLength: 8)

                playbackModeButton(
                    systemImage: player.repeatMode.systemImage,
                    isActive: player.repeatMode.isActive,
                    accessibilityLabel: player.repeatMode.accessibilityLabel
                ) {
                    player.cycleRepeatMode()
                }
            }
            .padding(.horizontal, 4)
            .buttonStyle(.plain)
        }
        .padding(.vertical, 14)
    }

    private func playbackModeButton(
        systemImage: String,
        isActive: Bool,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 18, weight: isActive ? .semibold : .regular))
                Circle()
                    .fill(isActive ? Color.accentColor : Color.clear)
                    .frame(width: 4, height: 4)
            }
            .foregroundStyle(
                isActive
                    ? Color.accentColor
                    : (colorScheme == .dark ? Color.white.opacity(0.7) : Color.secondary)
            )
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private var progressBinding: Binding<TimeInterval> {
        Binding(
            get: { min(displayedTime, max(player.duration, 1)) },
            set: { value in
                scrubTime = value
                if isScrubbing {
                    currentTime = value
                    updateHighlight(at: value)
                }
            }
        )
    }

    private var displayedTime: TimeInterval {
        isScrubbing ? scrubTime : currentTime
    }

    private func handleScrubbing(_ editing: Bool) {
        if editing {
            scrubTime = currentTime
            isScrubbing = true
        } else {
            let target = scrubTime
            isScrubbing = false
            currentTime = target
            player.seek(to: target)
            updateHighlight(at: target)
        }
    }

    // MARK: 逻辑

    private var lyricsLoadRequest: LyricsLoadRequest {
        LyricsLoadRequest(
            songID: player.currentSong?.id,
            revision: lyricsReloadRevision
        )
    }

    private func loadLyrics() async {
        highlightedLyricID = nil
        guard let song = player.currentSong,
              let client = session.client else {
            lyricsStore = nil
            return
        }

        let forceReload = lyricsReloadRevision != handledLyricsReloadRevision
        handledLyricsReloadRevision = lyricsReloadRevision

        let store: NaviLyricsStore
        if let existing = lyricsStore,
           existing.client.connectionID == client.connectionID {
            store = existing
        } else {
            store = NaviLyricsStore(client: client)
            lyricsStore = store
        }
        await store.load(for: song, forceReload: forceReload)
        guard !Task.isCancelled,
              player.currentSong?.id == song.id else {
            return
        }
        updateHighlight(at: player.estimatedProgress())
        store.prefetch(for: player.nextSong)
    }

    private func prefetchNextLyrics() {
        guard let nextSong = player.nextSong,
              let client = session.client else {
            lyricsStore?.prefetch(for: nil)
            return
        }
        let store: NaviLyricsStore
        if let existing = lyricsStore,
           existing.client.connectionID == client.connectionID {
            store = existing
        } else {
            store = NaviLyricsStore(client: client)
            lyricsStore = store
        }
        store.prefetch(for: nextSong)
    }

    private func updateHighlight(at time: TimeInterval) {
        guard let store = lyricsStore, !store.lyrics.isEmpty else {
            highlightedLyricID = nil
            return
        }
        let current = LyricPlaybackTimeline.position(
            at: time,
            in: store.lyrics
        ).highlightedLyricID
        if highlightedLyricID != current {
            highlightedLyricID = current
        }
    }

    private func timeString(_ time: TimeInterval) -> String {
        guard time.isFinite else { return "0:00" }
        let normalized = max(time, 0)
        let minutes = Int(normalized) / 60
        let seconds = Int(normalized) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

private struct LyricsLoadRequest: Hashable {
    let songID: String?
    let revision: Int
}

private struct PlayerQueueView: View {
    @Environment(PlayerStore.self) private var player
    @Environment(NavidromeSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var showSaveQueue = false

    private var currentIndex: Int? {
        guard let queueIndex = player.queueIndex,
              player.queue.indices.contains(queueIndex) else {
            return nil
        }
        return queueIndex
    }

    private var previousIndices: [Int] {
        guard let currentIndex else { return [] }
        return Array(0..<currentIndex)
    }

    private var upcomingIndices: [Int] {
        guard let currentIndex else { return [] }
        return Array((currentIndex + 1)..<player.queue.count)
    }

    var body: some View {
        NavigationStack {
            Group {
                if player.queue.isEmpty {
                    ContentUnavailableView(
                        "播放队列为空",
                        systemImage: "list.bullet"
                    )
                } else {
                    List {
                        if let currentIndex {
                            Section {
                                HStack(spacing: 12) {
                                    Button {
                                        player.toggleShuffle()
                                    } label: {
                                        Label(
                                            player.isShuffleEnabled ? "随机：开" : "随机播放",
                                            systemImage: "shuffle"
                                        )
                                        .font(.subheadline.weight(.medium))
                                        .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(player.isShuffleEnabled ? .accentColor : .secondary)

                                    Button {
                                        player.cycleRepeatMode()
                                    } label: {
                                        Label(
                                            repeatButtonTitle,
                                            systemImage: player.repeatMode.systemImage
                                        )
                                        .font(.subheadline.weight(.medium))
                                        .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(player.repeatMode.isActive ? .accentColor : .secondary)
                                }
                                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                                .listRowBackground(Color.clear)
                                .moveDisabled(true)
                                .deleteDisabled(true)
                            }

                            Section("正在播放") {
                                queueRow(at: currentIndex)
                                    .moveDisabled(true)
                                    .deleteDisabled(true)
                            }

                            if !upcomingIndices.isEmpty {
                                Section("接下来 · \(upcomingIndices.count)") {
                                    ForEach(upcomingIndices, id: \.self) { index in
                                        queueRow(at: index)
                                    }
                                    .onDelete {
                                        removeItems(
                                            from: upcomingIndices,
                                            at: $0
                                        )
                                    }
                                    .onMove {
                                        moveItems(
                                            in: upcomingIndices,
                                            from: $0,
                                            to: $1
                                        )
                                    }
                                }
                            }

                            if !previousIndices.isEmpty {
                                Section("已播放 · \(previousIndices.count)") {
                                    ForEach(previousIndices, id: \.self) { index in
                                        queueRow(at: index)
                                    }
                                    .onDelete {
                                        removeItems(
                                            from: previousIndices,
                                            at: $0
                                        )
                                    }
                                    .onMove {
                                        moveItems(
                                            in: previousIndices,
                                            from: $0,
                                            to: $1
                                        )
                                    }
                                }
                            }
                        } else {
                            Section("播放队列") {
                                ForEach(player.queue.indices, id: \.self) {
                                    index in
                                    queueRow(at: index)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("播放队列")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("清空待播") {
                        player.clearUpcomingQueue()
                    }
                    .disabled(!player.canClearUpcomingQueue)
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showSaveQueue = true
                    } label: {
                        Label("保存为歌单", systemImage: "plus.square.on.square")
                    }
                    .disabled(player.queue.isEmpty || session.client == nil)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    EditButton()
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .sheet(isPresented: $showSaveQueue) {
            if let client = session.client {
                SaveQueueAsPlaylistView(
                    client: client,
                    songIDs: player.queue.map(\.id)
                )
            }
        }
    }

    private func queueRow(at index: Int) -> some View {
        let song = player.queue[index]
        return Button {
            player.playQueueItem(at: index)
            dismiss()
        } label: {
            HStack(spacing: 12) {
                if player.queueIndex == index {
                    Image(systemName: "speaker.wave.2.fill")
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 22)
                } else {
                    Text("\(index + 1)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 22)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(song.artist)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(timeString(song.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .moveDisabled(player.queueIndex == index)
        .deleteDisabled(player.queueIndex == index)
    }

    private func removeItems(from indices: [Int], at offsets: IndexSet) {
        let globalOffsets = offsets.compactMap { offset in
            indices.indices.contains(offset) ? indices[offset] : nil
        }
        player.removeQueueItems(at: IndexSet(globalOffsets))
    }

    private func moveItems(
        in indices: [Int],
        from offsets: IndexSet,
        to destination: Int
    ) {
        player.moveQueueItems(in: indices, from: offsets, to: destination)
    }

    private var repeatButtonTitle: String {
        switch player.repeatMode {
        case .off: "顺序播放"
        case .all: "列表循环"
        case .one: "单曲循环"
        }
    }

    private func timeString(_ time: TimeInterval) -> String {
        guard time.isFinite, time > 0 else { return "--:--" }
        return String(format: "%d:%02d", Int(time) / 60, Int(time) % 60)
    }
}

private struct SaveQueueAsPlaylistView: View {
    let client: SubsonicClient
    let songIDs: [String]

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var isSaving = false
    @State private var errorMessage: String?

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isSaving
            && !songIDs.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("歌单名称", text: $name)
                        .textInputAutocapitalization(.never)
                } footer: {
                    Text("将保存当前队列中的 \(songIDs.count) 首歌曲。")
                }
            }
            .navigationTitle("保存为歌单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { Task { await save() } }
                        .disabled(!canSave)
                }
            }
            .overlay {
                if isSaving {
                    ProgressView()
                        .padding(12)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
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
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "请稍后重试。")
            }
        }
        .presentationDetents([.medium])
    }

    private func save() async {
        let trimmedName = name.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !trimmedName.isEmpty, !songIDs.isEmpty, !isSaving else {
            return
        }
        isSaving = true
        defer { isSaving = false }
        do {
            try await client.createPlaylist(
                name: trimmedName,
                songIDs: songIDs
            )
            try Task.checkCancellation()
            dismiss()
        } catch is CancellationError {
            return
        } catch {
            errorMessage = "保存失败：\(error.localizedDescription)"
        }
    }
}
