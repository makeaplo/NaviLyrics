import Foundation
import Observation

nonisolated protocol AnalyticsHTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

nonisolated struct URLSessionAnalyticsTransport: AnalyticsHTTPTransport {
    private let session: URLSession

    init(timeout: TimeInterval = 8) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 4
        self.session = URLSession(configuration: config)
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}

/// Self-hosted NAS analytics & diagnostics uploader.
/// Unlocked and auto-triggered via 5 consecutive taps on the version number in Settings.
@MainActor
@Observable
final class AnalyticsReporter {
    enum ReportResult: Equatable {
        case success(uiEvents: Int, sessions: Int, diagnostics: Int)
        case skipped(String)
        case failed(String)
    }

    private(set) var isUploading = false
    private(set) var isTestingConnection = false
    private(set) var lastUploadDate: Date?
    private(set) var lastStatusMessage: String?
    private(set) var lastErrorMessage: String?
    private(set) var lastServerSupportsTrackIssues = false

    private let eventStore: AnalyticsEventStore
    private let transport: any AnalyticsHTTPTransport
    private let defaults: UserDefaults
    private var lastAutoAttemptAt: Date = .distantPast
    private var lastErrorAutoAttemptAt: Date = .distantPast
    private let minimumAutoInterval: TimeInterval = 120
    private let minimumErrorAutoInterval: TimeInterval = 30

    init(
        eventStore: AnalyticsEventStore = .shared,
        transport: any AnalyticsHTTPTransport = URLSessionAnalyticsTransport(),
        defaults: UserDefaults = .standard
    ) {
        self.eventStore = eventStore
        self.transport = transport
        self.defaults = defaults
        if let savedDate = defaults.object(forKey: "analytics.lastUploadDate") as? Date {
            self.lastUploadDate = savedDate
        }
    }

    /// Derives a sensible default NAS endpoint (e.g. `http://100.124.22.25:8787`)
    /// from the active Navidrome server host so setup takes one tap.
    static func suggestedEndpoint(from navidromeServerURL: String) -> String {
        guard let url = ServerAddress.normalizedURL(from: navidromeServerURL),
              let host = url.host,
              !host.isEmpty else {
            return ""
        }
        let scheme = (url.scheme == "https" && !ServerAddress.allowsPlainHTTP(url)) ? "https" : "http"
        return "\(scheme)://\(host):8787"
    }

