import Foundation
import Observation
import Security
import SwiftUI

// MARK: - 歌词/播放设置（对应 MeloX AppSettings 中被歌词渲染使用的成员）
// 默认值取自 MeloX 的 default* 常量，渲染层只读取这些值。

@MainActor
@Observable
final class AppSettings {
    // MARK: 歌词渲染参数（AppleMusicLyricsView 及其共享组件使用）

    // 静态调参范围（动画用）
    static let lyricsFocusPositionRange = 0.05...0.8
    static let lyricsCurrentLineScaleRange = 1.0...1.5
    static let lyricsFocusScaleBounceRange = 0.0...0.5
    static let lyricsFocusScaleBounceDurationRange = 0.15...0.8
    static let lyricsFocusColorLeadTimeRange = -0.3...0.3
    static let lyricsFocusCascadeChaseSpeedGradientRange = 0.0...1.0
    static let lyricsFocusCascadeBounceRange = 0.0...0.8
    static let lyricsFocusCascadeBounceGradientRange = 0.0...1.0

    // 布局与字体
    var lyricsFontSize: Double = 34.0 {
        didSet { defaults.set(lyricsFontSize, forKey: "lyrics.fontSize") }
    }
    var lyricsFontWeight: LyricsFontWeight = .heavy {
        didSet {
            defaults.set(
                lyricsFontWeight.rawValue,
                forKey: "lyrics.fontWeight"
            )
        }
    }
    var lyricsLineSpacing: Double = 28.0 {
        didSet {
            defaults.set(lyricsLineSpacing, forKey: "lyrics.lineSpacing")
        }
    }
    var lyricsCurrentLineScale: Double = 1.02

    // 高亮与聚焦
    var lyricsFocusPosition: Double = 0.25
    var lyricsFocusSnapThreshold: Double = 0.26
    var lyricsFocusColorLeadTime: Double = 0.0
    var lyricsFocusScaleBounceEnabled: Bool = true
    var lyricsFocusScaleBounce: Double = 0.32
    var lyricsFocusScaleBounceDuration: Double = 0.58

    // 级联动画（Apple Music 式逐行级联）
    var lyricsFocusCascadeDelay: Double = 0.021
    var lyricsFocusCascadeDelayIncrease: Double = 0.005
    var lyricsFocusCascadeFollowingDelay: Double = 0.048
    var lyricsFocusCascadeCatchUpRatio: Double = 0.97
    var lyricsFocusCascadeChaseSpeedGradient: Double = 0.70
    var lyricsFocusCascadeDuration: Double = 0.74
    var lyricsFocusCascadeBounceEnabled: Bool = true
    var lyricsFocusCascadeBounce: Double = 0.26
    var lyricsFocusCascadeBounceGradient: Double = 0.85

    // 模糊与暗化
    var lyricsBlurIntensity: Double = 0.8
    var lyricsDimAmount: Double = 1.0
    var lyricsDistanceBlurScale: Double = 1.05
    var lyricsHiddenInterfaceBlurScale: Double = 0.85
    var lyricsUsesUniformDimmingWhileBrowsing: Bool = true
    var appleMusicLyricsScrollHideThreshold: Double = 200.0

    // 辉光与长音
    var lyricsGlowEnabled: Bool = true {
        didSet {
            defaults.set(lyricsGlowEnabled, forKey: "lyrics.glowEnabled")
        }
    }
    var lyricsGlowIntensity: Double = 1.0
    var lyricsGlowLongSyllablesOnly: Bool = true
    var lyricsLongSyllableDetectionMode: LyricsLongSyllableDetectionMode = .character
    var lyricsLongSyllableDurationThreshold: Double = 0.95
    var lyricsLongToneExpansionAmount: Double = 0.05
    var lyricsHighlightGradientWidth: Double = 0.7
    var lyricsHighlightGradientReduction: Double = 0.65

