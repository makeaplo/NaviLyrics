import Foundation
import Observation

@MainActor
@Observable
final class NavidromeSession {
    enum Status: Equatable {
        case checking
        case signedOut
        case connecting
        case connected
        case failed(String)
    }

    private(set) var status: Status = .checking
    private(set) var client: SubsonicClient?
    private(set) var albums: [SubsonicAlbum] = []
    private(set) var cachedArtists: [SubsonicArtist] = []
    private(set) var isDemoMode = false
    private(set) var isRefreshing = false
    private(set) var libraryErrorMessage: String?
    private(set) var activeServerRouteLabel: String = "主地址"
    private(set) var isUsingRemoteRoute = false
    private var primaryAccountIdentityOverride: String?

    private(set) var loadedAlbumCount = 0
    private var loadRevision = UUID()
    private var libraryLoadTask: Task<[SubsonicAlbum], Error>?
    private var backgroundAlbumSyncTask: Task<Void, Never>?
    private let transport: any SubsonicTransport

    init(transport: any SubsonicTransport = URLSessionSubsonicTransport()) {
        self.transport = transport
    }

    func cancelLibraryLoading() {
        libraryLoadTask?.cancel()
        backgroundAlbumSyncTask?.cancel()
    }

    private func invalidateLoad() {
        libraryLoadTask?.cancel()
        libraryLoadTask = nil
        backgroundAlbumSyncTask?.cancel()
        backgroundAlbumSyncTask = nil
        loadRevision = UUID()
        isRefreshing = false
        loadedAlbumCount = 0
    }

    private func loadAlbums(using client: SubsonicClient, revision: UUID) async throws -> [SubsonicAlbum] {
        let task = Task {
            try Task.checkCancellation()
            guard try await client.ping() else {
                throw SubsonicError.api(code: nil, message: "服务器没有通过 Navidrome 连接验证")
            }
            try Task.checkCancellation()
            return try await client.allAlbums { [weak self] count in
                guard self?.loadRevision == revision else { return }
                self?.loadedAlbumCount = count
            }
        }
        libraryLoadTask = task
        return try await withTaskCancellationHandler {
            do {
                return try await task.value
            } catch {
                if task.isCancelled { throw CancellationError() }
                throw error
            }
        } onCancel: {
            task.cancel()
        }
    }

    var errorMessage: String? {
        guard case let .failed(message) = status else { return nil }
        return message
    }

    var isConnecting: Bool {
        status == .connecting
    }

    var activeLibraryIdentifier: String {
        if let override = primaryAccountIdentityOverride, !override.isEmpty {
            return override
        }
        guard let client else { return "" }
        return client.accountIdentity
    }

    func enterDemoMode() {
        invalidateLoad()
        let demoClient = SubsonicClient.demo()
        client = demoClient
        albums = demoClient.demoAlbums()
        isDemoMode = true
        primaryAccountIdentityOverride = nil
        activeServerRouteLabel = "本地演示"
        isUsingRemoteRoute = false
        libraryErrorMessage = nil
        status = .connected
    }

    func restore(using settings: AppSettings) async {
        guard settings.hasSavedConnection else {
            status = .signedOut
            return
        }
        // Dual-server auto-switching: when a LAN fast-path URL is configured,
        // probe it with a tight 1.5s timeout first; fall back seamlessly to the
        // primary (e.g. Tailscale) URL while sharing the exact primary LibraryIdentity.
        let chosen = await selectReachableServerURL(
            primaryURLString: settings.serverURL,
            localURLString: settings.localServerURL,
            username: settings.username,
            password: settings.password
        )
        _ = await signIn(
            serverURL: chosen.connectURL,
            username: settings.username,
            password: settings.password,
            settings: settings,
            savesCredentials: false,
            canonicalPrimaryServerURL: settings.serverURL,
            routeLabel: chosen.routeLabel,
            preservesCheckingStatus: true
        )
    }

