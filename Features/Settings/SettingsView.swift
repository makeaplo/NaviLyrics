import Foundation
import SwiftUI
import UIKit

/// Native 2-level drill-down Settings sheet with a fixed `.large` detent so
/// sheet height stays rock-solid when navigating between subpages of varying length.
struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(PlayerStore.self) private var player
    @Environment(ListeningHistoryStore.self) private var history
    @Environment(PlaybackBehaviorStore.self) private var behavior
    @Environment(PersonalizedRecommendationCache.self) private var recommendationCache
    @Environment(ScrobbleSyncStore.self) private var scrobbleSync
    @Environment(AnalyticsReporter.self) private var analyticsReporter
    @Environment(\.dismiss) private var dismiss

    @State private var showSignOutConfirmation = false
    @State private var cachedLyricsCount = 0
    @State private var versionTapCount = 0
    @State private var lastVersionTapAt: Date = .distantPast
    @State private var versionUnlockHaptic = 0
    @State private var showAnalyticsSheet = false
    @State private var versionReportToast: String?

    var body: some View {
        @Bindable var settings = settings
        return NavigationStack {
            List {
                // Top account & server summary card -> Level 2 ConnectionSettingsView
                Section {
                    NavigationLink {
                        ConnectionSettingsView()
                    } label: {
                        HStack(spacing: 13) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .fill(
                                        LinearGradient(
                                            colors: [NaviTheme.vermilion, NaviTheme.warmCoral],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        )
                                    )
                                    .frame(width: 46, height: 46)
                                Image(systemName: "opticaldisc.fill")
                                    .font(.title3.weight(.semibold))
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
                                    Text(session.isDemoMode ? "虚拟曲库 · 不连接 NAS" : "连接正常 · 服务器与通道")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }

                // Appearance Theme Selector (Day Sleeve / Night Afterglow)
                Section {
                    Picker("外观主题", selection: $settings.appearancePreference) {
                        ForEach(AppAppearancePreference.allCases) { mode in
                            Text(mode.shortTitle).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))
                } header: {
                    Text("外观")
                } footer: {
                    Text(settings.appearancePreference.subtitle)
                }

                // 4 Focused Drill-Down Categories
                Section {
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
                            iconColor: .pink
                        )
                    }

                    NavigationLink {
                        AISettingsView()
                    } label: {
                        SettingsCategoryRow(
                            title: "AI 助手",
                            subtitle: aiSummary,
                            systemImage: "sparkles",
                            iconColor: .purple
                        )
                    }

                    NavigationLink {
                        StorageDiagnosticsSettingsView()
                    } label: {
                        SettingsCategoryRow(
                            title: "存储、隐私与诊断",
                            subtitle: "缓存 \(cachedLyricsCount) 首 · 诊断报告",
                            systemImage: "internaldrive",
                            iconColor: .gray
                        )
                    }
                }

                // Minimal Account Actions
                Section {
                    Button("更换服务器或账号") {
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

                        // Version footer: tap 5 times consecutively to unlock/trigger
                        // self-hosted NAS analytics & diagnostic error log reporting.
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
            .navigationTitle("设置")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                refreshCounts()
            }
            .sensoryFeedback(.success, trigger: versionUnlockHaptic)
            .sheet(isPresented: $showAnalyticsSheet) {
                AnalyticsReporterConfigSheet()
            }
            .confirmationDialog(
                session.isDemoMode ? "退出开发演示？" : "退出当前音乐库？",
                isPresented: $showSignOutConfirmation,
                titleVisibility: .visible
            ) {
                Button(
                    session.isDemoMode ? "退出演示" : "退出并清除账号",
                    role: .destructive
                ) {
                    if let client = session.client, !session.isDemoMode {
                        NaviLyricsStore.clearDiskCache(for: client)
                        LosslessFLACCache.shared.clearAll()
                        AIMusicInsightCache.shared.clearAccount(
                            accountKey: NaviLyricsStore.accountCacheKey(for: client)
                        )
                        scrobbleSync.clearPending(for: session.activeLibraryIdentifier)
                    }
                    history.clearCurrentServerHistory()
                    behavior.clearCurrentServerBehavior()
                    recommendationCache.clearCurrentAccount()
                    if session.isDemoMode {
                        player.reset()
                        session.requireSignIn()
                    } else {
                        player.reset(clearsPersistedState: true)
                        session.signOut(settings: settings)
                    }
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text(
                    session.isDemoMode
                        ? "将返回连接页，已保存的真实服务器账号不会被清除。"
                        : "之后必须重新验证服务器才能使用 NaviLyrics。"
                )
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var appVersionString: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.5.0"
    }

    private var appBuildString: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "5"
    }

    private var playbackSummary: String {
        let quality = "Wi-Fi 无损 · \(settings.cellularStreamingQuality.shortSummary)"
        if settings.crossfadeOption != .off {
            return "\(quality) · \(settings.crossfadeOption.shortSummary)"
        }
        return settings.scrobbleEnabled ? "\(quality) · 同步记录" : quality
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

    private var lyricsSummary: String {
        let mode = settings.lyricsWordByWord ? "逐字高亮" : "逐行显示"
        return settings.lyricsTranslationEnabled ? "\(mode) · 显示译文" : mode
    }

    private var aiSummary: String {
        guard settings.aiEnabled else { return "已关闭" }
        if settings.aiConfiguration != nil {
            return "DeepSeek · \(settings.aiModel)"
        }
        return "待填入 API Key"
    }

    private func refreshCounts() {
        guard let client = session.client, !session.isDemoMode else {
            cachedLyricsCount = 0
            return
        }
        let accountKey = NaviLyricsStore.accountCacheKey(for: client)
        cachedLyricsCount = LyricsDiskCache.shared.cachedCount(accountKey: accountKey)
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

// MARK: - Level 2: 服务器与连接

private struct ConnectionSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(ListeningHistoryStore.self) private var history
    @Environment(PlaybackBehaviorStore.self) private var behavior
    @State private var isProbingRoute = false
    @State private var routeProbeMessage: String?
    @State private var historyMergeMessage: String?

    var body: some View {
        @Bindable var settings = settings
        return Form {
            Section("当前音乐库") {
                if session.isDemoMode {
                    Label("开发演示模式", systemImage: "hammer.fill")
                        .foregroundStyle(.orange)
                    Text("当前使用本地虚拟音乐库，不连接 NAS，不会修改真实服务器数据。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                LabeledContent("主服务器") {
                    Text(session.isDemoMode ? "本地演示数据" : settings.serverURL)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(2)
                }
                if !session.isDemoMode {
                    LabeledContent("用户名", value: settings.username)
                    LabeledContent("当前通道", value: session.activeServerRouteLabel)
                    Label("连接正常", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                if !session.isDemoMode,
                   let warning = settings.credentialStorageWarning {
                    Label(warning, systemImage: "exclamationmark.shield.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }

            if !session.isDemoMode {
                Section {
                    TextField(
                        "局域网加速地址（如 http://192.168.1.10:4533）",
                        text: $settings.localServerURL
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)

                    Button {
                        Task {
                            isProbingRoute = true
                            routeProbeMessage = nil
                            defer { isProbingRoute = false }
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
                                    historyMergeMessage = "已自动找回并合并 \(merged) 条旧地址播放历史！"
                                }
                            }
                            let switched = await session.preferFastestServerIfConfigured(using: settings)
                            routeProbeMessage = switched
                                ? "已自动切换至：\(session.activeServerRouteLabel)"
                                : "当前已处于最优通道（\(session.activeServerRouteLabel)）"
                        }
                    } label: {
                        HStack {
                            Text("立即测速切换通道")
                            Spacer()
                            if isProbingRoute {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(isProbingRoute || settings.localServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if let routeProbeMessage {
                        Text(routeProbeMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if history.otherStoredAccountsItemCount > 0 {
                        Button {
                            let mergedHistory = history.mergeAllOtherAccountsIntoActive()
                            _ = behavior.mergeAllOtherAccountsIntoActive()
                            historyMergeMessage = mergedHistory > 0
                                ? "已找回并合并 \(mergedHistory) 首旧地址历史播放记录"
                                : "暂无可合并的旧记录"
                        } label: {
                            Label(
                                "找回并合并本机旧地址播放记录（\(history.otherStoredAccountsItemCount) 首）",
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
                    Text("双通道自动切换（局域网优先）")
                } footer: {
                    Text("在家连接 Wi-Fi 时优先 1.5 秒内直连局域网 NAS；出门或在蜂窝网络下自动回退至主地址（如 Tailscale）。两条通道共享同一份歌词、收藏与听歌记录。")
                }
            }

            Section("当前网络通道") {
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
        .navigationTitle("服务器与连接")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Level 2: 播放与音质

private struct PlaybackSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(LibrarySongCatalogStore.self) private var catalog
    @Environment(ScrobbleSyncStore.self) private var scrobbleSync
    @State private var isFlushingScrobbles = false
    @State private var museMatchSummary: String?
    private var museStore: MuseFeatureStore { MuseFeatureStore.shared }

    var body: some View {
        @Bindable var settings = settings
        return Form {
            Section {
                Picker("切歌羽化过渡", selection: $settings.crossfadeOption) {
                    ForEach(CrossfadeOption.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }

                if settings.crossfadeOption != .off {
                    Toggle("同专辑连续曲目保持无缝", isOn: $settings.skipCrossfadeForSameAlbum)
                }
            } header: {
                Text("音乐羽化过渡 (Crossfade)")
            } footer: {
                Text("采用等功率正余弦曲线平滑淡出上一首并淡入下一首，切歌无音量塌陷、手动切歌附带 0.2 秒微羽化消音爆。开启「同专辑连续曲目保持无缝」可保护概念专辑原版衔接。")
            }

            Section {
                LabeledContent("Wi-Fi 音质", value: "无损原格式")

                Picker("蜂窝网络 (5G) 音质", selection: $settings.cellularStreamingQuality) {
                    ForEach(CellularStreamingQuality.allCases) { quality in
                        Text(quality.title).tag(quality)
                    }
                }

                if settings.cellularStreamingQuality == .originalLossless {
                    Toggle("5G 下暂停后台 FLAC 预下载", isOn: $settings.pauseFLACPrefetchOnCellular)
                }
            } header: {
                Text("音质与流量策略")
            } footer: {
                Text("默认 Wi-Fi 与 5G 均播放服务器原格式无损；开启「5G 下暂停后台 FLAC 预下载」可省去后台重复缓冲流量（拖动进度条时再按需处理）。若需更省流量，可将 5G 切换为 AAC/MP3 转码。")
            }

            Section {
                Toggle("开启声学心动推荐", isOn: $settings.museAcousticRadioEnabled)
                    .disabled(session.isDemoMode)

                if !session.isDemoMode {
                    let account = session.activeLibraryIdentifier
                    let activeSnapshot = museStore.activeAccount == account ? museStore.snapshot : nil
                    if let activeSnapshot {
                        if let museMatchSummary {
                            LabeledContent("曲库匹配", value: museMatchSummary)
                        } else {
                            LabeledContent("本地声音数据", value: "已缓存 \(activeSnapshot.trackCount) 首")
                        }
                        if let syncedAt = museStore.lastSyncedAt {
                            LabeledContent(
                                "上次同步",
                                value: syncedAt.formatted(date: .abbreviated, time: .shortened)
                            )
                        }
                    } else {
                        LabeledContent("本地声音数据", value: "尚未同步")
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
                            Text("立即同步 NAS 特征包")
                            Spacer()
                            if museStore.isSyncing {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(museStore.isSyncing || account.isEmpty)

                    if activeSnapshot != nil {
                        Button("清除本地特征缓存", role: .destructive) {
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
                Text("AudioMuse 声学心动推荐")
            } footer: {
                Text("通过现有 NAS 看板服务在 Wi-Fi 下离线同步 ~1 MB 声学特征包（200 维声音向量 + BPM + 能量）。听歌与切歌时绝不访问 AudioMuse；关闭或无缓存时自动退回 local-v2，不影响已排好的队列。")
            }

            Section {
                Toggle("同步听歌记录到 Navidrome (Scrobble)", isOn: $settings.scrobbleEnabled)

                if settings.scrobbleEnabled, !session.isDemoMode {
                    LabeledContent("待补传队列", value: "\(scrobbleSync.pendingCount) 条")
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
                                Text("立即补传待同步记录")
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
                Text("开启后会通过 OpenSubsonic scrobble 接口将有效播放同步到 Navidrome，断网时自动排队并在恢复后补传。本机推荐计分与服务端同步保持独立。")
            }
        }
        .navigationTitle("播放与音质")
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
                + (report.conflicts > 0 ? "（隔离 \(report.conflicts)）" : "")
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
    }
}

// MARK: - Level 2: 歌词与显示

private struct LyricsSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @State private var showResetConfirmation = false

    var body: some View {
        @Bindable var settings = settings
        return Form {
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

            Section("翻译与罗马音") {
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
                Toggle("无歌词时自动匹配在线歌词 (LRCLIB)", isOn: $settings.onlineLyricsFallbackEnabled)
            }

            Section {
                timingSlider(title: "逐行歌词", value: $settings.effectiveLyricsAdvanceTime)
                timingSlider(title: "逐字歌词", value: $settings.wordByWordLyricsAdvanceTime)
            } header: {
                Text("全局蓝牙延迟校准")
            } footer: {
                Text("正值让高亮更早出现，负值更晚出现，用于补偿蓝牙耳机整体延迟。单首歌版本不对请直接在播放页挑选 LRCLIB 在线版本。")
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

// MARK: - Level 2: AI 助手（DeepSeek）

private struct AISettingsView: View {
    @Environment(AppSettings.self) private var settings
    @State private var isTestingAI = false
    @State private var aiConnectionMessage: String?
    @State private var aiConnectionSucceeded = false

    var body: some View {
        @Bindable var settings = settings
        return Form {
            Section {
                Toggle("启用 AI 能力", isOn: $settings.aiEnabled)

                if settings.aiEnabled {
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

                    Toggle("外语歌词无中文译文时自动翻译", isOn: $settings.aiAutoTranslateLyrics)
                    Toggle("后台补充心动推荐标签", isOn: $settings.aiRadioAnalysis)
                    Text("使用 App 时通过 Wi-Fi 将候选歌的歌名、歌手和曲风发给上方配置的 AI 服务，推测氛围与能量。每天最多 2 批，每批 12 首，可能产生 API 费用。关闭后只用本地规则。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)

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
                }
            } header: {
                Text("DeepSeek V4 配置")
            } footer: {
                Text("API Key 仅保存在本机系统 Keychain，不上传至 Navidrome；翻译、标签与赏析均会自动缓存在本机。")
            }
        }
        .navigationTitle("AI 助手")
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

// MARK: - Level 2: 存储、隐私与诊断

private struct StorageDiagnosticsSettingsView: View {
    @Environment(NavidromeSession.self) private var session
    @Environment(PlayerStore.self) private var player
    @Environment(ListeningHistoryStore.self) private var history
    @Environment(PlaybackBehaviorStore.self) private var behavior
    @Environment(PersonalizedRecommendationCache.self) private var recommendationCache

    @State private var cachedLyricsCount = 0
    @State private var userSelectedLyricsCount = 0
    @State private var cachedAIInsightsCount = 0
    @State private var diagnosticLogCount = 0
    @State private var showLyricsCacheClearConfirmation = false
    @State private var showAIInsightCacheClearConfirmation = false
    @State private var showHistoryClearConfirmation = false
    @State private var showDiagnosticReport = false

    var body: some View {
        Form {
            if !session.isDemoMode, session.client != nil {
                Section {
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
                            Text("清除本机 AI 赏析缓存")
                                .foregroundStyle(cachedAIInsightsCount > 0 ? .red : .secondary)
                            Spacer()
                            Text("\(cachedAIInsightsCount) 条")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(cachedAIInsightsCount == 0)
                } header: {
                    Text("本机缓存")
                } footer: {
                    if userSelectedLyricsCount > 0 {
                        Text("清除歌词缓存仅清理临时缓存；你在播放页手动选定的 \(userSelectedLyricsCount) 首在线歌词保存在独立用户目录，不会被误删。")
                    } else {
                        Text("清除歌词缓存不会影响你在播放页手动选定的歌词版本。")
                    }
                }
            }

            Section {
                LabeledContent("已记录歌曲", value: "\(history.items.count) 首")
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

                Button("清空本机诊断日志", role: .destructive) {
                    PlaybackDiagnosticsLog.shared.clear()
                    diagnosticLogCount = 0
                }
                .disabled(diagnosticLogCount == 0)
            } header: {
                Text("诊断与问题反馈")
            } footer: {
                Text("遇到歌词错位、进度条异常或卡加载时，可直接在此导出脱敏诊断报告发给开发者排查。")
            }
        }
        .navigationTitle("存储、隐私与诊断")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refreshCounts() }
        .sheet(isPresented: $showDiagnosticReport) {
            DiagnosticReportSheet(snapshot: player.makeDiagnosticSnapshot())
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
            "清除本机 AI 赏析缓存？",
            isPresented: $showAIInsightCacheClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("清除缓存", role: .destructive) {
                if let client = session.client {
                    AIMusicInsightCache.shared.clearAccount(
                        accountKey: NaviLyricsStore.accountCacheKey(for: client)
                    )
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
        diagnosticLogCount = PlaybackDiagnosticsLog.shared.entryCount
        guard let client = session.client, !session.isDemoMode else {
            cachedLyricsCount = 0
            userSelectedLyricsCount = 0
            cachedAIInsightsCount = 0
            return
        }
        let accountKey = NaviLyricsStore.accountCacheKey(for: client)
        cachedLyricsCount = LyricsDiskCache.shared.cachedCount(accountKey: accountKey)
        userSelectedLyricsCount = UserLyricsOverrideStore.shared.overrideCount(accountKey: accountKey)
        cachedAIInsightsCount = AIMusicInsightCache.shared.cachedCount(accountKey: accountKey)
    }
}

// MARK: - Hidden 5-Tap Version Analytics & Error Reporting Sheet

private struct AnalyticsReporterConfigSheet: View {
    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(AnalyticsReporter.self) private var reporter
    @Environment(\.dismiss) private var dismiss

    @State private var connectionResult: (ok: Bool, message: String)?
    @State private var uploadResultMessage: String?

    var body: some View {
        @Bindable var settings = settings
        NavigationStack {
            Form {
                Section {
                    Toggle("自动上报行为埋点与异常日志", isOn: $settings.analyticsAutoReportEnabled)

                    TextField(
                        "NAS 上报地址（如 http://100.124.22.25:8787）",
                        text: $settings.analyticsEndpointURL
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)

                    SecureField("可选校验 Token（未配置留空）", text: $settings.analyticsToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("自托管 NAS 接收服务")
                } footer: {
                    Text("仅向你自己部署在 NAS 上的接收服务发送匿名 UI 交互、精细听歌会话与异常诊断日志，绝不包含服务器密码、Token 或 AI API Key。")
                }

                Section("操作与验证") {
                    Button {
                        Task {
                            let target = settings.analyticsEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? AnalyticsReporter.suggestedEndpoint(from: session.client?.baseURL.absoluteString ?? settings.serverURL)
                                : settings.analyticsEndpointURL
                            connectionResult = await reporter.testConnection(
                                endpointURL: target,
                                token: settings.analyticsToken
                            )
                        }
                    } label: {
                        HStack {
                            Text("测试连接")
                            Spacer()
                            if reporter.isTestingConnection {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(reporter.isTestingConnection || AnalyticsReporter.resolvedBaseURL(settings: settings, activeServerURL: session.client?.baseURL.absoluteString) == nil)

                    if let connectionResult {
                        Label(
                            connectionResult.message,
                            systemImage: connectionResult.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                        )
                        .font(.footnote)
                        .foregroundStyle(connectionResult.ok ? .green : .orange)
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