    // 抬升模式与逐字
    var lyricsLiftMode: LyricsLiftMode = .character
    var lyricsWordByWord: Bool = true {
        didSet {
            defaults.set(lyricsWordByWord, forKey: "lyrics.wordByWord")
        }
    }
    var lyricsPseudoWordByWord: Bool = true {
        didSet {
            defaults.set(
                lyricsPseudoWordByWord,
                forKey: "lyrics.pseudoWordByWord"
            )
        }
    }
    var wordByWordLyricsAdvanceTime: TimeInterval = 0.0 {
        didSet {
            defaults.set(
                wordByWordLyricsAdvanceTime,
                forKey: "lyrics.wordAdvanceTime"
            )
        }
    }
    var effectiveLyricsAdvanceTime: TimeInterval = 0.0 {
        didSet {
            defaults.set(
                effectiveLyricsAdvanceTime,
                forKey: "lyrics.lineAdvanceTime"
            )
        }
    }

    // 翻译与罗马音
    var lyricsTranslationEnabled: Bool = true {
        didSet {
            defaults.set(
                lyricsTranslationEnabled,
                forKey: "lyrics.translationEnabled"
            )
        }
    }
    var lyricsTranslationDisplayMode: LyricsTranslationDisplayMode = .focusedLine {
        didSet {
            defaults.set(
                lyricsTranslationDisplayMode.rawValue,
                forKey: "lyrics.translationDisplayMode"
            )
        }
    }
    var lyricsTranslationFontScale: Double = 0.65
    var lyricsTranslationOpacity: Double = 0.9
    var lyricsRomanizationEnabled: Bool = true {
        didSet {
            defaults.set(
                lyricsRomanizationEnabled,
                forKey: "lyrics.romanizationEnabled"
            )
        }
    }
    var lyricsRomanizationDisplayMode: LyricsTranslationDisplayMode = .focusedLine {
        didSet {
            defaults.set(
                lyricsRomanizationDisplayMode.rawValue,
                forKey: "lyrics.romanizationDisplayMode"
            )
        }
    }
    var lyricsRomanizationFontScale: Double = 0.65
    var lyricsRomanizationOpacity: Double = 0.9

    // 交互
    var lyricsAutoFollow: Bool = true {
        didSet {
            defaults.set(lyricsAutoFollow, forKey: "lyrics.autoFollow")
        }
    }
    var lyricsFollowDelay: Double = 0.35
    var lyricsTapToSeek: Bool = true {
        didSet {
            defaults.set(lyricsTapToSeek, forKey: "lyrics.tapToSeek")
        }
    }
    var lyricsLongPressToShare: Bool = false {
        didSet {
            defaults.set(
                lyricsLongPressToShare,
                forKey: "lyrics.longPressToShare"
            )
        }
    }
    var lyricsInterludeCountdownEnabled: Bool = true {
        didSet {
            defaults.set(
                lyricsInterludeCountdownEnabled,
                forKey: "lyrics.interludeCountdown"
            )
        }
    }
    var lyricsHighFrameRateEnabled: Bool = true {
        didSet {
            defaults.set(
                lyricsHighFrameRateEnabled,
                forKey: "lyrics.highFrameRate"
            )
        }
    }
    var onlineLyricsFallbackEnabled: Bool = true {
        didSet {
            defaults.set(
                onlineLyricsFallbackEnabled,
                forKey: "lyrics.onlineFallbackEnabled"
            )
            if oldValue != onlineLyricsFallbackEnabled {
                NaviLyricsStore.clearSharedCache()
            }
        }
    }

    // MARK: 播放、音质与同步策略

    var cellularStreamingQuality: CellularStreamingQuality = .originalLossless {
        didSet {
            guard !isLoadingPlaybackPreferences else { return }
            defaults.set(
                cellularStreamingQuality.rawValue,
                forKey: "playback.cellularStreamingQuality"
            )
        }
    }
    var pauseFLACPrefetchOnCellular: Bool = true {
        didSet {
            guard !isLoadingPlaybackPreferences else { return }
            defaults.set(
                pauseFLACPrefetchOnCellular,
                forKey: "playback.pauseFLACPrefetchOnCellular"
            )
        }
    }
    var scrobbleEnabled: Bool = true {
        didSet {
            guard !isLoadingPlaybackPreferences else { return }
            defaults.set(scrobbleEnabled, forKey: "playback.scrobbleEnabled")
        }
    }
    var crossfadeOption: CrossfadeOption = .fourSeconds {
        didSet {
            guard !isLoadingPlaybackPreferences else { return }
            defaults.set(crossfadeOption.rawValue, forKey: "playback.crossfadeSeconds")
        }
    }
    var skipCrossfadeForSameAlbum: Bool = true {
        didSet {
            guard !isLoadingPlaybackPreferences else { return }
            defaults.set(
                skipCrossfadeForSameAlbum,
                forKey: "playback.skipCrossfadeForSameAlbum"
            )
        }
    }

