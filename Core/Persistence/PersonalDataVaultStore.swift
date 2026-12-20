import CryptoKit
import Foundation
import Observation

nonisolated struct PersonalVaultCounts: Codable, Equatable, Sendable {
    let aiInsights: Int
    let aiTranslations: Int
    let skippedLyrics: Int
    let translatedLyrics: Int
    let userLyricsOverrides: Int
    let listeningHistory: Int
    let playbackBehavior: Int
    let snoozedTracks: Int
    let listeningSessions: Int

    static let empty = PersonalVaultCounts(
        aiInsights: 0,
        aiTranslations: 0,
        skippedLyrics: 0,
        translatedLyrics: 0,
        userLyricsOverrides: 0,
        listeningHistory: 0,
        playbackBehavior: 0,
        snoozedTracks: 0,
        listeningSessions: 0
    )

    var aiArchiveTotal: Int {
        aiInsights + aiTranslations
    }

    var totalMeaningfulItems: Int {
        aiInsights + aiTranslations + userLyricsOverrides + listeningHistory + listeningSessions
    }
}

nonisolated struct PersonalVaultManifest: Codable, Equatable, Sendable {
    let status: String
    let accountHash: String
    let schemaVersion: Int?
    let updatedAt: String?
    let sizeBytes: Int?
    let compressedBytes: Int?
    let sha256: String?
    let snapshotCount: Int?
    let lastDeviceModel: String?
    let lastAppVersion: String?
    let counts: PersonalVaultCounts?

    var hasRemoteBackup: Bool {
        status == "ok" && (counts?.totalMeaningfulItems ?? 0) > 0
    }
}

nonisolated struct PersonalVaultPayload: Codable, Sendable {
    let schemaVersion: Int
    let accountHash: String
    let updatedAt: Date
    let aiInsights: [AIMusicInsightCache.VaultEntry]
    let aiTranslations: AITranslationRecordStore.VaultSnapshot
    let translatedLyrics: [CachedLyricsRecord]
    let userLyricsOverrides: [UserLyricsOverrideRecord]
    let listeningHistory: [ListeningHistoryItem]
    let playbackBehavior: [PlaybackBehaviorSummary]
    let snoozedTracks: [String: Date]
    let listeningSessions: [ListeningSessionRecord]
}

private nonisolated struct VaultSyncEnvelope: Encodable {
    let accountHash: String
    let userSlotKey: String?
    let aliasHashes: [String]?
    let deviceModel: String
    let appVersion: String
    let vault: PersonalVaultPayload
}

private nonisolated struct VaultSyncResponse: Decodable {
    let status: String
    let serverChanged: Bool
    let clientNeedsPull: Bool
    let manifest: PersonalVaultManifest
}

/// Manages non-destructive, bidirectional personal data vault backup & restore
/// against the user's self-hosted NAS (`AnalyticsServer` `/api/v1/vault/*`).
///
/// Credentials (Navidrome passwords and DeepSeek API keys) are NEVER included
/// in vault payloads. Server and client both perform union-merge so syncing from
/// a fresh or reinstalled device can never wipe an existing NAS backup.
@MainActor
@Observable
final class PersonalDataVaultStore {
    static let shared = PersonalDataVaultStore()

    enum SyncOutcome: Equatable {
        case success(pushedChanges: Bool, restoredCount: Int, manifest: PersonalVaultManifest)
        case skipped(String)
        case failed(String)
    }

    private(set) var isSyncing = false
    private(set) var isRestoring = false
    private(set) var isCheckingManifest = false
    private(set) var lastSyncedAt: Date?
    private(set) var remoteManifest: PersonalVaultManifest?
    private(set) var lastStatusMessage: String?
    private(set) var lastErrorMessage: String?

    private let transport: any AnalyticsHTTPTransport
    private let defaults: UserDefaults
    private let insightCache: AIMusicInsightCache
    private let translationStore: AITranslationRecordStore
    private let lyricsCache: LyricsDiskCache
    private let userOverrideStore: UserLyricsOverrideStore
    private let eventStore: AnalyticsEventStore

    private var lastAutoSyncAt: Date = .distantPast
    private let minimumAutoSyncInterval: TimeInterval = 180
    private var debouncedSyncTask: Task<Void, Never>?

