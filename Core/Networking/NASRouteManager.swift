import Foundation
import Observation

/// Logical transport route for reaching the user's self-hosted NAS.
/// Network routes are strictly transport details and NEVER define account identity.
nonisolated enum NASRouteKind: String, CaseIterable, Codable, Sendable {
    case lan
    case remote

    var title: String {
        switch self {
        case .lan: "家庭内网"
        case .remote: "外网远程"
        }
    }

    var systemImage: String {
        switch self {
        case .lan: "house.fill"
        case .remote: "globe"
        }
    }
}

/// A resolved NAS companion service (Vault / AudioMuse / Analytics) candidate endpoint.
nonisolated struct NASCompanionCandidate: Equatable, Hashable, Sendable {
    let url: URL
    let routeKind: NASRouteKind
}

/// Result of probing a single companion route (`/health`).
nonisolated struct NASCompanionProbeResult: Equatable, Sendable {
    let routeKind: NASRouteKind
    let url: URL
    let ok: Bool
    let message: String
    let latencyMs: Int?
}

/// Unified Network Routing Layer for all NAS Companion services:
/// - Personal Data Vault (`/api/v1/vault/*`)
/// - AudioMuse Acoustic Feature Pack (`/api/v1/muse/*`)
/// - Diagnostics & Analytics (`/api/v1/ingest`, `/health`)
///
/// Decouples business logic from LAN vs Tailscale/WAN routing and performs
/// fast, transparent failover whenever the preferred route is unreachable.
@MainActor
@Observable
final class NASRouteManager {
    static let shared = NASRouteManager()

    private(set) var activeCompanionURL: URL?
    private(set) var activeCompanionRouteKind: NASRouteKind?
    private var activeRouteSignature: String = ""

    init() {}

    /// Resets sticky route preference (e.g. when network path changes or routes are edited).
    func invalidateCachedCompanionRoute() {
        activeCompanionURL = nil
        activeCompanionRouteKind = nil
        activeRouteSignature = ""
    }

    /// Classifies whether a URL points to a local home-LAN host (RFC1918, loopback, `.local`)
    /// versus a remote/VPN/WAN host (Tailscale CGNAT `100.64.0.0/10` or public FQDN).
    nonisolated static func isLANURL(_ url: URL) -> Bool {
        !NavidromeSession.isRemoteServerURL(
            url,
            routeLabel: "主地址",
            hasLocalServerConfigured: false
        )
    }

    /// Builds an ordered, deduplicated list of companion candidate endpoints (LAN + Remote)
    /// from the user's unified NAS route settings.
    ///
    /// Handles legacy single-field setups gracefully:
    /// - If `analyticsEndpointURL` contains a LAN IP and `localAnalyticsEndpointURL` is blank,
    ///   it is recognized as the LAN endpoint while still deriving a Remote fallback from `serverURL`.
    /// - If `analyticsEndpointURL` contains a Remote/Tailscale URL, it serves as the Remote endpoint
    ///   while still deriving a LAN fast-path from `localServerURL`.
    func companionCandidates(
        settings: AppSettings,
        activeNavidromeURL: String? = nil,
        preferLANFirst: Bool? = nil
    ) -> [NASCompanionCandidate] {
        var lanCandidates: [NASCompanionCandidate] = []
        var remoteCandidates: [NASCompanionCandidate] = []

        func appendCandidate(_ raw: String, explicitKind: NASRouteKind? = nil) {
            guard let url = AnalyticsReporter.normalizedBaseURL(from: raw) else { return }
            let kind = explicitKind ?? (Self.isLANURL(url) ? .lan : .remote)
            let item = NASCompanionCandidate(url: url, routeKind: kind)
            switch kind {
            case .lan:
                if !lanCandidates.contains(where: { $0.url.absoluteString == url.absoluteString }) {
                    lanCandidates.append(item)
                }
            case .remote:
                if !remoteCandidates.contains(where: { $0.url.absoluteString == url.absoluteString }) {
                    remoteCandidates.append(item)
                }
            }
        }

        // 1. Explicit companion overrides configured by the user.
        let explicitLAN = settings.localAnalyticsEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitRemoteOrLegacy = settings.analyticsEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var hasExplicitLAN = false
        var hasExplicitRemote = false

        if !explicitLAN.isEmpty, let url = AnalyticsReporter.normalizedBaseURL(from: explicitLAN) {
            appendCandidate(url.absoluteString, explicitKind: .lan)
            hasExplicitLAN = true
        }
        if !explicitRemoteOrLegacy.isEmpty, let url = AnalyticsReporter.normalizedBaseURL(from: explicitRemoteOrLegacy) {
            if Self.isLANURL(url), !hasExplicitLAN {
                appendCandidate(url.absoluteString, explicitKind: .lan)
                hasExplicitLAN = true
            } else {
                appendCandidate(url.absoluteString, explicitKind: .remote)
                hasExplicitRemote = true
            }
        }

        // 2. Derived companion endpoints from Navidrome LAN / Remote routes (port 8787 on same NAS host).
        let localNavi = settings.localServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hasExplicitLAN, !localNavi.isEmpty {
            let derivedLAN = AnalyticsReporter.suggestedEndpoint(from: localNavi)
            if !derivedLAN.isEmpty {
                appendCandidate(derivedLAN, explicitKind: .lan)
            }
        }

        let primaryNavi = settings.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hasExplicitRemote, !primaryNavi.isEmpty {
            let derivedPrimary = AnalyticsReporter.suggestedEndpoint(from: primaryNavi)
            if !derivedPrimary.isEmpty {
                let kind: NASRouteKind = AnalyticsReporter.normalizedBaseURL(from: derivedPrimary)
                    .map { Self.isLANURL($0) ? .lan : .remote } ?? .remote
                appendCandidate(derivedPrimary, explicitKind: kind)
            }
        }

        // 3. Fallback from currently active Navidrome client URL (e.g. demo/custom runtime session).
        if let activeNavidromeURL,
           !activeNavidromeURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let derivedActive = AnalyticsReporter.suggestedEndpoint(from: activeNavidromeURL)
            if !derivedActive.isEmpty {
                appendCandidate(derivedActive)
            }
        }