    // MARK: 网络通道与 NAS 伴侣服务（家庭内网 / 外网远程双线路）

    var localServerURL: String = "" {
        didSet {
            guard !isLoadingPlaybackPreferences else { return }
            defaults.set(localServerURL, forKey: "connection.localServerURL")
            NASRouteManager.shared.invalidateCachedCompanionRoute()
        }
    }
    var localAnalyticsEndpointURL: String = "" {
        didSet {
            guard !isLoadingPlaybackPreferences else { return }
            defaults.set(localAnalyticsEndpointURL, forKey: "analytics.localEndpointURL")
            NASRouteManager.shared.invalidateCachedCompanionRoute()
        }
    }
    var analyticsAutoReportEnabled: Bool = false {
        didSet {
            guard !isLoadingPlaybackPreferences else { return }
            defaults.set(analyticsAutoReportEnabled, forKey: "analytics.autoReportEnabled")
        }
    }
    var analyticsEndpointURL: String = "" {
        didSet {
            guard !isLoadingPlaybackPreferences else { return }
            defaults.set(analyticsEndpointURL, forKey: "analytics.endpointURL")
            NASRouteManager.shared.invalidateCachedCompanionRoute()
        }
    }
    var analyticsToken: String = "" {
        didSet {
            guard !isLoadingPlaybackPreferences else { return }
            let trimmed = analyticsToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                analyticsTokenStore.delete()
            } else {
                _ = analyticsTokenStore.save(trimmed)
            }
            defaults.removeObject(forKey: "analytics.token")
        }
    }
    var vaultAutoBackupEnabled: Bool = false {
        didSet {
            guard !isLoadingPlaybackPreferences else { return }
            defaults.set(vaultAutoBackupEnabled, forKey: "vault.autoBackupEnabled")
        }
    }

    func streamingParameters(isCellular: Bool) -> (format: String, maxBitRate: Int?) {
        guard isCellular else { return ("raw", nil) }
        return cellularStreamingQuality.streamParameters
    }

    func shouldPrefetchLosslessFLAC(isCellular: Bool) -> Bool {
        guard isCellular else { return true }
        return cellularStreamingQuality == .originalLossless && !pauseFLACPrefetchOnCellular
    }

    // MARK: AI 助手（DeepSeek）

    var aiEnabled: Bool = true {
        didSet {
            guard !isLoadingAIPreferences else { return }
            defaults.set(aiEnabled, forKey: "ai.enabled")
        }
    }
    var aiBaseURL: String = AIConfiguration.defaultBaseURL {
        didSet {
            guard !isLoadingAIPreferences else { return }
            defaults.set(aiBaseURL, forKey: "ai.baseURL")
        }
    }
    var aiModel: String = AIConfiguration.defaultModel {
        didSet {
            guard !isLoadingAIPreferences else { return }
            defaults.set(aiModel, forKey: "ai.model")
        }
    }
    var aiRadioAnalysis = false {
        didSet {
            guard !isLoadingAIPreferences else { return }
            defaults.set(aiRadioAnalysis, forKey: "ai.radioAnalysis")
        }
    }
    var museAcousticRadioEnabled = false {
        didSet {
            guard !isLoadingAIPreferences else { return }
            defaults.set(museAcousticRadioEnabled, forKey: "muse.acousticRadioEnabled")
        }
    }
    var appleReunionEnabled = false {
        didSet {
            guard !isLoadingAIPreferences else { return }
            defaults.set(appleReunionEnabled, forKey: "reunion.appleHistoryEnabled")
        }
    }
    var appearancePreference: AppAppearancePreference = .system {
        didSet {
            guard !isLoadingPlaybackPreferences else { return }
            defaults.set(appearancePreference.rawValue, forKey: "appearance.preference")
        }
    }
    var playerDefaultView: PlayerDefaultViewPreference = .rememberLast {
        didSet {
            guard !isLoadingPlaybackPreferences else { return }
            defaults.set(playerDefaultView.rawValue, forKey: "player.defaultView")
        }
    }
    var playerLastUsedCoverFocus: Bool = false {
        didSet {
            guard !isLoadingPlaybackPreferences else { return }
            defaults.set(playerLastUsedCoverFocus, forKey: "player.lastUsedCoverFocus")
        }
    }
    var coverVinylSpinEnabled: Bool = true {
        didSet {
            guard !isLoadingPlaybackPreferences else { return }
            defaults.set(coverVinylSpinEnabled, forKey: "player.coverVinylSpinEnabled")
        }
    }
    var lockScreenLyricsEnabled: Bool = true {
        didSet {
            guard !isLoadingPlaybackPreferences else { return }
            defaults.set(lockScreenLyricsEnabled, forKey: "player.lockScreenLyricsEnabled")
            onLockScreenLyricsChanged?()
        }
    }
    @ObservationIgnored var onLockScreenLyricsChanged: (() -> Void)?

    var aiAutoTranslateLyrics: Bool = true {
        didSet {
            guard !isLoadingAIPreferences else { return }
            defaults.set(aiAutoTranslateLyrics, forKey: "ai.autoTranslateLyrics")
        }
    }
    var aiAutoSongInsight: Bool = true {
        didSet {
            guard !isLoadingAIPreferences else { return }
            defaults.set(aiAutoSongInsight, forKey: "ai.autoSongInsight")
        }
    }
    var aiAutoAlbumInsight: Bool = true {
        didSet {
            guard !isLoadingAIPreferences else { return }
            defaults.set(aiAutoAlbumInsight, forKey: "ai.autoAlbumInsight")
        }
    }
    var aiAutoArtistInsight: Bool = true {
        didSet {
            guard !isLoadingAIPreferences else { return }
            defaults.set(aiAutoArtistInsight, forKey: "ai.autoArtistInsight")
        }
    }
    var aiAPIKey: String = "" {
        didSet {
            guard !isLoadingAIPreferences else { return }
            let trimmed = aiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                aiKeyStore.delete()
            } else {
                _ = aiKeyStore.save(trimmed)
            }
        }
    }

    var aiConfiguration: AIConfiguration? {
        guard aiEnabled else { return nil }
        let config = AIConfiguration(
            baseURL: aiBaseURL,
            model: aiModel,
            apiKey: aiAPIKey
        )
        return config.isUsable ? config : nil
    }

    // MARK: 服务器

    var serverURL = ""
    var username = ""
    var password = ""
    private(set) var credentialStorageWarning: String?

    // MARK: 持久化

    private let defaults: UserDefaults
    private let credentialStore: any PasswordCredentialStore
    private let aiKeyStore: any PasswordCredentialStore
    private let analyticsTokenStore: any PasswordCredentialStore
    private var isLoadingAIPreferences = false
    private var isLoadingPlaybackPreferences = false
    private static let securePasswordFlag = "connection.passwordSavedSecurely"
    private static let canonicalAccountByUserKey = "account.canonicalByUser.v1"

    init(
        defaults: UserDefaults = .standard,
        credentialStore: any PasswordCredentialStore = PasswordKeychain(),
        aiKeyStore: any PasswordCredentialStore = AIAPIKeyKeychain(),
        analyticsTokenStore: any PasswordCredentialStore = AnalyticsTokenKeychain()
    ) {
        self.defaults = defaults
        self.credentialStore = credentialStore
        self.aiKeyStore = aiKeyStore
        self.analyticsTokenStore = analyticsTokenStore
        load()
        loadLyricsPreferences()
        loadPlaybackPreferences()
        loadAIPreferences()
    }

    func save() {
        defaults.set(serverURL, forKey: "serverURL")
        defaults.set(username, forKey: "username")
        let saved = credentialStore.save(password)
        defaults.set(saved, forKey: Self.securePasswordFlag)
        defaults.removeObject(forKey: "password")
        if saved {
            credentialStorageWarning = nil
        } else {
            credentialStore.delete()
            credentialStorageWarning = "系统安全存储暂不可用，密码仅保留到本次运行结束；下次连接需重新输入。"
        }
    }

    func load() {
        serverURL = defaults.string(forKey: "serverURL") ?? ""
        username = defaults.string(forKey: "username") ?? ""
        if defaults.object(forKey: Self.securePasswordFlag) as? Bool != false,
           let savedPassword = credentialStore.load() {
            password = savedPassword
            defaults.removeObject(forKey: "password")
            credentialStorageWarning = nil
        } else if let legacyPassword = defaults.string(forKey: "password"),
                  !legacyPassword.isEmpty {
            // Migrate existing installations without asking the user to
            // enter the NAS password again.
            password = legacyPassword
            save()
        } else {
            password = ""
            credentialStorageWarning = nil
        }
        if !serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = canonicalAccountID(forUsername: username, fallbackServerURL: serverURL)
        }
    }

    /// Returns a stable, route-independent canonical account identifier for `username`.
    /// Editing or switching between LAN IP, Tailscale IP, or public domain NEVER changes
    /// the returned account ID, keeping all local stores and NAS backups unified.
    func canonicalAccountID(forUsername username: String, fallbackServerURL: String) -> String {
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty else { return "" }

        var registry = defaults.dictionary(forKey: Self.canonicalAccountByUserKey) as? [String: String] ?? [:]
        if let existing = registry[cleanUser], !existing.isEmpty {
            return existing
        }

        let normalizedFallback = ServerAddress.normalizedURL(from: fallbackServerURL)?.absoluteString
            ?? fallbackServerURL
        let created = LibraryIdentity.account(serverURL: normalizedFallback, username: cleanUser)
        registry[cleanUser] = created
        defaults.set(registry, forKey: Self.canonicalAccountByUserKey)
        return created
    }

    func updateServerRoutes(primaryURL: String, localURL: String) {
        let cleanPrimary = primaryURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLocal = localURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanPrimary.isEmpty {
            if let normalized = ServerAddress.normalizedURL(from: cleanPrimary) {
                self.serverURL = normalized.absoluteString
            } else {
                self.serverURL = cleanPrimary
            }
            defaults.set(self.serverURL, forKey: "serverURL")
        }
        self.localServerURL = cleanLocal
        NASRouteManager.shared.invalidateCachedCompanionRoute()
    }

    var hasSavedConnection: Bool {
        !serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !password.isEmpty
    }

    func updateConnection(
        serverURL: String,
        username: String,
        password: String
    ) {
        self.serverURL = serverURL
        self.username = username
        self.password = password
        _ = canonicalAccountID(forUsername: username, fallbackServerURL: serverURL)
        NASRouteManager.shared.invalidateCachedCompanionRoute()
        save()
    }

    func clearConnection() {
        serverURL = ""
        username = ""
        password = ""
        credentialStorageWarning = nil
        defaults.removeObject(forKey: "serverURL")
        defaults.removeObject(forKey: "username")
        defaults.removeObject(forKey: "password")
        defaults.removeObject(forKey: Self.securePasswordFlag)
        credentialStore.delete()
    }

    func resetLyricsPreferences() {
        lyricsFontSize = 34
        lyricsFontWeight = .heavy
        lyricsLineSpacing = 28
        lyricsGlowEnabled = true
        lyricsWordByWord = true
        lyricsPseudoWordByWord = true
        wordByWordLyricsAdvanceTime = 0
        effectiveLyricsAdvanceTime = 0
        lyricsTranslationEnabled = true
        lyricsTranslationDisplayMode = .focusedLine
        lyricsRomanizationEnabled = true
        lyricsRomanizationDisplayMode = .focusedLine
        lyricsAutoFollow = true
        lyricsTapToSeek = true
        lyricsLongPressToShare = false
        lyricsInterludeCountdownEnabled = true
        lyricsHighFrameRateEnabled = true
        onlineLyricsFallbackEnabled = true
    }

    /// 逐字歌词和普通逐行歌词可以分别调节提前量。
    func effectiveLyricsAdvanceTime(
        hasSyllableSyncedLyrics: Bool
    ) -> TimeInterval {
        hasSyllableSyncedLyrics
            ? wordByWordLyricsAdvanceTime
            : effectiveLyricsAdvanceTime
    }

    func effectiveLyricsAdvanceTime(
        for lyrics: [LyricLine]
    ) -> TimeInterval {
        effectiveLyricsAdvanceTime(
            hasSyllableSyncedLyrics: lyrics.contains {
                $0.isSyllableSynced
            }
        )
    }

    private func loadLyricsPreferences() {
        if defaults.object(forKey: "lyrics.fontSize") != nil {
            lyricsFontSize = min(
                max(defaults.double(forKey: "lyrics.fontSize"), 24),
                48
            )
        }
        if let rawValue = defaults.string(forKey: "lyrics.fontWeight"),
           let value = LyricsFontWeight(rawValue: rawValue) {
            lyricsFontWeight = value
        }
        if defaults.object(forKey: "lyrics.lineSpacing") != nil {
            lyricsLineSpacing = min(
                max(defaults.double(forKey: "lyrics.lineSpacing"), 12),
                40
            )
        }
        if defaults.object(forKey: "lyrics.wordAdvanceTime") != nil {
            wordByWordLyricsAdvanceTime = min(
                max(defaults.double(forKey: "lyrics.wordAdvanceTime"), -1),
                1
            )
        }
        if defaults.object(forKey: "lyrics.lineAdvanceTime") != nil {
            effectiveLyricsAdvanceTime = min(
                max(defaults.double(forKey: "lyrics.lineAdvanceTime"), -1),
                1
            )
        }
        loadBoolean("lyrics.glowEnabled", into: &lyricsGlowEnabled)
        loadBoolean("lyrics.wordByWord", into: &lyricsWordByWord)
        loadBoolean(
            "lyrics.pseudoWordByWord",
            into: &lyricsPseudoWordByWord
        )
        loadBoolean(
            "lyrics.translationEnabled",
            into: &lyricsTranslationEnabled
        )
        loadBoolean(
            "lyrics.romanizationEnabled",
            into: &lyricsRomanizationEnabled
        )
        loadBoolean("lyrics.autoFollow", into: &lyricsAutoFollow)
        loadBoolean("lyrics.tapToSeek", into: &lyricsTapToSeek)
        loadBoolean(
            "lyrics.longPressToShare",
            into: &lyricsLongPressToShare
        )
        loadBoolean(
            "lyrics.interludeCountdown",
            into: &lyricsInterludeCountdownEnabled
        )
        loadBoolean(
            "lyrics.highFrameRate",
            into: &lyricsHighFrameRateEnabled
        )
        loadBoolean(
            "lyrics.onlineFallbackEnabled",
            into: &onlineLyricsFallbackEnabled
        )
        if let rawValue = defaults.string(
            forKey: "lyrics.translationDisplayMode"
        ), let value = LyricsTranslationDisplayMode(rawValue: rawValue) {
            lyricsTranslationDisplayMode = value
        }
        if let rawValue = defaults.string(
            forKey: "lyrics.romanizationDisplayMode"
        ), let value = LyricsTranslationDisplayMode(rawValue: rawValue) {
            lyricsRomanizationDisplayMode = value
        }
    }

    func resetAIPreferences() {
        aiBaseURL = AIConfiguration.defaultBaseURL
        aiModel = AIConfiguration.defaultModel
        aiRadioAnalysis = false
        aiAutoTranslateLyrics = true
        aiAutoSongInsight = true
        aiAutoAlbumInsight = true
        aiAutoArtistInsight = true
    }

    private func loadPlaybackPreferences() {
        isLoadingPlaybackPreferences = true
        defer { isLoadingPlaybackPreferences = false }
        if let rawValue = defaults.string(forKey: "playback.cellularStreamingQuality"),
           let value = CellularStreamingQuality(rawValue: rawValue) {
            cellularStreamingQuality = value
        }
        loadBoolean(
            "playback.pauseFLACPrefetchOnCellular",
            into: &pauseFLACPrefetchOnCellular
        )
        loadBoolean(
            "playback.scrobbleEnabled",
            into: &scrobbleEnabled
        )
        if defaults.object(forKey: "playback.crossfadeSeconds") != nil,
           let option = CrossfadeOption(rawValue: defaults.integer(forKey: "playback.crossfadeSeconds")) {
            crossfadeOption = option
        }
        loadBoolean(
            "playback.skipCrossfadeForSameAlbum",
            into: &skipCrossfadeForSameAlbum
        )
        localServerURL = defaults.string(forKey: "connection.localServerURL") ?? ""
        localAnalyticsEndpointURL = defaults.string(forKey: "analytics.localEndpointURL") ?? ""
        loadBoolean(
            "analytics.autoReportEnabled",
            into: &analyticsAutoReportEnabled
        )
        analyticsEndpointURL = defaults.string(forKey: "analytics.endpointURL") ?? ""
        if let savedToken = analyticsTokenStore.load(), !savedToken.isEmpty {
            analyticsToken = savedToken
            defaults.removeObject(forKey: "analytics.token")
        } else if let legacyToken = defaults.string(forKey: "analytics.token"),
                  !legacyToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            analyticsToken = legacyToken.trimmingCharacters(in: .whitespacesAndNewlines)
            _ = analyticsTokenStore.save(analyticsToken)
            defaults.removeObject(forKey: "analytics.token")
        } else {
            analyticsToken = ""
        }
        loadBoolean(
            "vault.autoBackupEnabled",
            into: &vaultAutoBackupEnabled
        )
        if let rawAppearance = defaults.string(forKey: "appearance.preference"),
           let value = AppAppearancePreference(rawValue: rawAppearance) {
            appearancePreference = value
        }
        if let rawDefaultView = defaults.string(forKey: "player.defaultView"),
           let value = PlayerDefaultViewPreference(rawValue: rawDefaultView) {
            playerDefaultView = value
        }
        loadBoolean("player.lastUsedCoverFocus", into: &playerLastUsedCoverFocus)
        loadBoolean("player.coverVinylSpinEnabled", into: &coverVinylSpinEnabled)
        loadBoolean("player.lockScreenLyricsEnabled", into: &lockScreenLyricsEnabled)
    }

    private func loadAIPreferences() {
        isLoadingAIPreferences = true
        defer { isLoadingAIPreferences = false }
        loadBoolean("ai.enabled", into: &aiEnabled)
        if let savedBaseURL = defaults.string(forKey: "ai.baseURL"),
           !savedBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            aiBaseURL = savedBaseURL
        }
        if let savedModel = defaults.string(forKey: "ai.model")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !savedModel.isEmpty {
            if AIConfiguration.legacyModels.contains(savedModel.lowercased()) {
                aiModel = AIConfiguration.defaultModel
                defaults.set(aiModel, forKey: "ai.model")
            } else {
                aiModel = savedModel
            }
        }
        loadBoolean("ai.radioAnalysis", into: &aiRadioAnalysis)
        loadBoolean("muse.acousticRadioEnabled", into: &museAcousticRadioEnabled)
        loadBoolean("reunion.appleHistoryEnabled", into: &appleReunionEnabled)
        loadBoolean("ai.autoTranslateLyrics", into: &aiAutoTranslateLyrics)
        loadBoolean("ai.autoSongInsight", into: &aiAutoSongInsight)
        loadBoolean("ai.autoAlbumInsight", into: &aiAutoAlbumInsight)
        loadBoolean("ai.autoArtistInsight", into: &aiAutoArtistInsight)
        aiAPIKey = aiKeyStore.load() ?? ""
    }

    private func loadBoolean(_ key: String, into value: inout Bool) {
        guard defaults.object(forKey: key) != nil else { return }
        value = defaults.bool(forKey: key)
    }
}