    init(
        transport: any AnalyticsHTTPTransport = URLSessionAnalyticsTransport(timeout: 25),
        defaults: UserDefaults = .standard,
        insightCache: AIMusicInsightCache = .shared,
        translationStore: AITranslationRecordStore = .shared,
        lyricsCache: LyricsDiskCache = .shared,
        userOverrideStore: UserLyricsOverrideStore = .shared,
        eventStore: AnalyticsEventStore = .shared
    ) {
        self.transport = transport
        self.defaults = defaults
        self.insightCache = insightCache
        self.translationStore = translationStore
        self.lyricsCache = lyricsCache
        self.userOverrideStore = userOverrideStore
        self.eventStore = eventStore
        if let saved = defaults.object(forKey: "vault.lastSyncedAt") as? Date {
            self.lastSyncedAt = saved
        }
    }

    nonisolated static func accountHash(for accountKey: String) -> String {
        let digest = SHA256.hash(data: Data(accountKey.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func localCounts(
        accountKey: String,
        history: ListeningHistoryStore,
        behavior: PlaybackBehaviorStore
    ) -> PersonalVaultCounts {
        guard !accountKey.isEmpty else { return .empty }
        let trans = translationStore.exportVaultSnapshot(accountKey: accountKey)
        let translatedLyricsCount = lyricsCache.exportRecords(
            accountKey: accountKey,
            songIDs: Set(trans.records.map(\.songID))
        ).count
        return PersonalVaultCounts(
            aiInsights: insightCache.records(accountKey: accountKey).count,
            aiTranslations: trans.records.count,
            skippedLyrics: trans.skippedSongIDs.count,
            translatedLyrics: translatedLyricsCount,
            userLyricsOverrides: userOverrideStore.overrideCount(accountKey: accountKey),
            listeningHistory: history.items.count,
            playbackBehavior: behavior.items.count,
            snoozedTracks: behavior.activeSnoozedEntries().count,
            listeningSessions: eventStore.archivedListeningSessions.count
        )
    }

    func buildLocalPayload(
        accountKey: String,
        history: ListeningHistoryStore,
        behavior: PlaybackBehaviorStore,
        now: Date = Date()
    ) -> PersonalVaultPayload {
        let hash = Self.accountHash(for: accountKey)
        let insights = insightCache.exportVaultEntries(accountKey: accountKey)
        let translations = translationStore.exportVaultSnapshot(accountKey: accountKey)
        let translatedIDs = Set(translations.records.map(\.songID))
        let translatedLyrics = lyricsCache.exportRecords(accountKey: accountKey, songIDs: translatedIDs)
        let overrides = userOverrideStore.exportAll(accountKey: accountKey)
        let activeSnoozes = Dictionary(
            uniqueKeysWithValues: behavior.activeSnoozedEntries(at: now).map { ($0.id, $0.expiresAt) }
        )
        return PersonalVaultPayload(
            schemaVersion: 1,
            accountHash: hash,
            updatedAt: now,
            aiInsights: insights,
            aiTranslations: translations,
            translatedLyrics: translatedLyrics,
            userLyricsOverrides: overrides,
            listeningHistory: history.items,
            playbackBehavior: behavior.items,
            snoozedTracks: activeSnoozes,
            listeningSessions: eventStore.archivedListeningSessions
        )
    }

    /// Non-destructively merges a downloaded vault payload into all local durable stores.
    @discardableResult
    func applyVaultPayload(
        _ payload: PersonalVaultPayload,
        accountKey: String,
        history: ListeningHistoryStore,
        behavior: PlaybackBehaviorStore
    ) -> Int {
        guard !accountKey.isEmpty else { return 0 }
        var restored = 0
        restored += insightCache.importVaultEntries(payload.aiInsights, accountKey: accountKey)
        restored += translationStore.importVaultSnapshot(payload.aiTranslations, accountKey: accountKey)
        restored += lyricsCache.importRecords(payload.translatedLyrics, accountKey: accountKey)
        restored += userOverrideStore.importMerged(payload.userLyricsOverrides, accountKey: accountKey)
        restored += history.importVaultItems(payload.listeningHistory, for: accountKey)
        restored += behavior.importVaultSnapshot(
            items: payload.playbackBehavior,
            snoozed: payload.snoozedTracks,
            for: accountKey
        )
        restored += eventStore.importArchivedSessions(payload.listeningSessions)
        return restored
    }

    @discardableResult
    func fetchManifest(
        accountKey: String,
        settings: AppSettings,
        activeServerURL: String? = nil,
        isDemoMode: Bool = false
    ) async -> PersonalVaultManifest? {
        guard !isDemoMode, !accountKey.isEmpty else { return nil }
        guard !NASRouteManager.shared.companionCandidates(
            settings: settings,
            activeNavidromeURL: activeServerURL
        ).isEmpty else {
            return nil
        }

        isCheckingManifest = true
        defer { isCheckingManifest = false }

        let hash = Self.accountHash(for: accountKey)
        let queryItems = vaultIdentityQueryItems(
            accountHash: hash,
            accountKey: accountKey,
            settings: settings
        )

        do {
            let (data, http, _) = try await NASRouteManager.shared.executeCompanionRequest(
                path: "api/v1/vault/manifest",
                queryItems: queryItems,
                method: "GET",
                settings: settings,
                activeNavidromeURL: activeServerURL,
                transport: transport
            )
            if http.statusCode == 404 {
                lastErrorMessage = "NAS 服务尚未升级到支持云备份的版本（需 v0.8.0+）"
                return nil
            }
            guard (200...299).contains(http.statusCode) else {
                lastErrorMessage = "读取 NAS 备份状态失败（HTTP \(http.statusCode)）"
                return nil
            }
            let manifest = try Self.makeDecoder().decode(PersonalVaultManifest.self, from: data)
            remoteManifest = manifest
            lastErrorMessage = nil
            return manifest
        } catch {
            return nil
        }
    }

    /// Two-way non-destructive sync:
    /// 1. Uploads local personal data for union-merge on NAS (empty device NEVER wipes NAS).
    /// 2. If NAS contains newer/missing items, automatically downloads & merges them locally.
    @discardableResult
    func syncBidirectional(
        accountKey: String,
        settings: AppSettings,
        activeServerURL: String? = nil,
        isDemoMode: Bool = false,
        history: ListeningHistoryStore,
        behavior: PlaybackBehaviorStore,
        trigger: String = "manual"
    ) async -> SyncOutcome {
        guard !isDemoMode, !accountKey.isEmpty else {
            return .skipped("演示模式或未登录")
        }
        guard !isSyncing && !isRestoring else {
            return .skipped("正在同步中")
        }
        guard !NASRouteManager.shared.companionCandidates(
            settings: settings,
            activeNavidromeURL: activeServerURL
        ).isEmpty else {
            let msg = "未配置可用的 NAS 地址"
            lastErrorMessage = msg
            return .failed(msg)
        }

        isSyncing = true
        lastErrorMessage = nil
        defer { isSyncing = false }

        let hash = Self.accountHash(for: accountKey)
        let slotKey = LibraryIdentity.userSlotKey(username: settings.username)
        let aliases = NASRouteManager.aliasAccountHashes(
            settings: settings,
            username: settings.username,
            canonicalAccountKey: accountKey
        )
        let localPayload = buildLocalPayload(
            accountKey: accountKey,
            history: history,
            behavior: behavior
        )
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.9.0"
        let envelope = VaultSyncEnvelope(
            accountHash: hash,
            userSlotKey: slotKey.isEmpty ? nil : slotKey,
            aliasHashes: aliases.isEmpty ? nil : aliases,
            deviceModel: "iPhone",
            appVersion: appVersion,
            vault: localPayload
        )

        let bodyData: Data
        do {
            bodyData = try await Task.detached(priority: .utility) {
                try Self.makeEncoder().encode(envelope)
            }.value
        } catch {
            let msg = "打包备份数据失败：\(error.localizedDescription)"
            lastErrorMessage = msg
            return .failed(msg)
        }

        do {
            let (data, http, candidate) = try await NASRouteManager.shared.executeCompanionRequest(
                path: "api/v1/vault/sync",
                method: "POST",
                headers: ["Content-Type": "application/json; charset=utf-8"],
                body: bodyData,
                settings: settings,
                activeNavidromeURL: activeServerURL,
                transport: transport
            )
            if http.statusCode == 404 {
                let msg = "NAS 端尚未更新到 v0.8.0（请同步更新 Tools/AnalyticsServer/server.py 与 vault_store.py）"
                lastErrorMessage = msg
                return .failed(msg)
            }
            if http.statusCode == 401 {
                let msg = "NAS 校验令牌不匹配（HTTP 401）"
                lastErrorMessage = msg
                return .failed(msg)
            }
            guard (200...299).contains(http.statusCode) else {
                let msg = "同步失败（HTTP \(http.statusCode)）"
                lastErrorMessage = msg
                return .failed(msg)
            }

            let syncResponse = try Self.makeDecoder().decode(VaultSyncResponse.self, from: data)
            remoteManifest = syncResponse.manifest

            var restoredCount = 0
            if syncResponse.clientNeedsPull {
                let pullQueryItems = vaultIdentityQueryItems(
                    accountHash: syncResponse.manifest.accountHash,
                    accountKey: accountKey,
                    settings: settings
                )
                let (pullData, pullHTTP, _) = try await NASRouteManager.shared.executeCompanionRequest(
                    path: "api/v1/vault/download",
                    queryItems: pullQueryItems,
                    method: "GET",
                    settings: settings,
                    activeNavidromeURL: activeServerURL,
                    transport: transport
                )
                if (200...299).contains(pullHTTP.statusCode) {
                    let downloaded = try Self.makeDecoder().decode(PersonalVaultPayload.self, from: pullData)
                    restoredCount = applyVaultPayload(
                        downloaded,
                        accountKey: accountKey,
                        history: history,
                        behavior: behavior
                    )
                }
            }

            let now = Date()
            lastSyncedAt = now
            lastAutoSyncAt = now
            defaults.set(now, forKey: "vault.lastSyncedAt")

            let routeTag = candidate.routeKind.title
            let counts = syncResponse.manifest.counts ?? .empty
            if restoredCount > 0 {
                lastStatusMessage = "双向同步完成（\(routeTag)）· 从 NAS 恢复了 \(restoredCount) 项（云端共 \(counts.aiArchiveTotal) 条 AI 档案）"
            } else if syncResponse.serverChanged {
                lastStatusMessage = "已通过\(routeTag)备份到 NAS（\(counts.aiArchiveTotal) 条 AI 档案 · \(counts.userLyricsOverrides) 首自定义歌词 · \(counts.listeningSessions) 条听歌记录）"
            } else {
                lastStatusMessage = "已通过\(routeTag)与 NAS 保持一致（\(counts.aiArchiveTotal) 条 AI 档案 · \(counts.listeningSessions) 条听歌记录）"
            }
            lastErrorMessage = nil

            AnalyticsEventStore.shared.trackUI(
                "vault_sync_ok",
                screen: "vault",
                properties: [
                    "trigger": trigger,
                    "route": candidate.routeKind.rawValue,
                    "serverChanged": "\(syncResponse.serverChanged)",
                    "restored": "\(restoredCount)",
                ]
            )
            return .success(
                pushedChanges: syncResponse.serverChanged,
                restoredCount: restoredCount,
                manifest: syncResponse.manifest
            )
        } catch {
            let msg = "连接 NAS 备份失败：\(error.localizedDescription)"
            lastErrorMessage = msg
            return .failed(msg)
        }
    }

    @discardableResult
    func restoreFromNAS(
        accountKey: String,
        settings: AppSettings,
        activeServerURL: String? = nil,
        isDemoMode: Bool = false,
        history: ListeningHistoryStore,
        behavior: PlaybackBehaviorStore
    ) async -> SyncOutcome {
        guard !isDemoMode, !accountKey.isEmpty else {
            return .skipped("演示模式或未登录")
        }
        guard !isSyncing && !isRestoring else {
            return .skipped("正在处理中")
        }
        guard !NASRouteManager.shared.companionCandidates(
            settings: settings,
            activeNavidromeURL: activeServerURL
        ).isEmpty else {
            let msg = "未配置可用的 NAS 地址"
            lastErrorMessage = msg
            return .failed(msg)
        }

        isRestoring = true
        lastErrorMessage = nil
        defer { isRestoring = false }

        let hash = Self.accountHash(for: accountKey)
        let queryItems = vaultIdentityQueryItems(
            accountHash: hash,
            accountKey: accountKey,
            settings: settings
        )
        do {
            let (data, http, candidate) = try await NASRouteManager.shared.executeCompanionRequest(
                path: "api/v1/vault/download",
                queryItems: queryItems,
                method: "GET",
                settings: settings,
                activeNavidromeURL: activeServerURL,
                transport: transport
            )
            if http.statusCode == 404 {
                let msg = "NAS 上还没有此账号的云端备份"
                lastErrorMessage = msg
                return .failed(msg)
            }
            guard (200...299).contains(http.statusCode) else {
                let msg = "从 NAS 恢复失败（HTTP \(http.statusCode)）"
                lastErrorMessage = msg
                return .failed(msg)
            }
            let downloaded = try Self.makeDecoder().decode(PersonalVaultPayload.self, from: data)
            let restored = applyVaultPayload(
                downloaded,
                accountKey: accountKey,
                history: history,
                behavior: behavior
            )
            let manifest = await fetchManifest(
                accountKey: accountKey,
                settings: settings,
                activeServerURL: activeServerURL,
                isDemoMode: isDemoMode
            ) ?? PersonalVaultManifest(
                status: "ok",
                accountHash: hash,
                schemaVersion: downloaded.schemaVersion,
                updatedAt: nil,
                sizeBytes: nil,
                compressedBytes: nil,
                sha256: nil,
                snapshotCount: nil,
                lastDeviceModel: nil,
                lastAppVersion: nil,
                counts: nil
            )

            let now = Date()
            lastSyncedAt = now
            defaults.set(now, forKey: "vault.lastSyncedAt")
            let routeTag = candidate.routeKind.title
            lastStatusMessage = restored > 0
                ? "已通过\(routeTag)恢复并合并 \(restored) 项个人数据"
                : "本机数据已通过\(routeTag)核对完毕，无需额外恢复"
            lastErrorMessage = nil
            return .success(pushedChanges: false, restoredCount: restored, manifest: manifest)
        } catch {
            let msg = "从 NAS 恢复失败：\(error.localizedDescription)"
            lastErrorMessage = msg
            return .failed(msg)
        }
    }

    /// Silent throttled auto-sync used on app launch, background transition, or after AI batch runs.
    @discardableResult
    func syncIfEligible(
        accountKey: String,
        settings: AppSettings,
        activeServerURL: String? = nil,
        isDemoMode: Bool = false,
        history: ListeningHistoryStore,
        behavior: PlaybackBehaviorStore,
        trigger: String,
        force: Bool = false
    ) async -> SyncOutcome {
        guard settings.vaultAutoBackupEnabled, !isDemoMode, !accountKey.isEmpty else {
            return .skipped("未开启自动备份")
        }
        let now = Date()
        if !force, now.timeIntervalSince(lastAutoSyncAt) < minimumAutoSyncInterval {
            return .skipped("距离上次同步间隔过短")
        }
        return await syncBidirectional(
            accountKey: accountKey,
            settings: settings,
            activeServerURL: activeServerURL,
            isDemoMode: isDemoMode,
            history: history,
            behavior: behavior,
            trigger: trigger
        )
    }

    func scheduleDebouncedSync(
        accountKey: String,
        settings: AppSettings,
        activeServerURL: String? = nil,
        isDemoMode: Bool = false,
        history: ListeningHistoryStore,
        behavior: PlaybackBehaviorStore,
        trigger: String = "ai_update"
    ) {
        guard settings.vaultAutoBackupEnabled, !isDemoMode, !accountKey.isEmpty else { return }
        debouncedSyncTask?.cancel()
        debouncedSyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self else { return }
            _ = await self.syncBidirectional(
                accountKey: accountKey,
                settings: settings,
                activeServerURL: activeServerURL,
                isDemoMode: isDemoMode,
                history: history,
                behavior: behavior,
                trigger: trigger
            )
        }
    }

    // MARK: - Private Helpers

    private func vaultIdentityQueryItems(
        accountHash: String,
        accountKey: String,
        settings: AppSettings
    ) -> [URLQueryItem] {
        var items = [URLQueryItem(name: "accountHash", value: accountHash)]
        let slotKey = LibraryIdentity.userSlotKey(username: settings.username)
        if !slotKey.isEmpty {
            items.append(URLQueryItem(name: "userSlotKey", value: slotKey))
        }
        let aliases = NASRouteManager.aliasAccountHashes(
            settings: settings,
            username: settings.username,
            canonicalAccountKey: accountKey
        )
        if !aliases.isEmpty {
            items.append(URLQueryItem(name: "aliasHashes", value: aliases.joined(separator: ",")))
        }
        return items
    }

    private func downloadVault(
        baseURL: URL,
        queryItems: [URLQueryItem],
        token: String
    ) async throws -> PersonalVaultPayload? {
        var components = URLComponents(
            url: baseURL.appendingPathComponent("api/v1/vault/download"),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = queryItems
        guard let url = components?.url else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        applyAuthorization(to: &request, token: token)

        let (data, response) = try await transport.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        if http.statusCode == 404 {
            return nil
        }
        guard (200...299).contains(http.statusCode) else {
            throw NSError(
                domain: "PersonalDataVault",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
            )
        }
        return try Self.makeDecoder().decode(PersonalVaultPayload.self, from: data)
    }

    private func applyAuthorization(to request: inout URLRequest, token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            request.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")
        }
    }

    nonisolated static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    nonisolated static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
