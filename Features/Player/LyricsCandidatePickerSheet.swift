import SwiftUI

/// Native iOS sheet allowing the user to compare multiple LRCLIB versions
/// (title, artist, album, duration match, lyric preview) and pick the exact
/// version they want, with cache-immune protection and one-tap restore to server lyrics.
struct LyricsCandidatePickerSheet: View {
    let song: NowPlayingSong
    let lyricsStore: NaviLyricsStore
    let onApplied: () -> Void
    let onRestored: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var candidates: [ExternalLyricsCandidate] = []
    @State private var isSearching = true
    @State private var applyingCandidateID: String?
    @State private var isRestoring = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                currentStatusSection

                if isSearching {
                    Section {
                        HStack {
                            Spacer()
                            ProgressView("正在 LRCLIB 搜索候选歌词…")
                                .padding(.vertical, 16)
                            Spacer()
                        }
                        .listRowBackground(Color.clear)
                    }
                } else if let errorMessage {
                    Section {
                        ContentUnavailableView {
                            Label("无法获取在线候选歌词", systemImage: "wifi.exclamationmark")
                        } description: {
                            Text(errorMessage)
                        } actions: {
                            Button("重试") {
                                Task { await searchCandidates() }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .listRowBackground(Color.clear)
                    }
                } else if candidates.isEmpty {
                    Section {
                        ContentUnavailableView {
                            Label("未找到在线候选版本", systemImage: "text.magnifyingglass")
                        } description: {
                            Text("LRCLIB 暂未收录《\(song.title)》的可用歌词。")
                        } actions: {
                            Button("重新搜索") {
                                Task { await searchCandidates() }
                            }
                            .buttonStyle(.bordered)
                        }
                        .listRowBackground(Color.clear)
                    }
                } else {
                    Section {
                        ForEach(Array(candidates.enumerated()), id: \.element.id) { index, candidate in
                            candidateCard(candidate, isTopMatch: index == 0)
                        }
                    } header: {
                        Text("找到 \(candidates.count) 个在线版本（当前时长 \(timeString(song.duration))）")
                    }
                }

                if lyricsStore.isUserSelectedOverride {
                    Section {
                        Button(role: .destructive) {
                            Task { await restoreOriginal() }
                        } label: {
                            HStack {
                                Spacer()
                                if isRestoring {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Text("恢复服务器原歌词")
                                }
                                Spacer()
                            }
                        }
                        .disabled(isRestoring || applyingCandidateID != nil)
                    } footer: {
                        Text("清除本曲手动选定的在线版本，并重新从 Navidrome 服务器读取原歌词。")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("挑选在线歌词版本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task(id: song.id) {
                await searchCandidates()
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var currentStatusSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(currentSourceText)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    if lyricsStore.isUserSelectedOverride {
                        Text("已受保护")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.green.opacity(0.16), in: Capsule())
                    }
                }

                Text("手动选定的歌词版本会保存在独立用户目录，清理本机歌词缓存时不会被误删。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        }
    }

    private var currentSourceText: String {
        if let origin = lyricsStore.lyricsOrigin {
            return "当前来源：\(origin.displayLabel)"
        }
        return "当前暂无歌词"
    }

    private func candidateCard(
        _ candidate: ExternalLyricsCandidate,
        isTopMatch: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(candidate.trackName)
                        .font(.headline)
                        .lineLimit(2)
                    Text(candidateSubtitle(candidate))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                durationBadge(for: candidate)
            }

            if !candidate.previewLines.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(candidate.previewLines, id: \.self) { line in
                        Text(line)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(uiColor: .tertiarySystemGroupedBackground))
                )
            }

            HStack(spacing: 8) {
                Label(
                    candidate.isSynced ? "含时间轴" : "纯文本",
                    systemImage: candidate.isSynced ? "clock" : "text.alignleft"
                )
                .font(.caption2.weight(.medium))
                .foregroundStyle(candidate.isSynced ? Color.accentColor : Color.secondary)

                Spacer()

                if isTopMatch {
                    Button {
                        Task { await apply(candidate) }
                    } label: {
                        applyButtonLabel(for: candidate)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(applyingCandidateID != nil || isRestoring)
                } else {
                    Button {
                        Task { await apply(candidate) }
                    } label: {
                        applyButtonLabel(for: candidate)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(applyingCandidateID != nil || isRestoring)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func applyButtonLabel(for candidate: ExternalLyricsCandidate) -> some View {
        if applyingCandidateID == candidate.id {
            ProgressView()
                .controlSize(.mini)
                .frame(minWidth: 68)
        } else {
            Text("使用此版本")
                .font(.subheadline.weight(.semibold))
        }
    }

    @ViewBuilder
    private func durationBadge(for candidate: ExternalLyricsCandidate) -> some View {
        if let candidateDuration = candidate.duration {
            let delta = song.duration > 0 ? candidateDuration - song.duration : nil
            let isExact = delta.map { abs($0) <= 2.0 } ?? false
            let deltaText: String = {
                guard let delta else { return "" }
                if abs(delta) <= 2.0 { return " · 一致" }
                return String(format: " · %+.0fs", delta)
            }()
            Text("\(timeString(candidateDuration))\(deltaText)")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(isExact ? .green : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    (isExact ? Color.green.opacity(0.16) : Color.secondary.opacity(0.14)),
                    in: Capsule()
                )
        }
    }

    private func candidateSubtitle(_ candidate: ExternalLyricsCandidate) -> String {
        [candidate.artistName, candidate.albumName]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    private func searchCandidates() async {
        isSearching = true
        errorMessage = nil
        defer { isSearching = false }
        do {
            candidates = try await lyricsStore.searchOnlineCandidates(for: song)
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func apply(_ candidate: ExternalLyricsCandidate) async {
        applyingCandidateID = candidate.id
        defer { applyingCandidateID = nil }
        let applied = await lyricsStore.applySelectedCandidate(candidate, for: song)
        if applied {
            onApplied()
            dismiss()
        }
    }

    private func restoreOriginal() async {
        isRestoring = true
        defer { isRestoring = false }
        await lyricsStore.restoreServerLyrics(for: song)
        onRestored()
        dismiss()
    }

    private func timeString(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "--:--" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