nonisolated enum PlayerDefaultViewPreference: String, CaseIterable, Identifiable, Sendable {
    case rememberLast
    case lyrics
    case coverFocus

    var id: String { rawValue }

    var title: String {
        switch self {
        case .rememberLast: "记住上次视图"
        case .lyrics: "始终全屏歌词"
        case .coverFocus: "始终封面聚焦"
        }
    }
}

nonisolated enum CellularStreamingQuality: String, CaseIterable, Identifiable, Sendable {
    case originalLossless
    case aac320
    case aac192
    case mp3_320

    var id: String { rawValue }

    var title: String {
        switch self {
        case .originalLossless: "原声无损（默认）"
        case .aac320: "高清省流（AAC 320k）"
        case .aac192: "标准省流（AAC 192k）"
        case .mp3_320: "通用高清（MP3 320k）"
        }
    }

    var shortSummary: String {
        switch self {
        case .originalLossless: "外出无损"
        case .aac320: "外出高清"
        case .aac192: "外出标准"
        case .mp3_320: "外出高清"
        }
    }

    var streamParameters: (format: String, maxBitRate: Int?) {
        switch self {
        case .originalLossless: ("raw", nil)
        case .aac320: ("aac", 320)
        case .aac192: ("aac", 192)
        case .mp3_320: ("mp3", 320)
        }
    }

    var isTranscoded: Bool {
        self != .originalLossless
    }
}

