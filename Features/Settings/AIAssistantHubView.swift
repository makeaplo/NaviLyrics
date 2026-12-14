import SwiftUI
import UIKit

/// Comprehensive DeepSeek AI Music Assistant Hub inside Personal Center:
/// 1. One-Click 4-Layer Auto AI Batch Enrichment (Artists / Albums / Songs / Foreign Lyrics)
/// 2. Four Independent Auto-Enrichment Toggles (1A defaults: all ON) + Radio Tagging
/// 3. Transparent AI Generation Records Browser (browse, reread, delete by item/category)
/// 4. Collapsible DeepSeek API & Model Configuration
struct AIAssistantHubView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(LibrarySongCatalogStore.self) private var catalog
    @Environment(FavoritesStore.self) private var favorites
    @Environment(ListeningHistoryStore.self) private var history
    @Environment(AIBatchEnrichmentCoordinator.self) private var batchCoordinator
    @Environment(\.colorScheme) private var colorScheme

    @State private var showStartBatchConfirmation = false
    @State private var insightCounts: [AIMusicInsightKind: Int] = [:]
    @State private var totalInsightCount = 0
    @State private var translationCount = 0
    @State private var radioTagCount = 0
    @State private var radioBatchesToday = 0

    private var accountKey: String {
        guard let client = session.client, !session.isDemoMode else { return "" }
        return NaviLyricsStore.accountCacheKey(for: client)
    }

    var body: some View {
        @Bindable var settings = settings
        return Form {
            // 1. Master Switch & Service Status Card
            Section {
                Toggle("启用 DeepSeek AI 能力", isOn: $settings.aiEnabled)

                if settings.aiEnabled {
                    NavigationLink {
                        DeepSeekConfigSettingsView()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: settings.aiConfiguration != nil ? "checkmark.seal.fill" : "key.fill")
                                .font(.title3)
                                .foregroundStyle(settings.aiConfiguration != nil ? .green : .orange)
                                .frame(width: 28)

                            VStack(alignment: .leading, spacing: 2) {
                                Text("API 与模型配置")
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Text(
                                    settings.aiConfiguration != nil
                                        ? "已就绪 · \(settings.aiModel)"
                                        : "待填入 DeepSeek API Key"
                                )
                                .font(.caption)
                                .foregroundStyle(settings.aiConfiguration != nil ? Color.secondary : Color.orange)
                            }
                        }
                    }
                }
            } footer: {
                Text("API Key 仅保存在本机系统 Keychain，所有生成结果均永久缓存在本机，同一条内容绝不重复消耗额度。")
            }

            if settings.aiEnabled {
                // 2. One-Click 4-Layer Batch AI Enrichment
                batchEnrichmentSection

                // 3. Four-Layer Independent Auto Triggers
                Section {
                    Toggle(isOn: $settings.aiAutoTranslateLyrics) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("外语歌词自动翻译")
                            Text("播放外语歌且无中文译文时自动逐行意境翻译")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if settings.aiAutoTranslateLyrics && !settings.lyricsTranslationEnabled {
                        HStack(spacing: 10) {
                            Label("「显示译文」当前已关闭，自动翻译暂不会触发", systemImage: "info.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Spacer()
                            Button("开启") {
                                settings.lyricsTranslationEnabled = true
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }

                    Toggle(isOn: $settings.aiAutoSongInsight) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("播放页自动生成歌曲赏析")
                            Text("切换到封面聚焦页时自动补全歌曲标签与导赏")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: $settings.aiAutoAlbumInsight) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("打开专辑页自动生成导赏")
                            Text("浏览尚未分析的专辑时自动补全创作背景与编曲特点")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: $settings.aiAutoArtistInsight) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("打开歌手页自动生成艺人档案")
                            Text("浏览尚未分析的音乐人时自动补全简介与风格脉络")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: $settings.aiRadioAnalysis) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("后台补充心动氛围标签")
                            Text("Wi-Fi 下每日最多 2 批（每批 12 首）· 今日 \(radioBatchesToday)/2 批 · 已分析 \(radioTagCount) 首")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("自动触发开关")
                } footer: {
                    Text("以上 4 个维度相互独立；关闭某一项自动开关后，仍可随时在页面内手动点击生成，已有缓存不受影响。")
                }

                // 4. Transparent AI Records Browser
                Section {
                    NavigationLink {
                        AIRecordsBrowserView(accountKey: accountKey)
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Label("查看 AI 生成记录", systemImage: "doc.text.magnifyingglass")
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Text("\(totalInsightCount + translationCount) 条")
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }

                            HStack(spacing: 8) {
                                recordMiniPill("歌手", count: insightCounts[.artist, default: 0])
                                recordMiniPill("专辑", count: insightCounts[.album, default: 0])
                                recordMiniPill("歌曲", count: insightCounts[.song, default: 0])
                                recordMiniPill("译文", count: translationCount)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .disabled(accountKey.isEmpty)

                    if radioTagCount > 0 {
                        Button("清除后台氛围标签缓存（\(radioTagCount) 首）", role: .destructive) {
                            RadioTagStore.shared.clearCurrentAccount()
                            refreshRecordCounts()
                        }
                    }
                } header: {
                    Text("生成记录与本地缓存")
                } footer: {
                    Text("可按歌手、专辑、歌曲、歌单、歌词翻译分类查阅已生成内容，支持重读全文或滑动单条删除后重新生成。")
                }
            }
        }
        .navigationTitle("AI 音乐助手")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            refreshRecordCounts()
        }
        .task(id: "\(session.activeLibraryIdentifier)|\(session.albums.count)") {
            await batchCoordinator.refreshCoverage(session: session, catalog: catalog)
            refreshRecordCounts()
        }
        .onChange(of: batchCoordinator.generatedCount) { _, _ in
            refreshRecordCounts()
        }
        .onChange(of: batchCoordinator.state) { _, _ in
            refreshRecordCounts()
        }
        .confirmationDialog(
            "开始一键自动 AI 补全？",
            isPresented: $showStartBatchConfirmation,
            titleVisibility: .visible
        ) {
            Button("开始补全") {
                batchCoordinator.start(
                    session: session,
                    catalog: catalog,
                    favorites: favorites,
                    history: history,
                    settings: settings
                )
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(startConfirmationMessage)
        }
    }

    // MARK: - Batch Enrichment Section

    @ViewBuilder
    private var batchEnrichmentSection: some View {
        let accent = NaviTheme.accent(for: colorScheme)
        Section {
            if session.isDemoMode || session.client == nil {
                Text("连接真实 Navidrome 曲库后即可使用四层一键自动 AI 补全。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                // Live Progress Banner when running, preparing, paused, completed or errored
                if batchCoordinator.state != .idle {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            if batchCoordinator.isActive {
                                ProgressView().controlSize(.small)
                            } else if case .completed = batchCoordinator.state {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            } else if case .stoppedWithError = batchCoordinator.state {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                            } else {
                                Image(systemName: "pause.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            Text(batchStatusHeadline)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Spacer()
                            if batchCoordinator.totalPlannedCount > 0 {
                                Text("\(batchCoordinator.processedCount)/\(batchCoordinator.totalPlannedCount)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if batchCoordinator.totalPlannedCount > 0 {
                            ProgressView(value: batchCoordinator.progressFraction)
                                .tint(accent)
                        }

                        if !batchCoordinator.currentItemTitle.isEmpty,
                           let layer = batchCoordinator.currentLayer {
                            Text("正在处理\(layer.shortTitle)：\(batchCoordinator.currentItemTitle)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else if let notice = batchCoordinator.lastNotice {
                            Text(notice)
                                .font(.caption)
                                .foregroundStyle(
                                    isBatchErrorState ? Color.orange : Color.secondary
                                )
                        }

                        if batchCoordinator.generatedCount > 0
                            || batchCoordinator.skippedCount > 0
                            || batchCoordinator.failedCount > 0 {
                            HStack(spacing: 12) {
                                Text("新增 \(batchCoordinator.generatedCount)")
                                    .foregroundStyle(.green)
                                Text("跳过 \(batchCoordinator.skippedCount)")
                                    .foregroundStyle(.secondary)
                                if batchCoordinator.failedCount > 0 {
                                    Text("失败 \(batchCoordinator.failedCount)")
                                        .foregroundStyle(.orange)
                                }
                            }
                            .font(.caption2.monospacedDigit())
                        }
                    }
                    .padding(.vertical, 4)
                }

                // Four selectable layers with live coverage bars
                ForEach(AIBatchLayer.ordered) { layer in
                    let isSelected = batchCoordinator.selectedLayers.contains(layer)
                    let cov = batchCoordinator.coverage[layer]
                    Button {
                        batchCoordinator.toggleLayer(layer)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(isSelected ? accent : Color.secondary.opacity(0.45))

                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Image(systemName: layer.systemImage)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Text(layer.title)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if let cov {
                                        Text(coverageLabel(cov))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(cov.remaining == 0 && cov.total > 0 ? Color.green : Color.secondary)
                                    } else if batchCoordinator.isRefreshingCoverage {
                                        ProgressView().controlSize(.mini)
                                    }
                                }
                                Text(layer.subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)

                                if let cov, cov.total > 0 {
                                    ProgressView(value: cov.fraction)
                                        .tint(cov.remaining == 0 ? .green : accent.opacity(0.85))
                                }
                            }
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(batchCoordinator.isActive)
                }

                // Primary Batch Controls
                if batchCoordinator.isActive {
                    HStack(spacing: 12) {
                        Button {
                            batchCoordinator.pause()
                        } label: {
                            Label("暂停补全", systemImage: "pause.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)

                        Button(role: .destructive) {
                            batchCoordinator.stop()
                        } label: {
                            Label("停止", systemImage: "stop.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.vertical, 2)
                } else {
                    Button {
                        showStartBatchConfirmation = true
                    } label: {
                        HStack {
                            Spacer()
                            Label(
                                batchCoordinator.state == .paused
                                    ? "继续一键 AI 补全"
                                    : "一键自动 AI 补全所选维度",
                                systemImage: "sparkles"
                            )
                            .font(.subheadline.weight(.semibold))
                            Spacer()
                        }
                    }
                    .disabled(
                        settings.aiConfiguration == nil
                            || batchCoordinator.selectedLayers.isEmpty
                            || (batchCoordinator.selectedRemainingEstimate == 0 && !batchCoordinator.coverage.isEmpty)
                    )
                }
            }
        } header: {
            HStack {
                Text("一键自动 AI 补全（四层）")
                Spacer()
                if !batchCoordinator.isActive, !session.isDemoMode, session.client != nil {
                    Button("刷新盘点") {
                        Task {
                            await batchCoordinator.refreshCoverage(session: session, catalog: catalog)
                            refreshRecordCounts()
                        }
                    }
                    .font(.caption.weight(.medium))
                    .disabled(batchCoordinator.isRefreshingCoverage)
                }
            }
        } footer: {
            Text("按「歌手 → 专辑 → 歌曲 → 外语歌词」依次补全，优先处理红心收藏与本机常听；每完成 1 条立即落盘支持断点续传，关闭个人中心后仍在后台继续执行。中文歌与已有译文自动跳过、不消耗额度。")
        }
    }

    private var batchStatusHeadline: String {
        switch batchCoordinator.state {
        case .idle: "就绪"
        case let .preparing(text): text
        case .running: "正在一键补全（可关闭页面，后台持续运行）"
        case .paused: "补全已暂停"
        case .completed: "本轮一键补全已完成"
        case .stoppedWithError: "补全已自动停止"
        }
    }

    private var isBatchErrorState: Bool {
        if case .stoppedWithError = batchCoordinator.state { return true }
        return false
    }

    private func coverageLabel(_ cov: AIBatchLayerCoverage) -> String {
        if cov.total == 0 { return "0 / 0" }
        if cov.layer == .lyrics, cov.skipped > 0 {
            return "译 \(cov.completed) · 跳过 \(cov.skipped) / \(cov.total)"
        }
        return "\(cov.completed) / \(cov.total)"
    }

    private var startConfirmationMessage: String {
        let layerNames = AIBatchLayer.ordered
            .filter { batchCoordinator.selectedLayers.contains($0) }
            .map(\.shortTitle)
            .joined(separator: "、")
        let remaining = batchCoordinator.selectedRemainingEstimate
        let done = batchCoordinator.selectedCompletedCount
        var parts = [
            "将按顺序补全：\(layerNames)（待处理约 \(remaining) 项，已缓存 \(done) 项将自动跳过）。",
            "模型：\(settings.aiModel)，请求会产生对应的 DeepSeek API 费用，途中可随时暂停。"
        ]
        if NetworkPathMonitor.shared.isCellular {
            parts.append("提示：当前处于蜂窝网络，建议在 Wi-Fi 下执行大批量补全。")
        }
        return parts.joined(separator: "\n")
    }

    private func recordMiniPill(_ title: String, count: Int) -> some View {
        Text("\(title) \(count)")
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
            )
    }

    private func refreshRecordCounts() {
        let key = accountKey
        if !key.isEmpty {
            insightCounts = AIMusicInsightCache.shared.countsByKind(accountKey: key)
            totalInsightCount = AIMusicInsightCache.shared.cachedCount(accountKey: key)
            translationCount = AITranslationRecordStore.shared.translatedCount(accountKey: key)
        } else {
            insightCounts = [:]
            totalInsightCount = 0
            translationCount = 0
        }
        if !session.isDemoMode {
            RadioTagStore.shared.activate(
                account: session.activeLibraryIdentifier,
                configuration: settings.aiConfiguration
            )
            radioTagCount = RadioTagStore.shared.cachedTagCount
            radioBatchesToday = RadioTagStore.shared.dailyBatchesUsed()
        } else {
            radioTagCount = 0
            radioBatchesToday = 0
        }
    }
}

// MARK: - DeepSeek API & Model Configuration (Level 3)

struct DeepSeekConfigSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @State private var isTestingAI = false
    @State private var aiConnectionMessage: String?
    @State private var aiConnectionSucceeded = false

    var body: some View {
        @Bindable var settings = settings
        return Form {
            Section {
                HStack(spacing: 8) {
                    SecureField("DeepSeek API Key (sk-...)", text: $settings.aiAPIKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textContentType(.password)
                        .onChange(of: settings.aiAPIKey) { _, _ in
                            aiConnectionMessage = nil
                        }

                    Button("粘贴") {
                        if let pasted = UIPasteboard.general.string?
                            .trimmingCharacters(in: .whitespacesAndNewlines),
                           !pasted.isEmpty {
                            settings.aiAPIKey = pasted
                            aiConnectionMessage = nil
                        }
                    }
                    .font(.footnote.weight(.medium))
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if !settings.aiAPIKey.isEmpty {
                        Button("清除", role: .destructive) {
                            settings.aiAPIKey = ""
                            aiConnectionMessage = nil
                        }
                        .font(.footnote)
                        .buttonStyle(.borderless)
                    }
                }

                LabeledContent("接口地址") {
                    TextField(AIConfiguration.defaultBaseURL, text: $settings.aiBaseURL)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .foregroundStyle(.secondary)
                        .onChange(of: settings.aiBaseURL) { _, _ in
                            aiConnectionMessage = nil
                        }
                }

                Picker("预设模型", selection: aiModelPresetBinding) {
                    Text("DeepSeek V4.1 Flash（推荐）").tag(AIConfiguration.defaultModel)
                    Text("DeepSeek V4 Pro（深度）").tag(AIConfiguration.proModel)
                    if settings.aiModel != AIConfiguration.defaultModel
                        && settings.aiModel != AIConfiguration.proModel {
                        Text("自定义").tag("__custom__")
                    }
                }

                LabeledContent("模型 ID") {
                    TextField(AIConfiguration.defaultModel, text: $settings.aiModel)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .foregroundStyle(.secondary)
                        .onChange(of: settings.aiModel) { _, _ in
                            aiConnectionMessage = nil
                        }
                }

                Button {
                    Task { await testAIConnection() }
                } label: {
                    HStack {
                        Label("测试 DeepSeek 连接", systemImage: "sparkles")
                        Spacer()
                        if isTestingAI {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(isTestingAI || settings.aiConfiguration == nil)

                if let aiConnectionMessage {
                    Label(
                        aiConnectionMessage,
                        systemImage: aiConnectionSucceeded
                            ? "checkmark.circle.fill"
                            : "exclamationmark.triangle.fill"
                    )
                    .font(.footnote)
                    .foregroundStyle(aiConnectionSucceeded ? .green : .orange)
                }

                if settings.aiBaseURL != AIConfiguration.defaultBaseURL
                    || settings.aiModel != AIConfiguration.defaultModel {
                    Button("恢复 DeepSeek 默认参数") {
                        settings.resetAIPreferences()
                        aiConnectionMessage = nil
                    }
                }
            } header: {
                Text("DeepSeek V4 服务配置")
            } footer: {
                Text("API Key 仅保存在本机 Keychain，不会上传至 Navidrome。支持任意 OpenAI 兼容端点。")
            }
        }
        .navigationTitle("API 与模型配置")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var aiModelPresetBinding: Binding<String> {
        Binding(
            get: {
                if settings.aiModel == AIConfiguration.defaultModel
                    || settings.aiModel == AIConfiguration.proModel {
                    return settings.aiModel
                }
                return "__custom__"
            },
            set: { newValue in
                if newValue != "__custom__" {
                    settings.aiModel = newValue
                    aiConnectionMessage = nil
                }
            }
        )
    }

    private func testAIConnection() async {
        guard let configuration = settings.aiConfiguration, !isTestingAI else { return }
        isTestingAI = true
        aiConnectionMessage = nil
        defer { isTestingAI = false }
        do {
            try await DeepSeekService().testConnection(configuration: configuration)
            aiConnectionSucceeded = true
            aiConnectionMessage = "连接成功，DeepSeek 服务可用。"
        } catch is CancellationError {
            return
        } catch {
            aiConnectionSucceeded = false
            aiConnectionMessage = error.localizedDescription
        }
    }
}

// MARK: - AI Generation Records Browser (Level 3)

struct AIRecordsBrowserView: View {
    let accountKey: String

    enum RecordCategoryFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case artist = "歌手"
        case album = "专辑"
        case song = "歌曲"
        case playlist = "歌单"
        case lyrics = "歌词翻译"

        var id: String { rawValue }
    }

    @State private var selectedFilter: RecordCategoryFilter = .all
    @State private var searchText = ""
    @State private var insightRecords: [AIMusicInsightRecord] = []
    @State private var translationRecords: [AITranslationRecord] = []
    @State private var skippedLyricsCount = 0
    @State private var selectedInsightItem: (record: AIMusicInsightRecord, insight: AIMusicInsight)?
    @State private var showClearCategoryConfirmation = false

    var body: some View {
        List {
            Section {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(RecordCategoryFilter.allCases) { filter in
                            let active = selectedFilter == filter
                            Button {
                                selectedFilter = filter
                            } label: {
                                Text("\(filter.rawValue) · \(count(for: filter))")
                                    .font(.caption.weight(active ? .semibold : .medium))
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .background(
                                        Capsule(style: .continuous)
                                            .fill(active ? Color.accentColor : Color.secondary.opacity(0.14))
                                    )
                                    .foregroundStyle(active ? Color.white : Color.primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                .listRowBackground(Color.clear)
            }

            if selectedFilter == .lyrics {
                translationRowsSection
            } else if selectedFilter == .all {
                if !filteredInsights.isEmpty {
                    Section("AI 音乐赏析（\(filteredInsights.count)）") {
                        ForEach(filteredInsights) { record in
                            insightRow(record)
                        }
                    }
                }
                if !filteredTranslations.isEmpty {
                    Section("外语歌词翻译（\(filteredTranslations.count)）") {
                        ForEach(filteredTranslations) { record in
                            translationRow(record)
                        }
                    }
                }
                if filteredInsights.isEmpty && filteredTranslations.isEmpty {
                    emptyStateSection
                }
            } else {
                if filteredInsights.isEmpty {
                    emptyStateSection
                } else {
                    Section("\(selectedFilter.rawValue)记录（\(filteredInsights.count)）") {
                        ForEach(filteredInsights) { record in
                            insightRow(record)
                        }
                    }
                }
            }

            if skippedLyricsCount > 0, (selectedFilter == .all || selectedFilter == .lyrics) {
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("已跳过无需翻译曲目")
                                .font(.subheadline)
                            Text("中文歌或已有双语译文 · 零 Token 消耗")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("\(skippedLyricsCount) 首")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Button("重置跳过标记（下次重新检查）") {
                        AITranslationRecordStore.shared.clearSkipped(accountKey: accountKey)
                        reload()
                    }
                    .font(.footnote)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("AI 生成记录")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索歌手、专辑、歌曲")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if count(for: selectedFilter) > 0 {
                    Button("清空当前类", role: .destructive) {
                        showClearCategoryConfirmation = true
                    }
                    .font(.footnote)
                }
            }
        }
        .onAppear { reload() }
        .sheet(
            isPresented: Binding(
                get: { selectedInsightItem != nil },
                set: { if !$0 { selectedInsightItem = nil } }
            )
        ) {
            if let item = selectedInsightItem {
                CachedInsightDetailSheet(
                    record: item.record,
                    insight: item.insight
                ) {
                    AIMusicInsightCache.shared.remove(
                        accountKey: accountKey,
                        targetKey: item.record.targetKey
                    )
                    selectedInsightItem = nil
                    reload()
                }
            }
        }
        .confirmationDialog(
            "清空「\(selectedFilter.rawValue)」本地 AI 记录？",
            isPresented: $showClearCategoryConfirmation,
            titleVisibility: .visible
        ) {
            Button("确认清空", role: .destructive) {
                clearSelectedCategory()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清除后下次打开页面或执行一键补全时会重新生成。")
        }
    }

    @ViewBuilder
    private var translationRowsSection: some View {
        if filteredTranslations.isEmpty {
            emptyStateSection
        } else {
            Section("外语歌词翻译（\(filteredTranslations.count)）") {
                ForEach(filteredTranslations) { record in
                    translationRow(record)
                }
            }
        }
    }

    @ViewBuilder
    private var emptyStateSection: some View {
        ContentUnavailableView(
            "暂无生成记录",
            systemImage: "sparkles",
            description: Text("浏览歌曲/专辑/歌手或点击「一键自动 AI 补全」后，结果会记录在这里。")
        )
        .listRowBackground(Color.clear)
    }

    private func insightRow(_ record: AIMusicInsightRecord) -> some View {
        Button {
            if let insight = AIMusicInsightCache.shared.load(
                accountKey: accountKey,
                targetKey: record.targetKey
            ) {
                selectedInsightItem = (record, insight)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: record.kind.systemImage)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.purple)
                    .frame(width: 28, height: 28)
                    .background(Color.purple.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(record.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text([record.kind.fullTitle, record.subtitle]
                        .filter { !$0.isEmpty }
                        .joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(record.generatedAt.formatted(date: .abbreviated, time: .omitted))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                AIMusicInsightCache.shared.remove(accountKey: accountKey, targetKey: record.targetKey)
                reload()
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func translationRow(_ record: AITranslationRecord) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "character.bubble")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.blue)
                .frame(width: 28, height: 28)
                .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(record.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text([record.artist, "\(record.translatedLineCount) 行中文译文"]
                    .filter { !$0.isEmpty }
                    .joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(record.translatedAt.formatted(date: .abbreviated, time: .omitted))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                AITranslationRecordStore.shared.removeRecord(accountKey: accountKey, songID: record.songID)
                LyricsDiskCache.shared.remove(accountKey: accountKey, songID: record.songID)
                NaviLyricsStore.clearSharedCache()
                reload()
            } label: {
                Label("删除译文", systemImage: "trash")
            }
        }
    }

    private var filteredInsights: [AIMusicInsightRecord] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return insightRecords.filter { record in
            switch selectedFilter {
            case .all: break
            case .artist: guard record.kind == .artist else { return false }
            case .album: guard record.kind == .album else { return false }
            case .song: guard record.kind == .song else { return false }
            case .playlist: guard record.kind == .playlist else { return false }
            case .lyrics: return false
            }
            guard !query.isEmpty else { return true }
            return record.title.lowercased().contains(query)
                || record.subtitle.lowercased().contains(query)
        }
    }

    private var filteredTranslations: [AITranslationRecord] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return translationRecords.filter { record in
            guard !query.isEmpty else { return true }
            return record.title.lowercased().contains(query)
                || record.artist.lowercased().contains(query)
                || record.album.lowercased().contains(query)
        }
    }

    private func count(for filter: RecordCategoryFilter) -> Int {
        switch filter {
        case .all: insightRecords.count + translationRecords.count
        case .artist: insightRecords.filter { $0.kind == .artist }.count
        case .album: insightRecords.filter { $0.kind == .album }.count
        case .song: insightRecords.filter { $0.kind == .song }.count
        case .playlist: insightRecords.filter { $0.kind == .playlist }.count
        case .lyrics: translationRecords.count
        }
    }

    private func clearSelectedCategory() {
        switch selectedFilter {
        case .all:
            AIMusicInsightCache.shared.clearAccount(accountKey: accountKey)
            AITranslationRecordStore.shared.clearAccount(accountKey: accountKey)
        case .artist:
            AIMusicInsightCache.shared.removeAll(accountKey: accountKey, kind: .artist)
        case .album:
            AIMusicInsightCache.shared.removeAll(accountKey: accountKey, kind: .album)
        case .song:
            AIMusicInsightCache.shared.removeAll(accountKey: accountKey, kind: .song)
        case .playlist:
            AIMusicInsightCache.shared.removeAll(accountKey: accountKey, kind: .playlist)
        case .lyrics:
            AITranslationRecordStore.shared.clearAccount(accountKey: accountKey)
        }
        reload()
    }

    private func reload() {
        insightRecords = AIMusicInsightCache.shared.records(accountKey: accountKey)
        translationRecords = AITranslationRecordStore.shared.translatedRecords(accountKey: accountKey)
        skippedLyricsCount = AITranslationRecordStore.shared.skippedCount(accountKey: accountKey)
    }
}

private struct CachedInsightDetailSheet: View {
    let record: AIMusicInsightRecord
    let insight: AIMusicInsight
    let onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(record.title)
                            .font(.title3.bold())
                        if !record.subtitle.isEmpty {
                            Text(record.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if !insight.tags.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(insight.tags, id: \.self) { tag in
                                    Text(tag)
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(.tint.opacity(0.14), in: Capsule())
                                        .foregroundStyle(.tint)
                                }
                            }
                        }
                    }

                    if !insight.objectiveNotes.isEmpty {
                        detailBlock(title: "客观档案", systemImage: "info.circle.fill", tint: .blue, text: insight.objectiveNotes)
                    }
                    if !insight.subjectiveNotes.isEmpty {
                        detailBlock(title: "主观赏析", systemImage: "sparkles", tint: .purple, text: insight.subjectiveNotes)
                    }
                    if !insight.listeningMood.isEmpty {
                        detailBlock(title: "聆听氛围与场景", systemImage: "headphones", tint: .teal, text: insight.listeningMood)
                    }

                    Text(
                        "生成于 \(insight.generatedAt.formatted(date: .abbreviated, time: .shortened))"
                            + (record.model.map { " · \($0)" } ?? "")
                    )
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 4)
                }
                .padding(16)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(record.kind.fullTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("删除缓存", role: .destructive) {
                        onDelete()
                    }
                    .font(.footnote)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func detailBlock(title: String, systemImage: String, tint: Color, text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .lineSpacing(4)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        )
    }
}