    /// Re-probes the optional LAN URL vs primary URL (e.g. after network transitions
    /// between home Wi-Fi and 5G) and silently switches the underlying client if a
    /// better route is reachable, preserving the exact primary `LibraryIdentity`.
    @discardableResult
    func preferFastestServerIfConfigured(using settings: AppSettings) async -> Bool {
        guard status == .connected,
              !isDemoMode,
              settings.hasSavedConnection,
              !settings.localServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let currentClient = client else {
            return false
        }
        let chosen = await selectReachableServerURL(
            primaryURLString: settings.serverURL,
            localURLString: settings.localServerURL,
            username: settings.username,
            password: settings.password
        )
        guard let targetURL = ServerAddress.normalizedURL(from: chosen.connectURL) else {
            return false
        }
        let hasLocalServer = !settings.localServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if currentClient.baseURL.absoluteString == targetURL.absoluteString {
            activeServerRouteLabel = chosen.routeLabel
            isUsingRemoteRoute = Self.isRemoteServerURL(
                targetURL,
                routeLabel: chosen.routeLabel,
                hasLocalServerConfigured: hasLocalServer
            )
            return false
        }
        let primaryURL = ServerAddress.normalizedURL(from: settings.serverURL)
        let cleanUser = settings.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonicalID = settings.canonicalAccountID(
            forUsername: cleanUser,
            fallbackServerURL: primaryURL?.absoluteString ?? targetURL.absoluteString
        )
        let replacement = SubsonicClient(
            baseURL: targetURL,
            username: cleanUser,
            password: settings.password,
            canonicalServerURL: primaryURL,
            accountIdentity: canonicalID,
            transport: transport
        )
        client = replacement
        activeServerRouteLabel = chosen.routeLabel
        isUsingRemoteRoute = Self.isRemoteServerURL(
            targetURL,
            routeLabel: chosen.routeLabel,
            hasLocalServerConfigured: hasLocalServer
        )
        primaryAccountIdentityOverride = canonicalID
        return true
    }

    /// Re-probes routes after the user edits LAN or Remote addresses in Settings,
    /// seamlessly swapping the transport `SubsonicClient` without changing account identity.
    @discardableResult
    func applyUpdatedRoutes(using settings: AppSettings) async -> Bool {
        guard status == .connected,
              !isDemoMode,
              settings.hasSavedConnection else {
            return false
        }
        NASRouteManager.shared.invalidateCachedCompanionRoute()
        let chosen = await selectReachableServerURL(
            primaryURLString: settings.serverURL,
            localURLString: settings.localServerURL,
            username: settings.username,
            password: settings.password
        )
        guard let targetURL = ServerAddress.normalizedURL(from: chosen.connectURL) else {
            return false
        }
        let hasLocalServer = !settings.localServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let primaryURL = ServerAddress.normalizedURL(from: settings.serverURL)
        let cleanUser = settings.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonicalID = settings.canonicalAccountID(
            forUsername: cleanUser,
            fallbackServerURL: primaryURL?.absoluteString ?? targetURL.absoluteString
        )
        let replacement = SubsonicClient(
            baseURL: targetURL,
            username: cleanUser,
            password: settings.password,
            canonicalServerURL: primaryURL,
            accountIdentity: canonicalID,
            transport: transport
        )
        client = replacement
        activeServerRouteLabel = chosen.routeLabel
        isUsingRemoteRoute = Self.isRemoteServerURL(
            targetURL,
            routeLabel: chosen.routeLabel,
            hasLocalServerConfigured: hasLocalServer
        )
        primaryAccountIdentityOverride = canonicalID
        return true
    }

    /// Pure probe helper exposed for unit testing dual-server selection.
    func selectReachableServerURL(
        primaryURLString: String,
        localURLString: String,
        username: String,
        password: String,
        localProbeTimeout: TimeInterval = 1.5
    ) async -> (connectURL: String, routeLabel: String) {
        let trimmedLocal = localURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLocal.isEmpty,
              let localURL = ServerAddress.normalizedURL(from: trimmedLocal),
              localURL.scheme != "http" || ServerAddress.allowsPlainHTTP(localURL) else {
            return (primaryURLString, "主地址")
        }

        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let probeClient = SubsonicClient(
            baseURL: localURL,
            username: cleanUser,
            password: password,
            transport: transport
        )
        let reachable = await probePingWithTimeout(
            client: probeClient,
            timeoutSeconds: localProbeTimeout
        )
        if reachable {
            return (localURL.absoluteString, "局域网加速")
        }
        return (primaryURLString, "主地址")
    }

