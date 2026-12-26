import Foundation
import SwiftUI
import UIKit

/// Unified Personal Center ("个人中心") sheet accessible from all 4 primary tabs
/// and the full-screen player menu. Uses a fixed `.large` detent so height stays
/// rock-solid when drilling into subpages.
struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(PlayerStore.self) private var player
    @Environment(ListeningHistoryStore.self) private var history
    @Environment(PlaybackBehaviorStore.self) private var behavior
    @Environment(FavoritesStore.self) private var favorites
    @Environment(PersonalizedRecommendationCache.self) private var recommendationCache
    @Environment(ScrobbleSyncStore.self) private var scrobbleSync
    @Environment(AnalyticsReporter.self) private var analyticsReporter
    @Environment(AIBatchEnrichmentCoordinator.self) private var batchCoordinator
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    @State private var showSignOutConfirmation = false
    @State private var showRecapSheet = false
    @State private var cachedLyricsCount = 0
    @State private var cachedAIInsightsCount = 0
    @State private var cachedTranslationsCount = 0
    @State private var flacCacheBytes: Int64 = 0
    @State private var versionTapCount = 0
    @State private var lastVersionTapAt: Date = .distantPast
    @State private var versionUnlockHaptic = 0
    @State private var showAnalyticsSheet = false
    @State private var versionReportToast: String?

    var body: some View {
        NavigationStack {
            List {
                // 1. Personal Profile Card + Stats + Listening Recap
                Section {
                    NavigationLink {
                        ConnectionSettingsView()
                    } label: {
                        HStack(spacing: 13) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(
                                        LinearGradient(
                                            colors: [NaviTheme.vermilion, NaviTheme.warmCoral],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        )
                                    )
                                    .frame(width: 48, height: 48)
                                Text(userInitial)
                                    .font(.title3.weight(.bold))
                                    .foregroundStyle(.white)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(session.isDemoMode ? "本地开发演示模式" : "\(settings.username) · Navidrome")
                                    .font(.headline)
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(session.isDemoMode ? Color.orange : Color.green)
                                        .frame(width: 7, height: 7)
                                    Text(
                                        session.isDemoMode
                                            ? "虚拟曲库 · 不连接 NAS"
                                            : "\(session.activeServerRouteLabel) · 连接正常"
                                    )
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                }
                            }
                        }
                        .padding(.vertical, 3)
                    }

                    // Compact 3-metric personal music summary strip
                    HStack(spacing: 0) {
                        personalStatCell(
                            value: "\(uniqueListenedTrackCount)",
                            label: "听过曲目"
                        )
                        Divider().frame(height: 24)
                        personalStatCell(
                            value: "\(favorites.songs.count)",
                            label: "红心收藏"
                        )
                        Divider().frame(height: 24)
                        personalStatCell(
                            value: "\(cachedAIInsightsCount + cachedTranslationsCount)",
                            label: "AI 档案"
                        )
                    }
                    .padding(.vertical, 4)

                    if session.client != nil {
                        Button {
                            AnalyticsEventStore.shared.trackUI("open_recap", screen: "personal_center")
                            showRecapSheet = true
                        } label: {
                            HStack(spacing: 13) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(NaviTheme.accent(for: colorScheme))
                                        .frame(width: 29, height: 29)
                                    Image(systemName: "chart.bar.fill")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.white)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("听歌报告与品味回顾")
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                    Text("周报 / 月报 · 时段画像 · 听感关键词")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                    }
                }

                // 2. Highlighted AI Music Assistant & 4-Layer One-Click Enrichment
                Section("AI 音乐助手") {
                    NavigationLink {
                        AIAssistantHubView()
                    } label: {
                        HStack(spacing: 13) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(Color.purple)
                                    .frame(width: 29, height: 29)
                                Image(systemName: "sparkles")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text("AI 赏析与意境翻译")
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Text(aiSummary)
                                    .font(.caption)
                                    .foregroundStyle(batchCoordinator.isActive ? NaviTheme.accent(for: colorScheme) : .secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            if batchCoordinator.isActive {
                                ProgressView().controlSize(.small)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                // 3. Five Clean, Non-Overlapping Preference Categories
                Section("偏好与管理") {
                    NavigationLink {
                        AppearanceAndPlayerSettingsView()
                    } label: {
                        SettingsCategoryRow(
                            title: "外观与播放器",
                            subtitle: appearanceAndPlayerSummary,
                            systemImage: "paintpalette.fill",
                            iconColor: NaviTheme.vermilion
                        )
                    }

                    NavigationLink {
                        RecommendationSettingsView()
                    } label: {
                        SettingsCategoryRow(
                            title: "推荐与心动",
                            subtitle: recommendationSummary,
                            systemImage: "waveform.path.ecg",
                            iconColor: .pink
                        )
                    }

                    NavigationLink {
                        PlaybackSettingsView()
                    } label: {
                        SettingsCategoryRow(
                            title: "播放与音质",
                            subtitle: playbackSummary,
                            systemImage: "waveform",
                            iconColor: .blue
                        )
                    }

                    NavigationLink {
                        LyricsSettingsView()
                    } label: {
                        SettingsCategoryRow(
                            title: "歌词与显示",
                            subtitle: lyricsSummary,
                            systemImage: "text.quote",
                            iconColor: .indigo
                        )
                    }

                    NavigationLink {
                        PersonalDataVaultSettingsView()
                    } label: {
                        SettingsCategoryRow(
                            title: "我的数据备份",
                            subtitle: vaultBackupSummary,
                            systemImage: "externaldrive.badge.checkmark",
                            iconColor: .teal
                        )
                    }

                    NavigationLink {
                        StorageDiagnosticsSettingsView()
                    } label: {
                        SettingsCategoryRow(
                            title: "存储与诊断",
                            subtitle: storageSummary,
                            systemImage: "internaldrive",
                            iconColor: .gray
                        )
                    }
                }

                // 4. Account Actions & Version Footer (5-tap shortcut preserved)
                Section {
                    Button("更换服务器或账号") {
                        batchCoordinator.resetForAccountSwitch()
                        player.reset()
                        session.requireSignIn()
                        dismiss()
                    }

                    Button("退出登录", role: .destructive) {
                        showSignOutConfirmation = true
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(
                            session.isDemoMode
                                ? "演示数据只保存在本次运行中；退出演示不会清除已保存的真实连接。"
                                : "更换连接会返回登录页并保留当前内容供修改；退出登录会清除账号与本机播放记录。"
                        )

                        Button {
                            handleVersionTap()
                        } label: {
                            VStack(spacing: 4) {
                                HStack(spacing: 6) {
                                    Text("NaviLyrics v\(appVersionString) (Build \(appBuildString))")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    if settings.analyticsAutoReportEnabled {
                                        Circle()
                                            .fill(Color.green.opacity(0.85))
                                            .frame(width: 6, height: 6)
                                    }
                                }
                                if let versionReportToast {
                                    Text(versionReportToast)
                                        .font(.caption2)
                                        .foregroundStyle(.blue)
                                        .multilineTextAlignment(.center)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("版本 \(appVersionString)")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("个人中心")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                refreshCounts()
            }
            .onChange(of: batchCoordinator.generatedCount) { _, _ in
                refreshCounts()
            }
            .sensoryFeedback(.success, trigger: versionUnlockHaptic)
            .sheet(isPresented: $showAnalyticsSheet) {
                AnalyticsReporterConfigSheet()
            }
            .sheet(isPresented: $showRecapSheet) {
                if let client = session.client {
                    ListeningRecapView(client: client)
                }
            }
            .confirmationDialog(
                session.isDemoMode ? "退出开发演示？" : "退出当前音乐库？",
                isPresented: $showSignOutConfirmation,
                titleVisibility: .visible
            ) {
                if session.isDemoMode {
                    Button("退出演示", role: .destructive) {
                        batchCoordinator.resetForAccountSwitch()
                        player.reset()
                        session.requireSignIn()
                        dismiss()
                    }
                } else {
                    Button("退出登录（保留本机 AI 档案与记录）") {
                        batchCoordinator.resetForAccountSwitch()
                        player.reset(clearsPersistedState: true)
                        session.signOut(settings: settings)
                        dismiss()
                    }
                    Button("退出并彻底清除本机全部数据", role: .destructive) {
                        batchCoordinator.resetForAccountSwitch()
                        if let client = session.client {
                            let accountKey = NaviLyricsStore.accountCacheKey(for: client)
                            NaviLyricsStore.clearDiskCache(for: client)
                            LosslessFLACCache.shared.clearAll()
                            AIMusicInsightCache.shared.clearAccount(accountKey: accountKey)
                            AITranslationRecordStore.shared.clearAccount(accountKey: accountKey)
                            scrobbleSync.clearPending(for: session.activeLibraryIdentifier)
                        }
                        history.clearCurrentServerHistory()
                        behavior.clearCurrentServerBehavior()
                        recommendationCache.clearCurrentAccount()
                        player.reset(clearsPersistedState: true)
                        session.signOut(settings: settings)
                        dismiss()
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text(
                    session.isDemoMode
                        ? "将返回连接页，已保存的真实服务器账号不会被清除。"
                        : "默认仅退出当前账号，本机已生成的 AI 赏析、翻译记录、自定义歌词与听歌历史都会安全保留；若选择彻底清除，这些本机数据将被永久删除。"
                )
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private func personalStatCell(value: String, label: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.headline.monospacedDigit())
                .foregroundStyle(.primary)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var uniqueListenedTrackCount: Int {
        Self.uniqueListenedTrackCount(history: history, behavior: behavior)
    }

    static func uniqueListenedTrackCount(
        history: ListeningHistoryStore,
        behavior: PlaybackBehaviorStore
    ) -> Int {
        let historyIDs = Set(history.items.map(\.id))
        let behaviorIDs = Set(behavior.items.filter(\.hasPositiveSignal).map(\.id))
        return historyIDs.union(behaviorIDs).count
    }

    private var userInitial: String {
        if session.isDemoMode { return "演" }
        let trimmed = settings.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "我" }
        return String(first).uppercased()
    }

    private var appVersionString: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.8.0"
    }

    private var appBuildString: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "17"
    }

    private var appearanceAndPlayerSummary: String {
        "\(settings.appearancePreference.shortTitle) · \(settings.playerDefaultView.title)"
    }

    private var recommendationSummary: String {
        let snoozedCount = behavior.activeSnoozedEntries().count
        let acoustic = settings.museAcousticRadioEnabled ? "智能推荐已开" : "基础推荐"
        if snoozedCount > 0 {
            return "\(acoustic) · 已屏蔽 \(snoozedCount) 首"
        }
        return acoustic
    }

    private var playbackSummary: String {
        let quality = "家里无损 · \(settings.cellularStreamingQuality.shortSummary)"
        if settings.crossfadeOption != .off {
            return "\(quality) · \(settings.crossfadeOption.shortSummary)"
        }
        return settings.scrobbleEnabled ? "\(quality) · 同步记录" : quality
    }

    private var lyricsSummary: String {
        let mode = settings.lyricsWordByWord ? "逐字高亮" : "逐行显示"
        return settings.lyricsTranslationEnabled ? "\(mode) · 显示译文" : mode
    }

    private var aiSummary: String {
        if batchCoordinator.isActive {
            let pct = Int((batchCoordinator.progressFraction * 100).rounded())
            if let layer = batchCoordinator.currentLayer {
                return "正在一键补全\(layer.shortTitle) · \(pct)%"
            }
            return "正在准备一键 AI 补全…"
        }
        guard settings.aiEnabled else { return "已关闭" }
        guard settings.aiConfiguration != nil else { return "待配置 AI 服务" }
        let total = cachedAIInsightsCount + cachedTranslationsCount
        if total > 0 {
            return "已保存 \(cachedAIInsightsCount) 条赏析 · \(cachedTranslationsCount) 首译文"
        }
        return "自动赏析与意境翻译已就绪"
    }

    private var storageSummary: String {
        let audioPart = flacCacheBytes > 0 ? "音频缓存 \(Self.formatBytes(flacCacheBytes)) · " : ""
        return "\(audioPart)歌词 \(cachedLyricsCount) 首"
    }

    private var vaultBackupSummary: String {
        let vault = PersonalDataVaultStore.shared
        if vault.isSyncing {
            return "正在备份到家里 NAS…"
        }
        if vault.isRestoring {
            return "正在从 NAS 恢复个人数据…"
        }
        if let manifest = vault.remoteManifest, manifest.hasRemoteBackup, let counts = manifest.counts {
            let localTotal = cachedAIInsightsCount + cachedTranslationsCount
            if !settings.vaultAutoBackupEnabled && localTotal == 0 && counts.aiArchiveTotal > 0 {
                return "发现云端备份（\(counts.aiArchiveTotal) 条赏析与译文）· 点此恢复"
            }
            if settings.vaultAutoBackupEnabled {
                return "自动备份已开 · 已存 \(counts.aiArchiveTotal) 条赏析与译文"
            }
            return "NAS 已存 \(counts.aiArchiveTotal) 条赏析与译文"
        }
        if settings.vaultAutoBackupEnabled {
            return "自动备份已开启 · 换机重装不丢失"
        }
        return "将 AI 赏析、歌词与听歌记录备份到家里 NAS"
    }

    private func handleVersionTap() {
        let now = Date()
        if now.timeIntervalSince(lastVersionTapAt) > 2.5 {
            versionTapCount = 0
        }
        lastVersionTapAt = now
        versionTapCount += 1
        guard versionTapCount >= 5 else { return }

        versionTapCount = 0
        versionUnlockHaptic &+= 1

        if settings.analyticsEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let suggested = AnalyticsReporter.suggestedEndpoint(from: settings.serverURL)
            if !suggested.isEmpty {
                settings.analyticsEndpointURL = suggested
            }
        }

        settings.analyticsAutoReportEnabled = true
        AnalyticsEventStore.shared.trackUI("version_5tap_report", screen: "settings")

        if AnalyticsReporter.resolvedBaseURL(
            settings: settings,
            activeServerURL: session.client?.baseURL.absoluteString
        ) != nil {
            versionReportToast = "已开启自动上报，正在上传数据与异常日志…"
            Task { @MainActor in
                let result = await analyticsReporter.uploadIfEligible(
                    settings: settings,
                    activeServerURL: session.client?.baseURL.absoluteString,
                    isDemoMode: session.isDemoMode,
                    trigger: "version_5tap",
                    includeAllDiagnostics: true,
                    force: true
                )
                switch result {
                case let .success(ui, sessions, diag):
                    versionReportToast = "上报成功：\(ui) 行为 · \(sessions) 听歌 · \(diag) 诊断日志"
                case let .failed(message):
                    versionReportToast = message
                case let .skipped(reason):
                    versionReportToast = reason
                }
            }
        }
        showAnalyticsSheet = true
    }

    private func refreshCounts() {
        flacCacheBytes = LosslessFLACCache.shared.cachedStats().totalBytes
        guard let client = session.client, !session.isDemoMode else {
            cachedLyricsCount = 0
            cachedAIInsightsCount = 0
            cachedTranslationsCount = 0
            return
        }
        let accountKey = NaviLyricsStore.accountCacheKey(for: client)
        cachedLyricsCount = LyricsDiskCache.shared.cachedCount(accountKey: accountKey)
        cachedAIInsightsCount = AIMusicInsightCache.shared.cachedCount(accountKey: accountKey)
        cachedTranslationsCount = AITranslationRecordStore.shared.translatedCount(accountKey: accountKey)
    }

    fileprivate static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private struct SettingsCategoryRow: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let iconColor: Color

    var body: some View {
        HStack(spacing: 13) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(iconColor)
                    .frame(width: 29, height: 29)
                Image(systemName: systemImage)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Level 2: 外观与播放器

private struct AppearanceAndPlayerSettingsView: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        return Form {
            Section {
                Picker("外观主题", selection: $settings.appearancePreference) {
                    ForEach(AppAppearancePreference.allCases) { mode in
                        Text(mode.shortTitle).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))
            } header: {
                Text("外观主题")
            } footer: {
                Text(settings.appearancePreference.subtitle)
            }

            Section {
                Picker("默认播放视图", selection: $settings.playerDefaultView) {
                    ForEach(PlayerDefaultViewPreference.allCases) { pref in
                        Text(pref.title).tag(pref)
                    }
                }

                Toggle("封面聚焦黑胶转盘动效", isOn: $settings.coverVinylSpinEnabled)

                Toggle("锁屏与车载显示当前歌词", isOn: $settings.lockScreenLyricsEnabled)
            } header: {
                Text("播放器体验")
            } footer: {
                Text("选择「始终封面聚焦」时不会在 15 秒后自动切回歌词；开启锁屏与车载歌词后，有同步歌词时锁屏副标题会实时显示当前这一句，间奏或无歌词时自动恢复显示歌手名。")
            }
        }
        .navigationTitle("外观与播放器")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Level 2: 推荐与心动

private struct RecommendationSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(LibrarySongCatalogStore.self) private var catalog
    @Environment(ListeningHistoryStore.self) private var history
    @Environment(PlaybackBehaviorStore.self) private var behavior
    @Environment(PersonalizedRecommendationCache.self) private var recommendationCache

    @State private var museMatchSummary: String?
    @State private var reunionMatchedCount: Int?
    @State private var showClearReunionConfirm = false
    @State private var resetRecommendationToast: String?
    private var museStore: MuseFeatureStore { MuseFeatureStore.shared }
    private var reunionStore: AppleReunionStore { AppleReunionStore.shared }

    var body: some View {
        @Bindable var settings = settings
        let snoozedEntries = behavior.activeSnoozedEntries()
        return Form {
            Section {
                Toggle("开启智能听感推荐", isOn: $settings.museAcousticRadioEnabled)
                    .disabled(session.isDemoMode)

                if !session.isDemoMode {
                    let account = session.activeLibraryIdentifier
                    let activeSnapshot = museStore.activeAccount == account ? museStore.snapshot : nil
                    if let activeSnapshot {
                        if let museMatchSummary {
                            LabeledContent("已分析曲目", value: museMatchSummary)
                        } else {
                            LabeledContent("已分析曲目", value: "\(activeSnapshot.trackCount) 首")
                        }
                        if let syncedAt = museStore.lastSyncedAt {
                            LabeledContent(
                                "上次更新",
                                value: syncedAt.formatted(date: .abbreviated, time: .shortened)
                            )
                        }
                    } else {
                        LabeledContent("曲库分析状态", value: "尚未同步")
                    }

                    Button {
                        Task {
                            _ = await museStore.syncIfEligible(
                                settings: settings,
                                activeServerURL: session.client?.baseURL.absoluteString,
                                account: account,
                                isDemoMode: session.isDemoMode,
                                force: true
                            )
                        }
                    } label: {
                        HStack {
                            Text("更新曲库分析")
                            Spacer()
                            if museStore.isSyncing {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(museStore.isSyncing || account.isEmpty)

                    if activeSnapshot != nil {
                        Button("清除本地分析缓存", role: .destructive) {
                            museStore.clearCache(for: account)
                        }
                        .disabled(museStore.isSyncing)
                    }

                    if let statusMsg = museStore.lastStatusMessage {
                        Text(statusMsg)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let errorMsg = museStore.lastErrorMessage {
                        Label(errorMsg, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            } header: {
                Text("智能听感推荐")
            } footer: {
                Text("分析曲库的节奏与情绪，让心动模式和首页推荐更懂你；切歌与筛选全程在手机本地完成，切换零等待。")
            }

            Section {
                Toggle("开启旧歌重逢", isOn: $settings.appleReunionEnabled)
                    .disabled(session.isDemoMode)

                if !session.isDemoMode {
                    let account = session.activeLibraryIdentifier
                    let activePayload = reunionStore.activeAccount == account ? reunionStore.payload : nil
                    if let activePayload, !(activePayload.entries ?? []).isEmpty {
                        if let matched = reunionMatchedCount {
                            LabeledContent("可重逢旧歌", value: "\(matched) 首未在本地播过")
                        } else {
                            LabeledContent("已导入摘要", value: "\(activePayload.entries?.count ?? 0) 首")
                        }
                        if let minD = activePayload.dateRange?.min,
                           let maxD = activePayload.dateRange?.max {
                            LabeledContent("记录时间跨度", value: "\(minD) ~ \(maxD)")
                        }
                        if let syncedAt = reunionStore.lastSyncedAt {
                            LabeledContent(
                                "上次同步",
                                value: syncedAt.formatted(date: .abbreviated, time: .shortened)
                            )
                        }
                    } else {
                        LabeledContent("历史名单状态", value: "尚未同步")
                    }

                    Button {
                        Task {
                            _ = await reunionStore.syncIfEligible(
                                settings: settings,
                                activeServerURL: session.client?.baseURL.absoluteString,
                                account: account,
                                isDemoMode: session.isDemoMode,
                                force: true
                            )
                        }
                    } label: {
                        HStack {
                            Text("从 NAS 同步旧歌名单")
                            Spacer()
                            if reunionStore.isSyncing {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(reunionStore.isSyncing || account.isEmpty)

                    if activePayload != nil {
                        Button("清除本机导入数据", role: .destructive) {
                            showClearReunionConfirm = true
                        }
                        .disabled(reunionStore.isSyncing)
                    }

                    if let statusMsg = reunionStore.lastStatusMessage {
                        Text(statusMsg)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let errorMsg = reunionStore.lastErrorMessage {
                        Label(errorMsg, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            } header: {
                Text("旧歌重逢（Apple Music 历史）")
            } footer: {
                Text("在 NAS 数据看板上传 Apple Music 播放历史后，开启开关即可在首页「为你推荐」第二页每天邂逅 3 首许久未听的旧爱。导入记录完全隔离，不修改本机播放次数、本周回顾与最常循环。")
            }

            Section {
                NavigationLink {
                    SnoozedTracksManagementView()
                } label: {
                    HStack {
                        Label("30 天不推荐列表", systemImage: "moon.zzz")
                        Spacer()
                        Text("\(snoozedEntries.count) 首")
                            .foregroundStyle(.secondary)
                    }
                }

                Button("重置首页推荐缓存") {
                    recommendationCache.clearCurrentAccount()
                    resetRecommendationToast = "已清除首页推荐缓存，返回首页将按最新听感重新生成。"
                }
                .disabled(!recommendationCache.hasCachedRecommendations)

                if let resetRecommendationToast {
                    Text(resetRecommendationToast)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("屏蔽与推荐刷新")
            } footer: {
                Text("在播放页或首页长按标记「30 天内不推荐」的歌曲会集中显示在这里，可随时恢复。")
            }
        }
        .navigationTitle("推荐与心动")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(session.activeLibraryIdentifier)|\(museStore.snapshot?.snapshotID ?? "")|\(catalog.availableSongs(for: session.activeLibraryIdentifier).count)") {
            guard !session.isDemoMode else {
                museMatchSummary = nil
                return
            }
            let account = session.activeLibraryIdentifier
            museStore.activate(account: account)
            guard let snap = museStore.snapshot else {
                museMatchSummary = nil
                return
            }
            let librarySongs = catalog.availableSongs(for: account)
            guard !librarySongs.isEmpty else {
                museMatchSummary = nil
                return
            }
            let report = await Task.detached(priority: .utility) {
                snap.matchReport(for: librarySongs)
            }.value
            museMatchSummary = "\(report.matched) / \(librarySongs.count) 首"
        }
        .onChange(of: settings.museAcousticRadioEnabled) { _, enabled in
            guard enabled, !session.isDemoMode else { return }
            let account = session.activeLibraryIdentifier
            Task {
                _ = await museStore.syncIfEligible(
                    settings: settings,
                    activeServerURL: session.client?.baseURL.absoluteString,
                    account: account,
                    isDemoMode: session.isDemoMode
                )
            }
        }
        .task(id: "\(session.activeLibraryIdentifier)|\(reunionStore.payload?.snapshotID ?? "")|\(reunionStore.stateRevision)|\(catalog.availableSongs(for: session.activeLibraryIdentifier).count)|\(history.items.count)") {
            guard !session.isDemoMode else {
                reunionMatchedCount = nil
                return
            }
            let account = session.activeLibraryIdentifier
            reunionStore.activate(account: account)
            guard let entries = reunionStore.payload?.entries, !entries.isEmpty else {
                reunionMatchedCount = nil
                return
            }
            let librarySongs = catalog.availableSongs(for: account)
            guard !librarySongs.isEmpty else {
                reunionMatchedCount = nil
                return
            }
            let localPlayed = Set(AnalyticsEventStore.shared.archivedListeningSessions.map(\.songID))
            let historyDates = Dictionary(
                history.items.map { ($0.id, $0.lastPlayedAt) },
                uniquingKeysWith: max
            )
            let importMaxDate = reunionStore.payload?.dateRange?.max
            let muted = behavior.mutedIDs()
            let rejected = reunionStore.rejectedSongIDs
            let count = await Task.detached(priority: .utility) {
                AppleReunionEngine.matchCandidates(
                    entries: entries,
                    catalogSongs: librarySongs,
                    localPlayedSongIDs: localPlayed,
                    historyLastPlayedDates: historyDates,
                    importMaxDate: importMaxDate,
                    excludedSongIDs: muted,
                    rejectedSongIDs: rejected
                ).count
            }.value
            reunionMatchedCount = count
        }
        .onChange(of: settings.appleReunionEnabled) { _, enabled in
            guard enabled, !session.isDemoMode else { return }
            let account = session.activeLibraryIdentifier
            Task {
                _ = await reunionStore.syncIfEligible(
                    settings: settings,
                    activeServerURL: session.client?.baseURL.absoluteString,
                    account: account,
                    isDemoMode: session.isDemoMode,
                    force: !reunionStore.hasImportedData
                )
            }
        }
        .confirmationDialog(
            "清除本机导入的 Apple 历史？",
            isPresented: $showClearReunionConfirm,
            titleVisibility: .visible
        ) {
            Button("确认清除", role: .destructive) {
                reunionStore.clear(for: session.activeLibraryIdentifier)
                settings.appleReunionEnabled = false
                reunionMatchedCount = nil
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅清除导入的旧歌名单与匹配状态，保留全部本机播放记录、收藏、歌单与 NAS 中的文件。")
        }
    }
}

private struct SnoozedTracksManagementView: View {
    @Environment(NavidromeSession.self) private var session
    @Environment(LibrarySongCatalogStore.self) private var catalog
    @Environment(ListeningHistoryStore.self) private var history
    @Environment(PlaybackBehaviorStore.self) private var behavior

    var body: some View {
        let entries = behavior.activeSnoozedEntries()
        let catalogByID = Dictionary(
            catalog.availableSongs(for: session.activeLibraryIdentifier).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let historyByID = Dictionary(
            history.items.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let behaviorByID = Dictionary(
            behavior.items.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        return List {
            if entries.isEmpty {
                ContentUnavailableView(
                    "暂无屏蔽歌曲",
                    systemImage: "checkmark.circle",
                    description: Text("你在首页或播放页标记「30 天内不推荐」的曲目会显示在这里。")
                )
                .listRowBackground(Color.clear)
            } else {
                Section("共 \(entries.count) 首 · 左滑或点按可恢复推荐") {
                    ForEach(entries) { entry in
                        let title = catalogByID[entry.id]?.title
                            ?? historyByID[entry.id]?.title
                            ?? behaviorByID[entry.id]?.title
                            ?? "歌曲 \(entry.id.prefix(8))"
                        let artist = catalogByID[entry.id]?.artist
                            ?? historyByID[entry.id]?.artist
                            ?? behaviorByID[entry.id]?.artist
                            ?? ""
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(title)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                Text(
                                    [artist, "剩余 \(entry.remainingDays()) 天"]
                                        .filter { !$0.isEmpty }
                                        .joined(separator: " · ")
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            }
                            Spacer()
                            Button("恢复") {
                                behavior.setSnoozed(false, songID: entry.id)
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .swipeActions(edge: .trailing) {
                            Button("恢复推荐") {
                                behavior.setSnoozed(false, songID: entry.id)
                            }
                            .tint(.green)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("30 天不推荐列表")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !entries.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("全部恢复") {
                        behavior.clearAllSnoozes()
                    }
                    .font(.footnote)
                }
            }
        }
    }
}

// MARK: - Level 2: 账号与连接通道

private struct ConnectionSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(PlayerStore.self) private var player
    @Environment(ListeningHistoryStore.self) private var history
    @Environment(PlaybackBehaviorStore.self) private var behavior
    @State private var remoteServerDraft = ""
    @State private var isProbingRoutes = false
    @State private var routeProbeMessage: String?
    @State private var companionProbeResults: [NASCompanionProbeResult] = []
    @State private var historyMergeMessage: String?

    private var activeCompanionSummary: String {
        if let kind = NASRouteManager.shared.activeCompanionRouteKind {
            return kind.title
        }
        let candidates = NASRouteManager.shared.companionCandidates(
            settings: settings,
            activeNavidromeURL: session.client?.baseURL.absoluteString
        )
        switch candidates.count {
        case 0: return "未配置"
        case 1: return "\(candidates[0].routeKind.title)（单线路）"
        default: return "内外网双线路自动切换"
        }
    }

    var body: some View {
        @Bindable var settings = settings
        return Form {
            Section {
                if session.isDemoMode {
                    Label("开发演示模式", systemImage: "hammer.fill")
                        .foregroundStyle(.orange)
                    Text("当前使用本地虚拟音乐库，不连接 NAS，不会修改真实服务器数据。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    LabeledContent("登录账号", value: settings.username)
                    LabeledContent("音乐库当前通道", value: session.activeServerRouteLabel)
                    LabeledContent("备份与声学通道", value: activeCompanionSummary)
                    Label("连接正常 · 全通道共享同一份数据", systemImage: "checkmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.green)
                }
                if !session.isDemoMode,
                   let warning = settings.credentialStorageWarning {
                    Label(warning, systemImage: "exclamationmark.shield.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            } header: {
                Text("账号身份")
            } footer: {
                if !session.isDemoMode {
                    Text("账号与网络地址已彻底解耦：修改路由器网段、换域名或在家庭内网与外网间切换，均不会分裂你的歌单、AI 赏析、翻译或备份数据。")
                }
            }

            if !session.isDemoMode {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("音乐库地址（Navidrome）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(
                            "如 http://192.168.1.10:4533",
                            text: $settings.localServerURL
                        )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("备份与声学服务地址（选填）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(
                            "留空自动用同机 :8787",
                            text: $settings.localAnalyticsEndpointURL
                        )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    }
                } header: {
                    Label("家庭内网通道（在家优先）", systemImage: "house.fill")
                } footer: {
                    Text("在家连 Wi-Fi 时优先走局域网直连，无损听歌、数据备份和声学同步速度最快。")
                }

                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("音乐库地址（Navidrome）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(
                            "如 Tailscale IP 或 https://music.example.com",
                            text: $remoteServerDraft
                        )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("备份与声学服务地址（选填）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(
                            "留空自动用同机 :8787（外网走反代时可单独填 Tailscale）",
                            text: $settings.analyticsEndpointURL
                        )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    }
                } header: {
                    Label("外网远程通道（出门自动兜底）", systemImage: "globe")
                } footer: {
                    Text("出门在 5G 或外部 Wi-Fi 下自动切换到此通道；即使外网音乐库走域名反代、备份服务走 Tailscale，分开填写后也会自动协同工作。")
                }

                Section {
                    Button {
                        Task { await probeAndApplyRoutes() }
                    } label: {
                        HStack {
                            Label("应用并检测双通道", systemImage: "bolt.horizontal.circle.fill")
                            Spacer()
                            if isProbingRoutes {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(isProbingRoutes)

                    if let routeProbeMessage {
                        Text(routeProbeMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    ForEach(companionProbeResults, id: \.url) { probe in
                        HStack(spacing: 8) {
                            Image(systemName: probe.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(probe.ok ? .green : .orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("NAS 服务 · \(probe.routeKind.title)")
                                    .font(.footnote.weight(.medium))
                                Text(probe.url.absoluteString)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text(probe.latencyMs.map { "\(probe.message) · \($0)ms" } ?? probe.message)
                                .font(.caption)
                                .foregroundStyle(probe.ok ? .green : .secondary)
                        }
                    }

                    if history.otherStoredAccountsItemCount > 0 {
                        Button {
                            let mergedHistory = history.mergeAllOtherAccountsIntoActive()
                            _ = behavior.mergeAllOtherAccountsIntoActive()
                            historyMergeMessage = mergedHistory > 0
                                ? "已合并 \(mergedHistory) 首早期旧地址记录到当前账号"
                                : "暂无可合并的旧记录"
                        } label: {
                            Label(
                                "合并早期遗留记录（\(history.otherStoredAccountsItemCount) 首）",
                                systemImage: "arrow.triangle.merge"
                            )
                        }
                    }

                    if let historyMergeMessage {
                        Label(historyMergeMessage, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                } header: {
                    Text("连通性检测")
                }
            }

            Section("当前网络状态") {
                LabeledContent(
                    "网络类型",
                    value: NetworkPathMonitor.shared.isCellular ? "蜂窝移动网络 (5G/LTE)" : "Wi-Fi / 局域网"
                )
                LabeledContent(
                    "可达状态",
                    value: NetworkPathMonitor.shared.isReachable ? "正常" : "离线"
                )
            }
        }
        .navigationTitle("账号与连接通道")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if remoteServerDraft.isEmpty {
                remoteServerDraft = settings.serverURL
            }
        }
    }

    private func probeAndApplyRoutes() async {
        isProbingRoutes = true
        routeProbeMessage = nil
        companionProbeResults = []
        defer { isProbingRoutes = false }

        let trimmedRemote = remoteServerDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedRemote.isEmpty {
            settings.updateServerRoutes(
                primaryURL: trimmedRemote,
                localURL: settings.localServerURL
            )
            remoteServerDraft = settings.serverURL
        }

        let trimmedLocal = settings.localServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if let localNormalized = ServerAddress.normalizedURL(from: trimmedLocal) {
            let localKey = LibraryIdentity.account(
                serverURL: localNormalized.absoluteString,
                username: settings.username
            )
            let merged = history.mergeAlternateAccount(
                from: localKey,
                into: session.activeLibraryIdentifier
            )
            _ = behavior.mergeAlternateAccount(
                from: localKey,
                into: session.activeLibraryIdentifier
            )
            if merged > 0 {
                historyMergeMessage = "已自动合并 \(merged) 条旧地址记录"
            }
        }

        let applied = await session.applyUpdatedRoutes(using: settings)
        if applied, let client = session.client {
            player.refreshQueueURLs(using: client)
        }
        routeProbeMessage = "音乐库当前走：\(session.activeServerRouteLabel)"

        companionProbeResults = await NASRouteManager.shared.probeAllCompanionRoutes(
            settings: settings,
            activeNavidromeURL: session.client?.baseURL.absoluteString
        )
    }
}

// MARK: - Level 2: 播放与音质

private struct PlaybackSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(ScrobbleSyncStore.self) private var scrobbleSync
    @State private var isFlushingScrobbles = false

    var body: some View {
        @Bindable var settings = settings
        return Form {
            Section {
                Picker("切歌渐入渐出", selection: $settings.crossfadeOption) {
                    ForEach(CrossfadeOption.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }

                if settings.crossfadeOption != .off {
                    Toggle("同专辑连续曲目保持无缝", isOn: $settings.skipCrossfadeForSameAlbum)
                }
            } header: {
                Text("切歌渐入渐出")
            } footer: {
                Text("上一首渐弱时，下一首自然接进来；开启「同专辑连续曲目保持无缝」可保持专辑原版衔接。")
            }

            Section {
                if !session.isDemoMode, session.status == .connected {
                    LabeledContent("当前网络", value: activeRouteDescription)
                }

                LabeledContent("家里 Wi-Fi", value: "原声无损")

                Picker("外出听歌音质", selection: $settings.cellularStreamingQuality) {
                    ForEach(CellularStreamingQuality.allCases) { quality in
                        Text(quality.title).tag(quality)
                    }
                }

                if settings.cellularStreamingQuality == .originalLossless {
                    Toggle("外出时优先流畅", isOn: $settings.pauseFLACPrefetchOnCellular)
                }
            } header: {
                Text("音质与外出省流")
            } footer: {
                Text("在家连 Wi-Fi 享原声无损；出门用流量或外部 Wi-Fi 时，会自动应用外出音质并减少后台预加载，听歌更稳定也更省流量。")
            }

            Section {
                Toggle("同步听歌记录到曲库", isOn: $settings.scrobbleEnabled)

                if settings.scrobbleEnabled, !session.isDemoMode {
                    LabeledContent("待同步", value: "\(scrobbleSync.pendingCount) 条")
                    if scrobbleSync.pendingCount > 0, let client = session.client {
                        Button {
                            Task {
                                isFlushingScrobbles = true
                                defer { isFlushingScrobbles = false }
                                await scrobbleSync.flushPending(
                                    accountKey: session.activeLibraryIdentifier,
                                    using: client,
                                    enabled: settings.scrobbleEnabled
                                )
                            }
                        } label: {
                            HStack {
                                Text("立即同步")
                                Spacer()
                                if isFlushingScrobbles {
                                    ProgressView().controlSize(.small)
                                }
                            }
                        }
                        .disabled(isFlushingScrobbles)
                    }
                }
            } header: {
                Text("播放记录同步")
            } footer: {
                Text("开启后会将你的有效听歌记录同步回音乐服务器，离线时自动暂存，联网后自动同步。")
            }
        }
        .navigationTitle("播放与音质")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var activeRouteDescription: String {
        if !session.isUsingRemoteRoute {
            return "家里 Wi-Fi · 无损直连"
        }
        return NetworkPathMonitor.shared.isCellular
            ? "外出 · 蜂窝网络"
            : "外出 · 外部 Wi-Fi"
    }
}

// MARK: - Level 2: 歌词与显示（含实时预览）

private struct LyricsSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @State private var showResetConfirmation = false

    var body: some View {
        @Bindable var settings = settings
        return Form {
            Section("实时效果预览") {
                VStack(alignment: .leading, spacing: max(8, settings.lyricsLineSpacing * 0.45)) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("I'll be standing in the afterglow")
                            .font(.system(size: min(settings.lyricsFontSize * 0.62, 26), weight: settings.lyricsFontWeight.swiftUIWeight))
                            .foregroundStyle(.white)
                            .shadow(
                                color: settings.lyricsGlowEnabled ? .white.opacity(0.45) : .clear,
                                radius: settings.lyricsGlowEnabled ? 8 : 0
                            )
                        if settings.lyricsTranslationEnabled {
                            Text("我将伫立在余晖之中")
                                .font(.system(size: min(settings.lyricsFontSize * 0.40, 16), weight: .medium))
                                .foregroundStyle(.white.opacity(0.78))
                        }
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Waiting for the chorus to return")
                            .font(.system(size: min(settings.lyricsFontSize * 0.56, 22), weight: settings.lyricsFontWeight.swiftUIWeight))
                            .foregroundStyle(.white.opacity(0.38))
                        if settings.lyricsTranslationEnabled && settings.lyricsTranslationDisplayMode == .allLines {
                            Text("等待副歌再次响起")
                                .font(.system(size: min(settings.lyricsFontSize * 0.36, 14), weight: .regular))
                                .foregroundStyle(.white.opacity(0.30))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(
                    LinearGradient(
                        colors: [
                            Color(red: 0.14, green: 0.13, blue: 0.18),
                            Color(red: 0.24, green: 0.14, blue: 0.15),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
                .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
                .listRowBackground(Color.clear)
            }

            Section("歌词外观") {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("字号", value: "\(Int(settings.lyricsFontSize)) pt")
                    Slider(value: $settings.lyricsFontSize, in: 24...48, step: 1)
                }
                Picker("字重", selection: $settings.lyricsFontWeight) {
                    ForEach(LyricsFontWeight.allCases) { weight in
                        Text(weight.title).tag(weight)
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("行间距", value: "\(Int(settings.lyricsLineSpacing)) pt")
                    Slider(value: $settings.lyricsLineSpacing, in: 12...40, step: 1)
                }
            }

            Section {
                Toggle("显示翻译", isOn: $settings.lyricsTranslationEnabled)
                if settings.lyricsTranslationEnabled {
                    Picker("翻译显示", selection: $settings.lyricsTranslationDisplayMode) {
                        ForEach(LyricsTranslationDisplayMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                }
                Toggle("显示罗马音", isOn: $settings.lyricsRomanizationEnabled)
                if settings.lyricsRomanizationEnabled {
                    Picker("罗马音显示", selection: $settings.lyricsRomanizationDisplayMode) {
                        ForEach(LyricsTranslationDisplayMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                }
                Toggle("无歌词时自动在线匹配", isOn: $settings.onlineLyricsFallbackEnabled)
            } header: {
                Text("翻译与罗马音")
            } footer: {
                Text("开启「显示翻译」且在「AI 音乐助手」中开启自动翻译后，外语歌词将自动生成并永久缓存简体中文译文。")
            }

            Section {
                timingSlider(title: "逐行歌词", value: $settings.effectiveLyricsAdvanceTime)
                timingSlider(title: "逐字歌词", value: $settings.wordByWordLyricsAdvanceTime)
            } header: {
                Text("全局蓝牙延迟校准")
            } footer: {
                Text("正值让高亮更早出现，负值更晚出现，用于补偿蓝牙耳机整体延迟。单首歌版本不对可直接在播放页切换在线歌词。")
            }

            Section {
                Toggle("逐字高亮", isOn: $settings.lyricsWordByWord)
                Toggle("普通歌词模拟逐字", isOn: $settings.lyricsPseudoWordByWord)
                    .disabled(!settings.lyricsWordByWord)
                Toggle("歌词辉光", isOn: $settings.lyricsGlowEnabled)
                Toggle("间奏倒计时", isOn: $settings.lyricsInterludeCountdownEnabled)
                Toggle("高帧率动画", isOn: $settings.lyricsHighFrameRateEnabled)
            } header: {
                Text("动画与性能")
            } footer: {
                Text("关闭高帧率后歌词动画降至 24 帧刷新，可进一步降低设备发热与电量消耗。")
            }

            Section("歌词交互") {
                Toggle("滚动后自动跟随播放", isOn: $settings.lyricsAutoFollow)
                Toggle("点击歌词跳转", isOn: $settings.lyricsTapToSeek)
                Toggle("长按歌词分享", isOn: $settings.lyricsLongPressToShare)
            }

            Section {
                Button("恢复默认歌词设置", role: .destructive) {
                    showResetConfirmation = true
                }
            }
        }
        .navigationTitle("歌词与显示")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "恢复默认歌词设置？",
            isPresented: $showResetConfirmation,
            titleVisibility: .visible
        ) {
            Button("恢复默认设置", role: .destructive) {
                settings.resetLyricsPreferences()
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func timingSlider(title: String, value: Binding<TimeInterval>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent(title, value: String(format: "%+.2f 秒", value.wrappedValue))
            Slider(value: value, in: -1...1, step: 0.05)
        }
    }
}

// MARK: - Level 2: 存储、隐私与诊断

private struct StorageDiagnosticsSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(PlayerStore.self) private var player
    @Environment(ListeningHistoryStore.self) private var history
    @Environment(PlaybackBehaviorStore.self) private var behavior
    @Environment(PersonalizedRecommendationCache.self) private var recommendationCache

    @State private var flacCacheFiles = 0
    @State private var flacCacheBytes: Int64 = 0
    @State private var cachedLyricsCount = 0
    @State private var userSelectedLyricsCount = 0
    @State private var cachedAIInsightsCount = 0
    @State private var cachedTranslationsCount = 0
    @State private var diagnosticLogCount = 0
    @State private var showAudioCacheClearConfirmation = false
    @State private var showLyricsCacheClearConfirmation = false
    @State private var showAIInsightCacheClearConfirmation = false
    @State private var showHistoryClearConfirmation = false
    @State private var showDiagnosticReport = false
    @State private var showAnalyticsSheet = false

    var body: some View {
        Form {
            Section {
                Button {
                    showAudioCacheClearConfirmation = true
                } label: {
                    HStack {
                        Text("清除本机无损音频缓存")
                            .foregroundStyle(flacCacheFiles > 0 ? .red : .secondary)
                        Spacer()
                        Text(
                            flacCacheFiles > 0
                                ? "\(flacCacheFiles) 首 · \(SettingsView.formatBytes(flacCacheBytes))"
                                : "0 MB"
                        )
                        .foregroundStyle(.secondary)
                    }
                }
                .disabled(flacCacheFiles == 0)

                if !session.isDemoMode, session.client != nil {
                    Button {
                        showLyricsCacheClearConfirmation = true
                    } label: {
                        HStack {
                            Text("清除本机歌词缓存")
                                .foregroundStyle(cachedLyricsCount > 0 ? .red : .secondary)
                            Spacer()
                            Text("\(cachedLyricsCount) 首")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(cachedLyricsCount == 0)

                    Button {
                        showAIInsightCacheClearConfirmation = true
                    } label: {
                        HStack {
                            Text("清除本机 AI 赏析与翻译记录")
                                .foregroundStyle((cachedAIInsightsCount + cachedTranslationsCount) > 0 ? .red : .secondary)
                            Spacer()
                            Text("\(cachedAIInsightsCount + cachedTranslationsCount) 条")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled((cachedAIInsightsCount + cachedTranslationsCount) == 0)
                }
            } header: {
                Text("本机缓存")
            } footer: {
                if userSelectedLyricsCount > 0 {
                    Text("无损音频缓存用于让无损拖动进度条即时响应（最多保留最近 5 首）；清除歌词缓存不会影响你手动选定的 \(userSelectedLyricsCount) 首在线歌词。")
                } else {
                    Text("无损音频缓存用于让无损拖动进度条即时响应（最多保留最近 5 首）；清除歌词缓存不会影响你手动选定的歌词版本。")
                }
            }

            Section {
                LabeledContent(
                    "已记录歌曲",
                    value: "\(SettingsView.uniqueListenedTrackCount(history: history, behavior: behavior)) 首"
                )
                Button("清除本机播放记录", role: .destructive) {
                    showHistoryClearConfirmation = true
                }
                .disabled(
                    history.items.isEmpty
                        && behavior.items.isEmpty
                        && !recommendationCache.hasCachedRecommendations
                )
            } header: {
                Text("本机播放记录与推荐")
            } footer: {
                Text("清除本机播放历史与推荐缓存不会影响服务器上的收藏。")
            }

            Section {
                Button {
                    showDiagnosticReport = true
                } label: {
                    HStack {
                        Label("导出播放与歌词诊断报告", systemImage: "ladybug")
                        Spacer()
                        Text("\(diagnosticLogCount) 条")
                            .foregroundStyle(.secondary)
                    }
                }

                Button {
                    showAnalyticsSheet = true
                } label: {
                    HStack {
                        Label("NAS 数据看板与自动上报", systemImage: "server.rack")
                        Spacer()
                        Text(settings.analyticsAutoReportEnabled ? "已开启" : "已关闭")
                            .foregroundStyle(settings.analyticsAutoReportEnabled ? .green : .secondary)
                    }
                }

                Button("清空本机诊断日志", role: .destructive) {
                    PlaybackDiagnosticsLog.shared.clear()
                    diagnosticLogCount = 0
                }
                .disabled(diagnosticLogCount == 0)
            } header: {
                Text("诊断与自托管上报")
            } footer: {
                Text("遇到歌词错位、进度条异常或卡加载时，可直接导出脱敏诊断报告；也可在此查看并测试自托管 NAS 数据看板连接。")
            }
        }
        .navigationTitle("存储与诊断")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refreshCounts() }
        .sheet(isPresented: $showDiagnosticReport) {
            DiagnosticReportSheet(snapshot: player.makeDiagnosticSnapshot())
        }
        .sheet(isPresented: $showAnalyticsSheet) {
            AnalyticsReporterConfigSheet()
        }
        .confirmationDialog(
            "清除本机无损音频缓存？",
            isPresented: $showAudioCacheClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("清除缓存", role: .destructive) {
                LosslessFLACCache.shared.clearAll()
                refreshCounts()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会释放 \(SettingsView.formatBytes(flacCacheBytes)) 手机缓存空间，不影响曲库原文件，下次听歌时会重新加载。")
        }
        .confirmationDialog(
            "清除本机歌词缓存？",
            isPresented: $showLyricsCacheClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("清除缓存", role: .destructive) {
                if let client = session.client {
                    NaviLyricsStore.clearDiskCache(for: client)
                }
                refreshCounts()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅清理自动下载的临时歌词缓存；手动挑选保存的在线歌词版本会继续保留。")
        }
        .confirmationDialog(
            "清除本机 AI 赏析与翻译记录？",
            isPresented: $showAIInsightCacheClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("清除记录", role: .destructive) {
                if let client = session.client {
                    let key = NaviLyricsStore.accountCacheKey(for: client)
                    AIMusicInsightCache.shared.clearAccount(accountKey: key)
                    AITranslationRecordStore.shared.clearAccount(accountKey: key)
                }
                refreshCounts()
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog(
            "清除本机播放记录？",
            isPresented: $showHistoryClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("清除播放记录", role: .destructive) {
                history.clearCurrentServerHistory()
                behavior.clearCurrentServerBehavior()
                recommendationCache.clearCurrentAccount()
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func refreshCounts() {
        let flac = LosslessFLACCache.shared.cachedStats()
        flacCacheFiles = flac.fileCount
        flacCacheBytes = flac.totalBytes
        diagnosticLogCount = PlaybackDiagnosticsLog.shared.entryCount
        guard let client = session.client, !session.isDemoMode else {
            cachedLyricsCount = 0
            userSelectedLyricsCount = 0
            cachedAIInsightsCount = 0
            cachedTranslationsCount = 0
            return
        }
        let accountKey = NaviLyricsStore.accountCacheKey(for: client)
        cachedLyricsCount = LyricsDiskCache.shared.cachedCount(accountKey: accountKey)
        userSelectedLyricsCount = UserLyricsOverrideStore.shared.overrideCount(accountKey: accountKey)
        cachedAIInsightsCount = AIMusicInsightCache.shared.cachedCount(accountKey: accountKey)
        cachedTranslationsCount = AITranslationRecordStore.shared.translatedCount(accountKey: accountKey)
    }
}

// MARK: - Self-Hosted NAS Analytics & Error Reporting Sheet

private struct AnalyticsReporterConfigSheet: View {
    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(AnalyticsReporter.self) private var reporter
    @Environment(\.dismiss) private var dismiss

    @State private var probeResults: [NASCompanionProbeResult] = []
    @State private var isProbing = false
    @State private var uploadResultMessage: String?

    var body: some View {
        @Bindable var settings = settings
        NavigationStack {
            Form {
                Section {
                    Toggle("自动上报行为埋点与异常日志", isOn: $settings.analyticsAutoReportEnabled)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("家庭内网服务地址（在家优先）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(
                            "留空自动沿用内网音乐库 :8787",
                            text: $settings.localAnalyticsEndpointURL
                        )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("外网远程服务地址（出门兜底）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(
                            "留空自动沿用主服务器 :8787",
                            text: $settings.analyticsEndpointURL
                        )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    }

                    SecureField("可选校验 Token（未配置留空）", text: $settings.analyticsToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("NAS 伴侣服务双线路（备份 / 声学 / 诊断共用）")
                } footer: {
                    Text("自动按家庭内网优先、外网远程兜底切换，备份、AudioMuse 声学同步与诊断上报共用此通道；绝不上传服务器密码或 AI API Key。")
                }

                Section("操作与验证") {
                    Button {
                        Task {
                            isProbing = true
                            defer { isProbing = false }
                            probeResults = await NASRouteManager.shared.probeAllCompanionRoutes(
                                settings: settings,
                                activeNavidromeURL: session.client?.baseURL.absoluteString
                            )
                        }
                    } label: {
                        HStack {
                            Text("检测内外网双通道")
                            Spacer()
                            if isProbing {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(isProbing || NASRouteManager.shared.companionCandidates(settings: settings, activeNavidromeURL: session.client?.baseURL.absoluteString).isEmpty)

                    ForEach(probeResults, id: \.url) { probe in
                        HStack(spacing: 8) {
                            Image(systemName: probe.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(probe.ok ? .green : .orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(probe.routeKind.title)
                                    .font(.footnote.weight(.medium))
                                Text(probe.url.absoluteString)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text(probe.latencyMs.map { "\(probe.message) · \($0)ms" } ?? probe.message)
                                .font(.caption)
                                .foregroundStyle(probe.ok ? .green : .secondary)
                        }
                    }

                    Button {
                        Task {
                            let result = await reporter.uploadIfEligible(
                                settings: settings,
                                activeServerURL: session.client?.baseURL.absoluteString,
                                isDemoMode: session.isDemoMode,
                                trigger: "manual_test",
                                includeAllDiagnostics: true,
                                force: true
                            )
                            switch result {
                            case let .success(ui, sessions, diag):
                                uploadResultMessage = "上报成功：\(ui) 行为 · \(sessions) 听歌 · \(diag) 诊断日志"
                            case let .failed(message):
                                uploadResultMessage = message
                            case let .skipped(reason):
                                uploadResultMessage = reason
                            }
                        }
                    } label: {
                        HStack {
                            Text("立即上报数据与异常日志")
                            Spacer()
                            if reporter.isUploading {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(reporter.isUploading || AnalyticsReporter.resolvedBaseURL(settings: settings, activeServerURL: session.client?.baseURL.absoluteString) == nil)

                    if let uploadResultMessage {
                        Text(uploadResultMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("本机待上报队列") {
                    LabeledContent("待上报 UI 埋点", value: "\(AnalyticsEventStore.shared.pendingUIEvents.count) 条")
                    LabeledContent("待上报听歌会话", value: "\(AnalyticsEventStore.shared.pendingListeningSessions.count) 条")
                    LabeledContent("本机诊断日志", value: "\(PlaybackDiagnosticsLog.shared.entryCount) 条")
                    if let lastDate = reporter.lastUploadDate {
                        LabeledContent("上次成功上报") {
                            Text(lastDate, style: .relative)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let status = reporter.lastStatusMessage {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let err = reporter.lastErrorMessage {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .navigationTitle("自动上报与诊断 (NAS)")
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
}

// MARK: - Personal Data Vault (NAS Cloud Backup & Restore)

struct PersonalDataVaultSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(ListeningHistoryStore.self) private var history
    @Environment(PlaybackBehaviorStore.self) private var behavior
    @Environment(\.colorScheme) private var colorScheme

    private var vault: PersonalDataVaultStore { PersonalDataVaultStore.shared }

    @State private var localCounts: PersonalVaultCounts = .empty
    @State private var showRestoreConfirmation = false
    @State private var showEndpointSheet = false

    private var accountKey: String {
        session.activeLibraryIdentifier
    }

    private var activeServerURL: String? {
        session.client?.baseURL.absoluteString
    }

    private var companionCandidates: [NASCompanionCandidate] {
        NASRouteManager.shared.companionCandidates(
            settings: settings,
            activeNavidromeURL: activeServerURL
        )
    }

    private var activeRouteSummary: String {
        if let kind = NASRouteManager.shared.activeCompanionRouteKind {
            return "\(kind.title)（自动双线路）"
        }
        switch companionCandidates.count {
        case 0: return "未配置"
        case 1: return companionCandidates[0].routeKind.title
        default: return "家庭内网 + 外网远程（自动切换）"
        }
    }

    private var canReachEndpoint: Bool {
        !session.isDemoMode
            && !accountKey.isEmpty
            && !companionCandidates.isEmpty
    }

    var body: some View {
        List {
            // 1. Local vs NAS Summary
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: "externaldrive.badge.checkmark")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.teal)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("个人数据保险箱 (NAS)")
                                .font(.headline)
                            Text(vaultHeadline)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        if vault.isSyncing || vault.isRestoring || vault.isCheckingManifest {
                            ProgressView().controlSize(.small)
                        }
                    }

                    Divider()

                    HStack(spacing: 12) {
                        vaultCompareColumn(
                            title: "本机持久存储",
                            counts: localCounts,
                            accent: NaviTheme.accent(for: colorScheme)
                        )
                        Divider().frame(height: 76)
                        vaultCompareColumn(
                            title: "NAS 云端备份",
                            counts: vault.remoteManifest?.counts ?? .empty,
                            accent: .teal,
                            isEmptyRemote: !(vault.remoteManifest?.hasRemoteBackup ?? false)
                        )
                    }
                }
                .padding(.vertical, 6)
            } footer: {
                Text("你的 AI 赏析、翻译歌词、自定义歌词与听歌记录均已安全保存在本机持久目录中；开启 NAS 备份后，删 App 或换手机也能一键找回。")
            }

            // 2. Auto Sync & Actions
            Section {
                Toggle(
                    "自动备份到家里 NAS",
                    isOn: Binding(
                        get: { settings.vaultAutoBackupEnabled },
                        set: { enabled in
                            settings.vaultAutoBackupEnabled = enabled
                            if enabled, canReachEndpoint {
                                Task { await runSync(trigger: "toggle_enable") }
                            }
                        }
                    )
                )
                .disabled(session.isDemoMode)

                Button {
                    Task { await runSync(trigger: "manual_sync") }
                } label: {
                    HStack {
                        Label("立即备份到 NAS", systemImage: "arrow.triangle.2.circlepath.circle.fill")
                            .foregroundStyle(.teal)
                        Spacer()
                        if vault.isSyncing {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(!canReachEndpoint || vault.isSyncing || vault.isRestoring)

                Button {
                    showRestoreConfirmation = true
                } label: {
                    HStack {
                        Label("从 NAS 恢复个人数据", systemImage: "icloud.and.arrow.down")
                            .foregroundStyle(NaviTheme.accent(for: colorScheme))
                        Spacer()
                        if vault.isRestoring {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(!canReachEndpoint || vault.isSyncing || vault.isRestoring)
            } header: {
                Text("自动备份与恢复")
            } footer: {
                Text("把你的歌词、AI 赏析、翻译和听歌记录自动存一份到家里 NAS。即使重装后的空手机同步，也不会误清空已有档案，而是自动帮你找回。")
            }

            // 3. Status & NAS Details
            Section {
                LabeledContent("同步通道", value: activeRouteSummary)
                ForEach(companionCandidates, id: \.url) { candidate in
                    LabeledContent(candidate.routeKind.title) {
                        Text(candidate.url.absoluteString)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                if let lastSynced = vault.lastSyncedAt {
                    LabeledContent("上次备份") {
                        Text(lastSynced, style: .relative)
                            .foregroundStyle(.secondary)
                    }
                }
                if let manifest = vault.remoteManifest, manifest.hasRemoteBackup {
                    if let compressed = manifest.compressedBytes, compressed > 0 {
                        LabeledContent("云端备份大小", value: SettingsView.formatBytes(Int64(compressed)))
                    }
                    if let snaps = manifest.snapshotCount {
                        LabeledContent("历史版本", value: "\(snaps) 份（最多保留 10 份）")
                    }
                }
                if let status = vault.lastStatusMessage, !status.isEmpty {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let err = vault.lastErrorMessage, !err.isEmpty {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                Button("管理内外网备份通道") {
                    showEndpointSheet = true
                }
            } header: {
                Text("备份通道与详情")
            } footer: {
                Text("无论在家直连还是出门远程，均同步到你账号下的同一份 NAS 备份。密码与 AI 密钥仅保存在本机安全区域，绝不会上传。")
            }
        }
        .navigationTitle("我的数据备份")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            refreshLocalCounts()
        }
        .task(id: accountKey) {
            refreshLocalCounts()
            if canReachEndpoint {
                _ = await vault.fetchManifest(
                    accountKey: accountKey,
                    settings: settings,
                    activeServerURL: activeServerURL,
                    isDemoMode: session.isDemoMode
                )
            }
        }
        .sheet(isPresented: $showEndpointSheet) {
            AnalyticsReporterConfigSheet()
        }
        .confirmationDialog(
            "从 NAS 恢复个人数据？",
            isPresented: $showRestoreConfirmation,
            titleVisibility: .visible
        ) {
            Button("从 NAS 恢复并合并") {
                Task { await runRestore() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将从 NAS 拉取已备份的 AI 赏析、翻译歌词、自定义歌词、听歌账本与偏好，以非破坏性合并方式写入本机，不会删除本机新增的数据。")
        }
    }

    private var vaultHeadline: String {
        if session.isDemoMode {
            return "演示模式不连接 NAS 备份"
        }
        if let manifest = vault.remoteManifest, manifest.hasRemoteBackup {
            return "NAS 已有云端备份 · 防重装防换机"
        }
        return "尚未在 NAS 创建备份 · 点击下方立即同步"
    }

    private func vaultCompareColumn(
        title: String,
        counts: PersonalVaultCounts,
        accent: Color,
        isEmptyRemote: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(accent)
            if isEmptyRemote {
                Text("暂无云端备份")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 4)
            } else {
                statMiniRow("AI 赏析", "\(counts.aiInsights) 条")
                statMiniRow("AI 译文", "\(counts.aiTranslations) 首")
                statMiniRow("自选歌词", "\(counts.userLyricsOverrides) 首")
                statMiniRow("听歌记录", "\(counts.listeningSessions) 条")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func statMiniRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(value)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
        }
    }

    private func refreshLocalCounts() {
        localCounts = vault.localCounts(
            accountKey: accountKey,
            history: history,
            behavior: behavior
        )
    }

    private func runSync(trigger: String) async {
        _ = await vault.syncBidirectional(
            accountKey: accountKey,
            settings: settings,
            activeServerURL: activeServerURL,
            isDemoMode: session.isDemoMode,
            history: history,
            behavior: behavior,
            trigger: trigger
        )
        refreshLocalCounts()
    }

    private func runRestore() async {
        _ = await vault.restoreFromNAS(
            accountKey: accountKey,
            settings: settings,
            activeServerURL: activeServerURL,
            isDemoMode: session.isDemoMode,
            history: history,
            behavior: behavior
        )
        refreshLocalCounts()
    }
}
