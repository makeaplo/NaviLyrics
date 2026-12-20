import SwiftUI

struct AIMusicInsightSheet: View {
    let target: AIMusicInsightTarget
    let artworkURL: URL?
    let accountKey: String
    var legacyAccountKey: String? = nil
    var onInsightReady: ((AIMusicInsight) -> Void)? = nil

    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var insight: AIMusicInsight?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var loadedFromCache = false

    private let service: any AIMusicService = DeepSeekService()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    headerCard

                    if isLoading {
                        VStack(spacing: 12) {
                            ProgressView()
                            Text("正在生成音乐赏析…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                    } else if let errorMessage {
                        ContentUnavailableView {
                            Label("无法生成 AI 赏析", systemImage: "sparkles")
                        } description: {
                            Text(errorMessage)
                        } actions: {
                            if settings.aiConfiguration != nil {
                                Button("重试") {
                                    Task { await load(forceRegenerate: true) }
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                        .padding(.top, 12)
                    } else if let insight {
                        if !insight.tags.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(insight.tags, id: \.self) { tag in
                                        Text(tag)
                                            .font(.caption.weight(.medium))
                                            .padding(.horizontal, 11)
                                            .padding(.vertical, 5)
                                            .background(NaviTheme.subtlePillSurface(for: colorScheme), in: Capsule())
                                            .foregroundStyle(NaviTheme.accent(for: colorScheme))
                                    }
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 22) {
                            if !insight.objectiveNotes.isEmpty {
                                editorialSection(
                                    eyebrow: "背景与档案",
                                    bodyText: insight.objectiveNotes
                                )
                            }

                            if !insight.subjectiveNotes.isEmpty {
                                if !insight.objectiveNotes.isEmpty {
                                    Divider().opacity(0.45)
                                }
                                editorialSection(
                                    eyebrow: "乐评赏析",
                                    bodyText: insight.subjectiveNotes
                                )
                            }

                            if !insight.listeningMood.isEmpty {
                                if !insight.objectiveNotes.isEmpty || !insight.subjectiveNotes.isEmpty {
                                    Divider().opacity(0.45)
                                }
                                editorialSection(
                                    eyebrow: "聆听氛围",
                                    bodyText: insight.listeningMood
                                )
                            }
                        }
                        .padding(.top, 4)

                        Text(loadedFromCache ? "唱片内页 · 已保存" : "唱片内页 · 刚刚生成")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 12)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .background(NaviTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
            .navigationTitle(target.navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if insight != nil, settings.aiConfiguration != nil {
                        Button {
                            Task { await load(forceRegenerate: true) }
                        } label: {
                            Label("重新生成", systemImage: "arrow.clockwise")
                        }
                        .disabled(isLoading)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                await load(forceRegenerate: false)
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var headerCard: some View {
        HStack(spacing: 14) {
            LibraryArtwork(url: artworkURL, size: 64)
                .shadow(color: .black.opacity(0.16), radius: 10, y: 5)
            VStack(alignment: .leading, spacing: 4) {
                Text(target.displayTitle)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))
                    .lineLimit(2)
                if !target.displaySubtitle.isEmpty {
                    Text(target.displaySubtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.bottom, 4)
    }

    private func editorialSection(
        eyebrow: String,
        bodyText: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(eyebrow)
                .font(.caption.weight(.semibold))
                .tracking(0.8)
                .foregroundStyle(NaviTheme.accent(for: colorScheme))
            Text(bodyText)
                .font(.body)
                .foregroundStyle(NaviTheme.primaryInk(for: colorScheme).opacity(0.92))
                .lineSpacing(6)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func load(forceRegenerate: Bool) async {
        if !forceRegenerate,
           let cached = AIMusicInsightCache.shared.load(
               accountKey: accountKey,
               legacyAccountKey: legacyAccountKey,
               targetKey: target.cacheKey
           ) {
            insight = cached
            loadedFromCache = true
            errorMessage = nil
            AIMusicInsightCache.shared.ensureIndexed(
                target: target,
                insight: cached,
                accountKey: accountKey,
                model: settings.aiModel
            )
            onInsightReady?(cached)
            return
        }

        guard let configuration = settings.aiConfiguration else {
            errorMessage = "尚未开启 AI 助手，请前往「个人中心 → AI 赏析与意境翻译」完成配置后即可生成赏析。"
            return
        }

        isLoading = true
        errorMessage = nil
        loadedFromCache = false
        defer { isLoading = false }

        do {
            let generated = try await service.generateInsight(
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
            onInsightReady?(generated)
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Compact inline preview card for ArtistView / AlbumView that surfaces cached
/// AI notes immediately and offers an explicit on-demand trigger when uncached.
struct AIMusicInsightPreviewCard: View {
    let title: String
    let emptyPrompt: String
    let unconfiguredPrompt: String
    let insight: AIMusicInsight?
    let isAIConfigured: Bool
    var isLoading: Bool = false
    var compactExpandable: Bool = false
    var preferListeningPreview: Bool = false
    let onTap: () -> Void

    @State private var isExpanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if compactExpandable, let insight {
                compactExpandableCard(insight)
            } else {
                Button(action: onTap) {
                    standardCardContent
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func compactExpandableCard(_ insight: AIMusicInsight) -> some View {
        let leadText: String = {
            if preferListeningPreview {
                return insight.subjectiveNotes.isEmpty
                    ? insight.objectiveNotes
                    : insight.subjectiveNotes
            }
            return insight.objectiveNotes.isEmpty
                ? insight.subjectiveNotes
                : insight.objectiveNotes
        }()
        let secondaryText: String = {
            if preferListeningPreview {
                return insight.subjectiveNotes.isEmpty ? "" : insight.objectiveNotes
            }
            return insight.objectiveNotes.isEmpty ? "" : insight.subjectiveNotes
        }()

        return VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
                    isExpanded.toggle()
                }
            } label: {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        Label(title, systemImage: "sparkles")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tint)
                        Spacer(minLength: 8)
                        HStack(spacing: 3) {
                            Text(isExpanded ? "收起" : "展开")
                                .font(.caption)
                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(.secondary)
                    }

                    if !leadText.isEmpty {
                        Text(leadText)
                            .font(.subheadline)
                            .foregroundStyle(.primary.opacity(0.92))
                            .lineLimit(isExpanded ? nil : 2)
                            .lineSpacing(3.5)
                            .multilineTextAlignment(.leading)
                    }

                    if isExpanded, !secondaryText.isEmpty {
                        Text(secondaryText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineSpacing(3)
                            .multilineTextAlignment(.leading)
                            .padding(.top, 2)
                    }

                    if isExpanded, !insight.tags.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(Array(insight.tags.prefix(4)), id: \.self) { tag in
                                Text(tag)
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(.tint.opacity(0.12), in: Capsule())
                                    .foregroundStyle(.tint)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            if isExpanded {
                HStack {
                    if !insight.listeningMood.isEmpty {
                        Text(insight.listeningMood)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    Button(action: onTap) {
                        HStack(spacing: 2) {
                            Text("完整导赏")
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.tint)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    private var standardCardContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let insight {
                HStack(spacing: 6) {
                    Label(title, systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tint)
                    Spacer(minLength: 8)
                    Text("查看完整")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }

                let preview = insight.objectiveNotes.isEmpty
                    ? insight.subjectiveNotes
                    : insight.objectiveNotes
                if !preview.isEmpty {
                    Text(preview)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        .lineSpacing(3)
                        .multilineTextAlignment(.leading)
                }

                if !insight.tags.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(Array(insight.tags.prefix(3)), id: \.self) { tag in
                            Text(tag)
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.tint.opacity(0.12), in: Capsule())
                                .foregroundStyle(.tint)
                                .lineLimit(1)
                        }
                    }
                }
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.tint)
                        .frame(width: 28, height: 28)
                        .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(
                            isLoading
                                ? "正在生成赏析…"
                                : (isAIConfigured ? emptyPrompt : unconfiguredPrompt)
                        )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }

                    Spacer(minLength: 4)

                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }
}