    private func probePingWithTimeout(
        client: SubsonicClient,
        timeoutSeconds: TimeInterval
    ) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                (try? await client.ping()) == true
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    @discardableResult
    func signIn(
        serverURL: String,
        username: String,
        password: String,
        settings: AppSettings,
        savesCredentials: Bool = true,
        canonicalPrimaryServerURL: String? = nil,
        routeLabel: String = "主地址",
        preservesCheckingStatus: Bool = false
    ) async -> Bool {
        let cleanServerURL = serverURL.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        let cleanUsername = username.trimmingCharacters(
            in: .whitespacesAndNewlines
        )

        guard !cleanServerURL.isEmpty,
              !cleanUsername.isEmpty,
              !password.isEmpty else {
            fail("请完整填写服务器地址、用户名和密码")
            return false
        }
        guard let url = ServerAddress.normalizedURL(from: cleanServerURL) else {
            fail("服务器地址格式不正确")
            return false
        }
        guard url.scheme != "http" || ServerAddress.allowsPlainHTTP(url) else {
            fail("此域名需要使用 HTTPS。HTTP 仅支持 IP、.local 或本地主机名，请检查服务器地址。")
            return false
        }

        invalidateLoad()
        let revision = loadRevision
        if !preservesCheckingStatus {
            status = .connecting
        }
        libraryErrorMessage = nil
        client = nil
        albums = []
        isDemoMode = false

        let canonicalURL = canonicalPrimaryServerURL.flatMap {
            ServerAddress.normalizedURL(from: $0)
        }
        let canonicalSeedURL = canonicalURL?.absoluteString ?? url.absoluteString
        let resolvedCanonicalID = settings.canonicalAccountID(
            forUsername: cleanUsername,
            fallbackServerURL: canonicalSeedURL
        )
        let candidate = SubsonicClient(
            baseURL: url,
            username: cleanUsername,
            password: password,
            canonicalServerURL: canonicalURL,
            accountIdentity: resolvedCanonicalID,
            transport: transport
        )

        do {
            // Silent progressive startup: ping + fetch the first 300 albums and enter
            // the app immediately, then silently stream remaining pages in background.
            let initialPageSize = 300
            let firstPageTask = Task<[SubsonicAlbum], Error> {
                try Task.checkCancellation()
                guard try await candidate.ping() else {
                    throw SubsonicError.api(code: nil, message: "服务器没有通过 Navidrome 连接验证")
                }
                try Task.checkCancellation()
                return try await candidate.albumList(size: initialPageSize, offset: 0)
            }
            libraryLoadTask = firstPageTask
            let firstPage = try await withTaskCancellationHandler {
                do {
                    return try await firstPageTask.value
                } catch {
                    if firstPageTask.isCancelled { throw CancellationError() }
                    throw error
                }
            } onCancel: {
                firstPageTask.cancel()
            }
            try Task.checkCancellation()

            guard loadRevision == revision else { return false }
            client = candidate
            albums = firstPage
            loadedAlbumCount = firstPage.count
            activeServerRouteLabel = routeLabel
            let hasLocalServer = !settings.localServerURL
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
            isUsingRemoteRoute = Self.isRemoteServerURL(
                url,
                routeLabel: routeLabel,
                hasLocalServerConfigured: hasLocalServer
            )
            let canonicalSeedURL = canonicalPrimaryServerURL
                .flatMap { ServerAddress.normalizedURL(from: $0)?.absoluteString }
                ?? url.absoluteString
            primaryAccountIdentityOverride = settings.canonicalAccountID(
                forUsername: cleanUsername,
                fallbackServerURL: canonicalSeedURL
            )
            if savesCredentials {
                settings.updateConnection(
                    serverURL: url.absoluteString,
                    username: cleanUsername,
                    password: password
                )
            }
            status = .connected

            if firstPage.count >= initialPageSize {
                startBackgroundRemainingAlbumsSync(
                    using: candidate,
                    initialAlbums: firstPage,
                    pageSize: initialPageSize,
                    revision: revision
                )
            }
            return true
        } catch is CancellationError {
            guard loadRevision == revision else { return false }
            status = .signedOut
            return false
        } catch {
            guard loadRevision == revision else { return false }
            fail("连接失败：\(error.localizedDescription)")
            return false
        }
    }

    private func startBackgroundRemainingAlbumsSync(
        using client: SubsonicClient,
        initialAlbums: [SubsonicAlbum],
        pageSize: Int,
        revision: UUID
    ) {
        backgroundAlbumSyncTask?.cancel()
        backgroundAlbumSyncTask = Task { @MainActor [weak self] in
            var seen = Set(initialAlbums.map(\.id))
            var offset = initialAlbums.count
            while !Task.isCancelled {
                do {
                    let page = try await client.albumList(size: pageSize, offset: offset)
                    try Task.checkCancellation()
                    guard let self, self.loadRevision == revision else { return }
                    if page.isEmpty { return }
                    let additions = page.filter { seen.insert($0.id).inserted }
                    if additions.isEmpty { return }
                    self.albums.append(contentsOf: additions)
                    self.loadedAlbumCount = self.albums.count
                    if page.count < pageSize { return }
                    offset += page.count
                } catch {
                    // Best-effort silent continuation; first screen stays intact.
                    return
                }
            }
        }
    }

