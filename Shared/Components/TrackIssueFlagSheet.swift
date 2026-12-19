import SwiftUI

nonisolated enum TrackIssueCategory: String, CaseIterable, Identifiable, Sendable {
    case metadata = "metadata_error"
    case lyrics = "lyrics_error"
    case duplicate = "duplicate_track"
    case audio = "audio_defect"
    case deleteRequest = "delete_request"
    case other = "other"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .metadata: "标签错乱"
        case .lyrics: "歌词异常"
        case .duplicate: "重复歌曲"
        case .audio: "音频异常"
        case .deleteRequest: "想删除此歌"
        case .other: "其他问题"
        }
    }

    var subtitle: String {
        switch self {
        case .metadata: "歌名/歌手/专辑错乱或乱码"
        case .lyrics: "内嵌假歌词或完全对不上"
        case .duplicate: "同首歌有重复或低音质副本"
        case .audio: "杂音、残缺、整轨未分或播不了"
        case .deleteRequest: "加入待清理清单，稍后在电脑上处理"
        case .other: "自定义备注说明"
        }
    }

    var systemImage: String {
        switch self {
        case .metadata: "tag.slash"
        case .lyrics: "quote.bubble"
        case .duplicate: "doc.on.doc"
        case .audio: "waveform.badge.exclamationmark"
        case .deleteRequest: "trash"
        case .other: "ellipsis.circle"
        }
    }

    var tintColor: Color {
        switch self {
        case .metadata: .orange
        case .lyrics: .blue
        case .duplicate: .purple
        case .audio: .red
        case .deleteRequest: .red
        case .other: .gray
        }
    }
}

nonisolated struct FlaggableTrack: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval
    let suffix: String?
    let bitRate: Int?
    let artworkURL: URL?
    let progressSeconds: TimeInterval?

    init(song: NowPlayingSong, progress: TimeInterval? = nil) {
        self.id = song.id
        self.title = song.title
        self.artist = song.artist
        self.album = song.album
        self.duration = song.duration
        self.suffix = song.suffix
        self.bitRate = song.bitRate
        self.artworkURL = song.artworkURL
        self.progressSeconds = progress
    }

    @MainActor
    init(song: SubsonicSong, client: SubsonicClient) {
        self.id = song.id
        self.title = song.title
        self.artist = song.artist
        self.album = song.album
        self.duration = song.duration
        self.suffix = song.suffix
        self.bitRate = song.bitRate
        self.artworkURL = client.coverURL(coverArt: song.coverArt, size: 180)
        self.progressSeconds = nil
    }

    func buildEventProperties(
        category: TrackIssueCategory,
        note: String,
        snoozed: Bool = false
    ) -> [String: String] {
        var props: [String: String] = [
            "songID": id,
            "title": title,
            "artist": artist,
            "album": album,
            "issueType": category.rawValue,
            "issueLabel": category.title,
            "durationSeconds": String(format: "%.1f", max(duration, 0)),
        ]
        if snoozed {
            props["snoozed"] = "true"
        }
        if let suffix, !suffix.isEmpty {
            props["suffix"] = suffix
        }
        if let bitRate, bitRate > 0 {
            props["bitRate"] = "\(bitRate)"
        }
        if let progressSeconds, progressSeconds.isFinite, progressSeconds >= 0 {
            props["progressSeconds"] = String(format: "%.1f", progressSeconds)
        }
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNote.isEmpty {
            props["note"] = String(trimmedNote.prefix(240))
        }
        return props
    }
}

/// Lightweight 1-tap sheet for flagging problematic NAS songs (wrong tags, broken audio,
/// duplicates, fake embedded lyrics, or deletion requests). Pushes straight to the user's
/// self-hosted NAS analytics service so flagged files can be located by `songID` and batch-fixed.
struct TrackIssueFlagSheet: View {
    let track: FlaggableTrack
    let screen: String

    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(AnalyticsReporter.self) private var reporter
    @Environment(PlaybackBehaviorStore.self) private var behavior
    @Environment(PlayerStore.self) private var player
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    @State private var selectedCategory: TrackIssueCategory = .metadata
    @State private var note = ""
    @State private var snoozeFromRecommendations = false
    @State private var userTouchedSnoozeToggle = false
    @State private var isSubmitting = false
    @State private var resultBanner: (ok: Bool, text: String)?
    @State private var successHaptic = 0