@MainActor
protocol PasswordCredentialStore {
    func load() -> String?
    func save(_ password: String) -> Bool
    func delete()
}

struct PasswordKeychain: PasswordCredentialStore {
    private static let service = "com.makeapp.NaviLyrics.navidrome"
    private static let account = "saved-password"

    func load() -> String? {
        var query = Self.baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item)
                == errSecSuccess,
              let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    func save(_ password: String) -> Bool {
        guard let data = password.data(using: .utf8) else { return false }
        let attributes = [kSecValueData as String: data]
        let status = SecItemUpdate(
            Self.baseQuery as CFDictionary,
            attributes as CFDictionary
        )
        if status == errSecSuccess {
            return true
        }
        if status == errSecItemNotFound {
            var item = Self.baseQuery
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] =
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    func delete() {
        SecItemDelete(Self.baseQuery as CFDictionary)
    }

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

struct AIAPIKeyKeychain: PasswordCredentialStore {
    private static let service = "com.makeapp.NaviLyrics.ai"
    private static let account = "deepseek-api-key"

    func load() -> String? {
        var query = Self.baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item)
                == errSecSuccess,
              let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    func save(_ apiKey: String) -> Bool {
        guard let data = apiKey.data(using: .utf8) else { return false }
        let attributes = [kSecValueData as String: data]
        let status = SecItemUpdate(
            Self.baseQuery as CFDictionary,
            attributes as CFDictionary
        )
        if status == errSecSuccess {
            return true
        }
        if status == errSecItemNotFound {
            var item = Self.baseQuery
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] =
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    func delete() {
        SecItemDelete(Self.baseQuery as CFDictionary)
    }

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

struct AnalyticsTokenKeychain: PasswordCredentialStore {
    private static let service = "com.makeapp.NaviLyrics.analytics"
    private static let account = "nas-companion-token"

    func load() -> String? {
        var query = Self.baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item)
                == errSecSuccess,
              let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    func save(_ token: String) -> Bool {
        guard let data = token.data(using: .utf8) else { return false }
        let attributes = [kSecValueData as String: data]
        let status = SecItemUpdate(
            Self.baseQuery as CFDictionary,
            attributes as CFDictionary
        )
        if status == errSecSuccess {
            return true
        }
        if status == errSecItemNotFound {
            var item = Self.baseQuery
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] =
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    func delete() {
        SecItemDelete(Self.baseQuery as CFDictionary)
    }

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}
