import Foundation
import SwiftUI
import UIKit

struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(PlayerStore.self) private var player
    @Environment(ListeningHistoryStore.self) private var history
    @Environment(PlaybackBehaviorStore.self) private var behavior
    @Environment(PersonalizedRecommendationCache.self) private var recommendationCache
    @Environment(\.dismiss) private var dismiss
    @State private var showSignOutConfirmation = false
    @State private var showResetConfirmation = false
    @State private var showHistoryClearConfirmation = false
    @State private var showLyricsCacheClearConfirmation = false
    @State private var showAIInsightCacheClearConfirmation = false
    @State private var showDiagnosticReport = false
    @State private var diagnosticLogCount = 0
    @State private var cachedLyricsCount = 0
    @State private var cachedAIInsightsCount = 0
    @State private var isTestingAI = false
    @State private var aiConnectionMessage: String?
    @State private var aiConnectionSucceeded = false

    var body: some View {
        @Bindable var settings = settings

        NavigationStack {
            Form {
                connectionSection

                aiAssistantSection

                Section("歌词外观") {
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent(
                            "字号",
                            value: "\(Int(settings.lyricsFontSize)) pt"
                        )
                        Slider(
                            value: $settings.lyricsFontSize,
                            in: 24...48,
                            step: 1
                        )
                        .accessibilityLabel("歌词字号")
                    }

                    Picker(
                        "字重",
                        selection: $settings.lyricsFontWeight
                    ) {
                        ForEach(LyricsFontWeight.allCases) { weight in
                            Text(weight.title).tag(weight)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent(
                            "行间距",
                            value: "\(Int(settings.lyricsLineSpacing)) pt"
                        )
                        Slider(
                            value: $settings.lyricsLineSpacing,
                            in: 12...40,
                            step: 1
                        )
                        .accessibilityLabel("歌词行间距")
                    }
                }

                Section("歌词内容") {
                    Toggle(
                        "显示翻译",
                        isOn: $settings.lyricsTranslationEnabled
                    )
                    if settings.lyricsTranslationEnabled {
                        Picker(
                            "翻译显示",
                            selection:
                                $settings.lyricsTranslationDisplayMode
                        ) {
                            ForEach(
                                LyricsTranslationDisplayMode.allCases
                            ) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                    }

                    Toggle(
                        "显示罗马音",
                        isOn: $settings.lyricsRomanizationEnabled
                    )
                    if settings.lyricsRomanizationEnabled {
                        Picker(
                            "罗马音显示",
                            selection:
                                $settings.lyricsRomanizationDisplayMode
                        ) {
                            ForEach(
                                LyricsTranslationDisplayMode.allCases
                            ) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                    }
                }

                Section {
                    Toggle(
                        "无歌词时自动匹配在线歌词 (LRCLIB)",
                        isOn: $settings.onlineLyricsFallbackEnabled
                    )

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
                    }
                } header: {
                    Text("歌词来源与缓存")
                } footer: {
                    Text("优先读取本机缓存与 Navidrome 服务器歌词；服务器暂无歌词时自动查询公开的 LRCLIB 歌词库并回写到本机缓存。Navidrome API 暂不支持直接写回服务器，可在播放页「…」菜单中导出 .lrc 文件。")
                }

                Section {
                    timingSlider(
                        title: "逐行歌词",
                        value: $settings.effectiveLyricsAdvanceTime
                    )
                    timingSlider(
                        title: "逐字歌词",
                        value: $settings.wordByWordLyricsAdvanceTime
                    )
                } header: {
                    Text("歌词同步")
                } footer: {
                    Text("正值会让高亮更早出现，负值会让高亮更晚出现。")
                }

                Section {
                    Toggle(
                        "逐字高亮",
                        isOn: $settings.lyricsWordByWord
                    )
                    Toggle(
                        "普通歌词模拟逐字",
                        isOn: $settings.lyricsPseudoWordByWord
                    )
                    .disabled(!settings.lyricsWordByWord)
                    Toggle(
                        "歌词辉光",
                        isOn: $settings.lyricsGlowEnabled
                    )
                    Toggle(
                        "间奏倒计时",
                        isOn: $settings.lyricsInterludeCountdownEnabled
                    )
                    Toggle(
                        "高帧率动画",
                        isOn: $settings.lyricsHighFrameRateEnabled
                    )
                } header: {
                    Text("动画与性能")
                } footer: {
                    Text(
                        "关闭高帧率后歌词动画降至 24 帧刷新，可进一步降低设备发热与电量消耗。"
                    )
                }

                Section("歌词交互") {
                    Toggle(
                        "滚动后自动跟随播放",
                        isOn: $settings.lyricsAutoFollow
                    )
                    Toggle(
                        "点击歌词跳转",
                        isOn: $settings.lyricsTapToSeek
                    )
                    Toggle(
                        "长按歌词分享",
                        isOn: $settings.lyricsLongPressToShare
                    )
                }

                Section {
                    Button("恢复默认歌词设置") {
                        showResetConfirmation = true
                    }
                }

                historySection

                diagnosticsSection

                accountActionsSection
            }
            .navigationTitle("设置")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                refreshCachedLyricsCount()
                refreshCachedAIInsightsCount()
                diagnosticLogCount = PlaybackDiagnosticsLog.shared.entryCount
            }
            .sheet(isPresented: $showDiagnosticReport) {
                DiagnosticReportSheet(
                    snapshot: player.makeDiagnosticSnapshot()
                )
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
                    refreshCachedAIInsightsCount()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将清除当前音乐库在本机保存的歌曲、专辑与歌单 AI 赏析缓存，下次打开时会重新生成。")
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
                    refreshCachedLyricsCount()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将清除当前音乐库在本机保存的歌词缓存（含已缓存的 LRCLIB 歌词），下次播放时会重新获取。")
            }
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
            } message: {
                Text("这会清除当前账号在本机的播放历史、偏好记录和推荐缓存，不影响其他账号或服务器上的收藏。")
            }
        }
    }

    private var connectionSection: some View {
        Section("当前音乐库") {
            if session.isDemoMode {
                Label("开发演示模式", systemImage: "hammer.fill")
                    .foregroundStyle(.orange)
                Text("当前使用本地虚拟音乐库，不连接 NAS，不会修改真实服务器数据。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            LabeledContent("服务器") {
                Text(
                    session.isDemoMode
                        ? "本地演示数据"
                        : settings.serverURL
                )
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(2)
            }
            if !session.isDemoMode {
                LabeledContent("用户名", value: settings.username)
                Label("连接正常", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
            if !session.isDemoMode,
               let warning = settings.credentialStorageWarning {
                Label(
                    warning,
                    systemImage: "exclamationmark.shield.fill"
                )
                .font(.footnote)
                .foregroundStyle(.orange)
            }
        }
    }

    private var historySection: some View {
        Section {
            LabeledContent("已记录歌曲", value: historyCountText)
            Button("清除本机播放记录", role: .destructive) {
                showHistoryClearConfirmation = true
            }
            .disabled(history.items.isEmpty && behavior.items.isEmpty && !recommendationCache.hasCachedRecommendations)
        } header: {
            Text("本机播放记录")
        } footer: {
            Text("播放记录只保存在本机，不会上传到 Navidrome。")
        }
    }

    private var historyCountText: String {
        String(history.items.count) + " 首"
    }

    private func timingSlider(
        title: String,
        value: Binding<TimeInterval>
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent(
                title,
                value: String(format: "%+.2f 秒", value.wrappedValue)
            )
            Slider(value: value, in: -1...1, step: 0.05)
                .accessibilityLabel("\(title)时间校准")
                .accessibilityValue(
                    String(format: "%+.2f 秒", value.wrappedValue)
                )
        }
    }

    private var diagnosticsSection: some View {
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
            Text("遇到歌词错位、进度条异常或卡加载时，可直接在此处或播放页「…」菜单生成脱敏诊断报告并复制/隔空投送发给开发者排查。")
        }
    }

    private var accountActionsSection: some View {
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
            Text(
                session.isDemoMode
                    ? "演示数据只保存在本次运行中；退出演示不会清除已保存的真实连接。"
                    : "更换连接会返回登录页并保留当前内容供修改；退出登录会清除账号与播放记录。"
            )
        }
    }

    private var aiAssistantSection: some View {
        @Bindable var settings = settings
        return Section {
            Toggle("启用 AI 能力", isOn: $settings.aiEnabled)

            if settings.aiEnabled {
                HStack(spacing: 8) {
                    SecureField(
                        "DeepSeek API Key (sk-...)",
                        text: $settings.aiAPIKey
                    )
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
                    TextField(
                        AIConfiguration.defaultBaseURL,
                        text: $settings.aiBaseURL
                    )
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
                    TextField(
                        AIConfiguration.defaultModel,
                        text: $settings.aiModel
                    )
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .foregroundStyle(.secondary)
                    .onChange(of: settings.aiModel) { _, _ in
                        aiConnectionMessage = nil
                    }
                }

                Toggle(
                    "外语歌词无中文译文时自动翻译",
                    isOn: $settings.aiAutoTranslateLyrics
                )

                Button {
                    Task { await testAIConnection() }
                } label: {
                    HStack {
                        Label("测试 DeepSeek 连接", systemImage: "sparkles")
                        Spacer()
                        if isTestingAI {
                            ProgressView()
                                .controlSize(.small)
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

                if !session.isDemoMode, session.client != nil {
                    Button {
                        showAIInsightCacheClearConfirmation = true
                    } label: {
                        HStack {
                            Text("清除本机 AI 赏析缓存")
                                .foregroundStyle(
                                    cachedAIInsightsCount > 0 ? .red : .secondary
                                )
                            Spacer()
                            Text("\(cachedAIInsightsCount) 条")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(cachedAIInsightsCount == 0)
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
            Text("AI 助手（DeepSeek）")
        } footer: {
            Text("默认使用 DeepSeek V4（deepseek-flash，基于 V4.1-Flash，也可切换 deepseek-v4-pro；已针对 V4 自动关闭默认思考模式以保证响应速度与 JSON 稳定）。API Key 仅保存在本机系统 Keychain，不写入代码也不上传至 Navidrome；翻译与赏析结果会自动缓存在本机。")
        }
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
        guard let configuration = settings.aiConfiguration, !isTestingAI else {
            return
        }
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

    private func refreshCachedLyricsCount() {
        guard let client = session.client, !session.isDemoMode else {
            cachedLyricsCount = 0
            return
        }
        let accountKey = NaviLyricsStore.accountCacheKey(for: client)
        cachedLyricsCount = LyricsDiskCache.shared.cachedCount(accountKey: accountKey)
    }

    private func refreshCachedAIInsightsCount() {
        guard let client = session.client, !session.isDemoMode else {
            cachedAIInsightsCount = 0
            return
        }
        let accountKey = NaviLyricsStore.accountCacheKey(for: client)
        cachedAIInsightsCount = AIMusicInsightCache.shared.cachedCount(accountKey: accountKey)
    }
}