    static func normalizedBaseURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let url = ServerAddress.normalizedURL(from: trimmed) else { return nil }
        guard url.scheme == "https" || ServerAddress.allowsPlainHTTP(url) else { return nil }
        return url
    }

    func testConnection(endpointURL: String, token: String) async -> (ok: Bool, message: String) {
        guard let baseURL = Self.normalizedBaseURL(from: endpointURL) else {
            return (false, "上报地址格式不正确（示例：http://100.124.22.25:8787）")
        }
        isTestingConnection = true
        defer { isTestingConnection = false }

        let healthURL = baseURL.appendingPathComponent("health")
        var request = URLRequest(url: healthURL)
        request.httpMethod = "GET"
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedToken.isEmpty {
            request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        }

        do {
            let (data, response) = try await transport.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return (false, "服务器响应无效")
            }
            guard (200...299).contains(http.statusCode) else {
                return (false, "连接失败（HTTP \(http.statusCode)）")
            }
            if let text = String(data: data, encoding: .utf8),
               text.contains("navilyrics-analytics") {
                return (true, "连接成功 · NAS 接收服务运行正常")
            }
            return (true, "连接成功（HTTP \(http.statusCode)）")
        } catch {
            return (false, "无法连接 NAS 服务：\(error.localizedDescription)")
        }
    }

    /// Resolves the NAS analytics base URL: prefers explicit `settings.analyticsEndpointURL`,
    /// otherwise automatically derives `http://<host>:8787` from the active Navidrome server.
    static func resolvedBaseURL(
        settings: AppSettings,
        activeServerURL: String? = nil
    ) -> URL? {
        if let explicit = normalizedBaseURL(from: settings.analyticsEndpointURL) {
            return explicit
        }
        let fallbackServer = (activeServerURL?.isEmpty == false ? activeServerURL : nil)
            ?? settings.serverURL
        let derived = suggestedEndpoint(from: fallbackServer)
        return normalizedBaseURL(from: derived)
    }

    /// Silent background/lifecycle/error auto-upload (throttled unless `force` is true).
    @discardableResult
    func uploadIfEligible(
        settings: AppSettings,
        activeServerURL: String? = nil,
        isDemoMode: Bool = false,
        trigger: String,
        includeAllDiagnostics: Bool = false,
        force: Bool = false,
        diagnosticsLog: PlaybackDiagnosticsLog = .shared
    ) async -> ReportResult {
        guard settings.analyticsAutoReportEnabled || force else {
            return .skipped("自动上报未开启")
        }
        if isDemoMode,
           !force,
           settings.analyticsEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .skipped("演示模式跳过自动上报")
        }
        guard let baseURL = Self.resolvedBaseURL(
            settings: settings,
            activeServerURL: activeServerURL
        ) else {
            let msg = "尚未配置有效的 NAS 上报地址"
            if force { lastErrorMessage = msg }
            return .failed(msg)
        }
        guard !isUploading else {
            return .skipped("正在上报中")
        }
        if !force {
            let now = Date()
            if trigger == "error_auto" {
                guard now.timeIntervalSince(lastErrorAutoAttemptAt) >= minimumErrorAutoInterval else {
                    return .skipped("异常上报冷却中")
                }
                lastErrorAutoAttemptAt = now
            } else {
                let hasSubstantialBatch = eventStore.pendingListeningSessions.count >= 3
                    || eventStore.pendingUIEvents.count >= 15
                if !hasSubstantialBatch,
                   trigger != "auto_background",
                   now.timeIntervalSince(lastAutoAttemptAt) < minimumAutoInterval {
                    return .skipped("节流等待中")
                }
                if trigger == "auto_background",
                   now.timeIntervalSince(lastAutoAttemptAt) < 20 {
                    return .skipped("刚完成上报")
                }
            }
            lastAutoAttemptAt = now
        }

        let batch = eventStore.makeUploadBatch(
            trigger: trigger,
            includeAllDiagnostics: includeAllDiagnostics,
            diagnosticsLog: diagnosticsLog
        )
        if !force,
           batch.uiEvents.isEmpty,
           batch.listeningSessions.isEmpty,
           batch.diagnosticLogs.isEmpty {
            return .skipped("暂无新数据")
        }

        isUploading = true
        defer { isUploading = false }

        let ingestURL = baseURL
            .appendingPathComponent("api")
            .appendingPathComponent("v1")
            .appendingPathComponent("ingest")
        var request = URLRequest(url: ingestURL)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let trimmedToken = settings.analyticsToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedToken.isEmpty {
            request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        }

        do {
            request.httpBody = try AnalyticsEventStore.makeEncoder().encode(batch)
            let (data, response) = try await transport.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                let msg = "无效响应"
                lastErrorMessage = msg
                return .failed(msg)
            }
            guard (200...299).contains(http.statusCode) else {
                let msg = http.statusCode == 401
                    ? "上报令牌（Token）校验失败（HTTP 401）"
                    : "上报失败（HTTP \(http.statusCode)）"
                lastErrorMessage = msg
                return .failed(msg)
            }

            guard let decoded = try? AnalyticsEventStore.makeDecoder().decode(
                AnalyticsIngestResponse.self,
                from: data
            ), decoded.status == "ok",
            decoded.batchID == nil || decoded.batchID == batch.batchID else {
                let msg = "服务端确认响应异常，已保留本地待传数据"
                lastErrorMessage = msg
                return .failed(msg)
            }
            lastServerSupportsTrackIssues = decoded.capabilities?.contains("track_issues") == true
            eventStore.markUploaded(batch: batch)
            let now = Date()
            lastUploadDate = now
            defaults.set(now, forKey: "analytics.lastUploadDate")
            lastErrorMessage = nil

            let uiCount = decoded.accepted?.uiEvents ?? batch.uiEvents.count
            let sessionCount = decoded.accepted?.listeningSessions ?? batch.listeningSessions.count
            let diagCount = decoded.accepted?.diagnosticLogs ?? batch.diagnosticLogs.count
            lastStatusMessage = "已上报 \(uiCount) 条行为 · \(sessionCount) 条听歌记录 · \(diagCount) 条诊断日志"
            return .success(uiEvents: uiCount, sessions: sessionCount, diagnostics: diagCount)
        } catch {
            let msg = "上报暂未送达：\(error.localizedDescription)"
            lastErrorMessage = msg
            return .failed(msg)
        }
    }
}