        // Determine priority: LAN first when on Wi-Fi / LAN-active; Remote first when on Cellular / Remote-active.
        let useLANFirst: Bool = {
            if let preferLANFirst { return preferLANFirst }
            if let activeNavidromeURL,
               let url = ServerAddress.normalizedURL(from: activeNavidromeURL) {
                return Self.isLANURL(url)
            }
            return !NetworkPathMonitor.shared.isCellular
        }()

        var ordered: [NASCompanionCandidate] = useLANFirst
            ? (lanCandidates + remoteCandidates)
            : (remoteCandidates + lanCandidates)

        // Deduplicate across buckets while preserving order.
        var seen = Set<String>()
        ordered = ordered.filter { seen.insert($0.url.absoluteString).inserted }

        // Promote sticky last-working route for the current network interface signature to avoid repeated failover probes.
        let currentSig = NetworkPathMonitor.shared.currentRouteSignature
        if let sticky = activeCompanionURL,
           !currentSig.isEmpty,
           activeRouteSignature == currentSig,
           let idx = ordered.firstIndex(where: { $0.url.absoluteString == sticky.absoluteString }),
           idx > 0 {
            let promoted = ordered.remove(at: idx)
            ordered.insert(promoted, at: 0)
        }

        return ordered
    }

    /// Returns the highest-priority resolved companion base URL (compatible with legacy single-URL callers).
    func primaryCompanionURL(
        settings: AppSettings,
        activeNavidromeURL: String? = nil
    ) -> URL? {
        companionCandidates(
            settings: settings,
            activeNavidromeURL: activeNavidromeURL
        ).first?.url
    }

    /// Computes alternative route account hashes (for seamless NAS vault slot claiming
    /// when a user previously synced under another URL of the same NAS).
    static func aliasAccountHashes(
        routeURLs: [String],
        username: String,
        canonicalAccountKey: String
    ) -> [String] {
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty else { return [] }
        let canonicalHash = PersonalDataVaultStore.accountHash(for: canonicalAccountKey)
        var hashes: [String] = []
        var seen = Set<String>([canonicalHash])

        for rawURL in routeURLs {
            guard let normalized = ServerAddress.normalizedURL(from: rawURL) else { continue }
            let key = LibraryIdentity.account(serverURL: normalized.absoluteString, username: cleanUser)
            let hash = PersonalDataVaultStore.accountHash(for: key)
            if seen.insert(hash).inserted {
                hashes.append(hash)
            }
        }
        return hashes
    }

    static func aliasAccountHashes(
        settings: AppSettings,
        username: String,
        canonicalAccountKey: String
    ) -> [String] {
        aliasAccountHashes(
            routeURLs: [settings.serverURL, settings.localServerURL],
            username: username,
            canonicalAccountKey: canonicalAccountKey
        )
    }

    /// Executes an HTTP request against the NAS companion service with automatic LAN ↔ Remote failover.
    ///
    /// Only transport/reachability failures trigger failover; HTTP responses (e.g. 200, 401, 404)
    /// prove the NAS was reached and are returned immediately to the caller.
    func executeCompanionRequest(
        path: String,
        queryItems: [URLQueryItem] = [],
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        settings: AppSettings,
        activeNavidromeURL: String? = nil,
        transport: any AnalyticsHTTPTransport,
        lanFailoverTimeout: TimeInterval = 3.0
    ) async throws -> (data: Data, response: HTTPURLResponse, candidate: NASCompanionCandidate) {
        let candidates = companionCandidates(
            settings: settings,
            activeNavidromeURL: activeNavidromeURL
        )
        guard !candidates.isEmpty else {
            throw NSError(
                domain: "NASRouteManager",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "尚未配置可用的 NAS 服务地址"]
            )
        }

        var lastError: Error?
        let trimmedToken = settings.analyticsToken.trimmingCharacters(in: .whitespacesAndNewlines)

        for (index, candidate) in candidates.enumerated() {
            guard var components = URLComponents(
                url: candidate.url.appendingPathComponent(path),
                resolvingAgainstBaseURL: false
            ) else {
                continue
            }
            if !queryItems.isEmpty {
                components.queryItems = queryItems
            }
            guard let finalURL = components.url else { continue }

            var request = URLRequest(url: finalURL)
            request.httpMethod = method
            request.httpBody = body
            for (k, v) in headers {
                request.setValue(v, forHTTPHeaderField: k)
            }
            if !trimmedToken.isEmpty {
                request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
            }

            let hasMoreFallbacks = index < candidates.count - 1
            let shouldUseShortFailoverTimeout = hasMoreFallbacks && candidate.routeKind == .lan

            do {
                let (data, response): (Data, URLResponse)
                if shouldUseShortFailoverTimeout {
                    request.timeoutInterval = lanFailoverTimeout
                    let timedRequest = request
                    (data, response) = try await runWithTimeout(seconds: lanFailoverTimeout) {
                        try await transport.data(for: timedRequest)
                    }
                } else {
                    (data, response) = try await transport.data(for: request)
                }

                guard let http = response as? HTTPURLResponse else {
                    throw NSError(
                        domain: "NASRouteManager",
                        code: -2,
                        userInfo: [NSLocalizedDescriptionKey: "NAS 响应无效"]
                    )
                }

                if (200...299).contains(http.statusCode) {
                    activeCompanionURL = candidate.url
                    activeCompanionRouteKind = candidate.routeKind
                    activeRouteSignature = NetworkPathMonitor.shared.currentRouteSignature
                }
                return (data, http, candidate)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if !hasMoreFallbacks || !Self.isReachabilityFailoverError(error) {
                    throw error
                }
            }
        }

        throw lastError ?? NSError(
            domain: "NASRouteManager",
            code: -3,
            userInfo: [NSLocalizedDescriptionKey: "无法连接 NAS 服务"]
        )
    }

    /// Probes all configured companion routes (`/health`) so Settings can show clear LAN vs Remote status.
    func probeAllCompanionRoutes(
        settings: AppSettings,
        activeNavidromeURL: String? = nil,
        transport: any AnalyticsHTTPTransport = URLSessionAnalyticsTransport(timeout: 4)
    ) async -> [NASCompanionProbeResult] {
        let candidates = companionCandidates(
            settings: settings,
            activeNavidromeURL: activeNavidromeURL,
            preferLANFirst: true
        )
        let trimmedToken = settings.analyticsToken.trimmingCharacters(in: .whitespacesAndNewlines)

        var results: [NASCompanionProbeResult] = []
        for candidate in candidates {
            let start = Date()
            var request = URLRequest(url: candidate.url.appendingPathComponent("health"))
            request.httpMethod = "GET"
            request.timeoutInterval = candidate.routeKind == .lan ? 2.5 : 5.0
            if !trimmedToken.isEmpty {
                request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
            }
            do {
                let (data, response) = try await transport.data(for: request)
                let elapsed = Int(Date().timeIntervalSince(start) * 1000)
                guard let http = response as? HTTPURLResponse else {
                    results.append(NASCompanionProbeResult(
                        routeKind: candidate.routeKind,
                        url: candidate.url,
                        ok: false,
                        message: "响应无效",
                        latencyMs: elapsed
                    ))
                    continue
                }
                if (200...299).contains(http.statusCode) {
                    let text = String(data: data, encoding: .utf8) ?? ""
                    let msg = text.contains("navilyrics-analytics")
                        ? "连通正常"
                        : "HTTP \(http.statusCode)"
                    results.append(NASCompanionProbeResult(
                        routeKind: candidate.routeKind,
                        url: candidate.url,
                        ok: true,
                        message: msg,
                        latencyMs: elapsed
                    ))
                } else {
                    results.append(NASCompanionProbeResult(
                        routeKind: candidate.routeKind,
                        url: candidate.url,
                        ok: false,
                        message: http.statusCode == 401 ? "Token 校验失败" : "HTTP \(http.statusCode)",
                        latencyMs: elapsed
                    ))
                }
            } catch {
                results.append(NASCompanionProbeResult(
                    routeKind: candidate.routeKind,
                    url: candidate.url,
                    ok: false,
                    message: "当前网络不可达",
                    latencyMs: nil
                ))
            }
        }
        if let firstHealthy = results.first(where: \.ok) {
            activeCompanionURL = firstHealthy.url
            activeCompanionRouteKind = firstHealthy.routeKind
            activeRouteSignature = NetworkPathMonitor.shared.currentRouteSignature
        }
        return results
    }

    private func runWithTimeout<T: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw URLError(.timedOut)
            }
            return first
        }
    }

    nonisolated static func isReachabilityFailoverError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .cannotFindHost, .cannotConnectToHost,
                 .networkConnectionLost, .dnsLookupFailed,
                 .notConnectedToInternet, .internationalRoamingOff,
                 .dataNotAllowed, .secureConnectionFailed,
                 .cannotLoadFromNetwork:
                return true
            default:
                return false
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return true
        }
        return false
    }
}