    nonisolated static func defaultSnooze(for category: TrackIssueCategory) -> Bool {
        category == .audio || category == .deleteRequest
    }

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        LibraryArtwork(url: track.artworkURL, size: 48)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(track.title)
                                .font(.headline)
                                .lineLimit(2)
                            Text(subtitleText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if let formatLine {
                                Text(formatLine)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }

                Section {
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(TrackIssueCategory.allCases) { category in
                            let selected = selectedCategory == category
                            Button {
                                selectedCategory = category
                                if !userTouchedSnoozeToggle {
                                    snoozeFromRecommendations = Self.defaultSnooze(for: category)
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: category.systemImage)
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(selected ? .white : category.tintColor)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(category.title)
                                            .font(.subheadline.weight(.semibold))
                                            .lineLimit(1)
                                        Text(category.subtitle)
                                            .font(.caption2)
                                            .foregroundStyle(selected ? .white.opacity(0.84) : .secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .foregroundStyle(selected ? .white : .primary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 10)
                                .background(
                                    selected
                                        ? category.tintColor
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

                    TextField("补充说明（可选，例如：第 1 分 20 秒有杂音 / 应改为某专辑）", text: $note, axis: .vertical)
                        .lineLimit(2...4)

                    Toggle(isOn: Binding(
                        get: { snoozeFromRecommendations },
                        set: { newValue in
                            snoozeFromRecommendations = newValue
                            userTouchedSnoozeToggle = true
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("同时 30 天内不再自动推荐此曲")
                                .font(.subheadline)
                            Text("立即从心动与自动待播队列移除，避免反复播到问题音轨")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("选择异常类型")
                } footer: {
                    Text("标记会带上精确的歌曲 ID 与音频信息发送到你的 NAS 待处理清单，不会直接在手机上误删 NAS 原文件。")
                }

                Section {
                    Button {
                        Task { await submitFlag() }
                    } label: {
                        HStack(spacing: 8) {
                            if isSubmitting {
                                ProgressView().tint(.white)
                            } else {
                                Image(systemName: "flag.fill")
                            }
                            Text(isSubmitting ? "正在发送到 NAS 清单…" : "标记并上报到 NAS")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(selectedCategory.tintColor, in: Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(isSubmitting)
                    .listRowInsets(EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14))

                    if let resultBanner {
                        Label(
                            resultBanner.text,
                            systemImage: resultBanner.ok ? "checkmark.circle.fill" : "clock.arrow.circlepath"
                        )
                        .font(.footnote)
                        .foregroundStyle(resultBanner.ok ? .green : .orange)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("标记异常歌曲")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .sensoryFeedback(.success, trigger: successHaptic)
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var subtitleText: String {
        [track.artist, track.album]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    private var formatLine: String? {
        var parts: [String] = []
        if let suffix = track.suffix, !suffix.isEmpty {
            parts.append(suffix.uppercased())
        }
        if let bitRate = track.bitRate, bitRate > 0 {
            parts.append("\(bitRate) kbps")
        }
        if let progress = track.progressSeconds, progress > 0 {
            let m = Int(progress) / 60
            let s = Int(progress) % 60
            parts.append(String(format: "位置 %d:%02d", m, s))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func submitFlag() async {
        isSubmitting = true
        defer { isSubmitting = false }

        let shouldSnooze = snoozeFromRecommendations
        if shouldSnooze {
            behavior.setSnoozed(true, songID: track.id)
            player.removeAutomaticUpcoming(songID: track.id)
        }

        let props = track.buildEventProperties(
            category: selectedCategory,
            note: note,
            snoozed: shouldSnooze
        )
        AnalyticsEventStore.shared.trackUI("track_issue_flag", screen: screen, properties: props)
        AnalyticsEventStore.shared.persistNow()

        let result = await reporter.uploadIfEligible(
            settings: settings,
            activeServerURL: session.client?.baseURL.absoluteString,
            isDemoMode: session.isDemoMode,
            trigger: "track_issue_flag",
            includeAllDiagnostics: false,
            force: true
        )
        successHaptic &+= 1
        let snoozeSuffix = shouldSnooze ? "，并已屏蔽自动推荐 30 天" : ""
        switch result {
        case .success:
            if reporter.lastServerSupportsTrackIssues {
                resultBanner = (true, "已记录并写入 NAS 待处理清单\(snoozeSuffix)")
                try? await Task.sleep(for: .milliseconds(700))
                dismiss()
            } else {
                resultBanner = (false, "已上报到 NAS 日志\(snoozeSuffix)，待处理清单需重启统计容器后生效")
            }
        case .failed, .skipped:
            resultBanner = (false, "已暂存在本机\(snoozeSuffix)，连上家里 NAS 后会自动同步")
            try? await Task.sleep(for: .milliseconds(950))
            dismiss()
        }
    }
}