    func refreshLibrary() async {
        guard !isRefreshing else { return }
        guard let client else {
            status = .signedOut
            return
        }
        invalidateLoad()
        let revision = loadRevision
        isRefreshing = true
        libraryErrorMessage = nil
        defer {
            if loadRevision == revision { isRefreshing = false }
        }
        do {
            let refreshedAlbums = try await loadAlbums(using: client, revision: revision)
            try Task.checkCancellation()
            guard loadRevision == revision else { return }
            albums = refreshedAlbums
        } catch is CancellationError {
            return
        } catch {
            guard loadRevision == revision else { return }
            // A transient Wi-Fi or NAS interruption must not discard the
            // loaded library, stop playback, or force the user to sign in.
            libraryErrorMessage =
                "刷新失败：\(error.localizedDescription)"
        }
    }

    func dismissLibraryError() {
        libraryErrorMessage = nil
    }

    /// Validate both before and after suspension, including reconnects to the same account.
    func songsForCurrentConnection(
        inAlbum albumID: String, using client: SubsonicClient
    ) async throws -> [SubsonicSong] {
        guard isCurrentClient(client) else { throw CancellationError() }
        let songs = try await client.songs(inAlbum: albumID)
        try Task.checkCancellation()
        guard isCurrentClient(client) else { throw CancellationError() }
        return songs
    }

    func isCurrentClient(_ candidate: SubsonicClient) -> Bool {
        status == .connected && client?.connectionID == candidate.connectionID
    }

    /// Resolves a `SubsonicArtist` by display name (caching the artist index after first fetch)
    /// so tapping an artist name from the Player jumps straight into `ArtistView`.
    func resolveArtist(named rawName: String) async -> SubsonicArtist? {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let client else { return nil }
        let primary = LRCLIBLyricsProvider.primaryArtistName(trimmed)
        let targetKey = LRCLIBLyricsProvider.normalizedCompareKey(trimmed)
        let primaryKey = LRCLIBLyricsProvider.normalizedCompareKey(primary)

        if cachedArtists.isEmpty {
            if let fetched = try? await client.artists() {
                cachedArtists = fetched
            }
        }
        if let exact = cachedArtists.first(where: {
            LRCLIBLyricsProvider.normalizedCompareKey($0.name) == targetKey
                || LRCLIBLyricsProvider.normalizedCompareKey($0.name) == primaryKey
        }) {
            return exact
        }
        return cachedArtists.first(where: {
            let key = LRCLIBLyricsProvider.normalizedCompareKey($0.name)
            return !key.isEmpty && (key.contains(primaryKey) || primaryKey.contains(key))
        })
    }

    func requireSignIn() {
        invalidateLoad()
        client = nil
        albums = []
        cachedArtists = []
        isDemoMode = false
        primaryAccountIdentityOverride = nil
        activeServerRouteLabel = "主地址"
        isUsingRemoteRoute = false
        libraryErrorMessage = nil
        status = .signedOut
    }

    func signOut(settings: AppSettings) {
        requireSignIn()
        settings.clearConnection()
    }

    private func fail(_ message: String) {
        invalidateLoad()
        client = nil
        albums = []
        isDemoMode = false
        isUsingRemoteRoute = false
        libraryErrorMessage = nil
        status = .failed(message)
    }

    /// Classifies whether the currently active server URL traverses a remote / WAN / VPN
    /// route (such as Tailscale CGNAT `100.64.0.0/10` or a public domain) rather than home LAN.
    nonisolated static func isRemoteServerURL(
        _ url: URL,
        routeLabel: String,
        hasLocalServerConfigured: Bool
    ) -> Bool {
        if routeLabel == "本地演示" || routeLabel == "局域网加速" {
            return false
        }
        if hasLocalServerConfigured {
            return true
        }
        guard let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty else {
            return false
        }
        if host == "localhost" || host.hasSuffix(".local") || host == "::1" {
            return false
        }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) {
            let a = octets[0]
            let b = octets[1]
            // RFC 1918 & loopback & link-local LAN addresses
            if a == 10 || a == 127 || (a == 192 && b == 168)
                || (a == 172 && (16...31).contains(b))
                || (a == 169 && b == 254) {
                return false
            }
            // Tailscale / CGNAT (100.64.0.0/10) or any public IPv4 is a remote route.
            return true
        }
        if host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd") {
            return false
        }
        // Any public FQDN is treated as remote.
        return true
    }

}
