import Accelerate
import CryptoKit
import Foundation
import Observation

nonisolated struct MusePackFileDigest: Codable, Sendable, Equatable {
    let path: String
    let bytes: Int
    let sha256: String
}

nonisolated struct MusePackFiles: Codable, Sendable, Equatable {
    let tracks: MusePackFileDigest
    let vectors: MusePackFileDigest
}

nonisolated struct MusePackManifest: Codable, Sendable, Equatable {
    let status: String
    let schemaVersion: Int
    let snapshotID: String?
    let generatedAt: String?
    let modelID: String?
    let dimensions: Int?
    let trackCount: Int
    let sourceFile: String?
    let files: MusePackFiles?
}

nonisolated struct MuseTrackFeature: Codable, Sendable, Equatable {
    let id: String
    let row: Int
    let title: String
    let author: String
    let album: String
    let bpm: Double?
    let energy: Double?
    let energyPct: Double?
    let mood: [String]?
}

nonisolated enum MuseFeatureValidationError: LocalizedError, Sendable, Equatable {
    case emptyPack
    case unsupportedSchema(Int)
    case unsupportedDimensions(Int)
    case digestMismatch(String)
    case sizeMismatch(String)
    case duplicateTrackID(String)
    case invalidRowIndex
    case invalidVectorData

    var errorDescription: String? {
        switch self {
        case .emptyPack:
            "NAS 尚未导入 AudioMuse 特征包，请先在看板上传官方 .sql 备份。"
        case let .unsupportedSchema(v):
            "特征包协议版本不兼容（v\(v)）。"
        case let .unsupportedDimensions(d):
            "特征包向量维度不兼容（\(d) 维，需要 200 维）。"
        case let .digestMismatch(file):
            "特征包校验失败（\(file) SHA-256 不一致），已保留旧缓存。"
        case let .sizeMismatch(file):
            "特征包大小异常（\(file)），已保留旧缓存。"
        case let .duplicateTrackID(id):
            "特征包包含重复歌曲 ID（\(id)），已拒绝写入。"
        case .invalidRowIndex:
            "特征包行号索引不连续，已拒绝写入。"
        case .invalidVectorData:
            "特征包包含无效或零范数向量，已拒绝写入。"
        }
    }
}

/// Immutable, thread-safe in-memory AudioMuse snapshot consumed off the main thread
/// by `RadioContext` and `PersonalizedRecommendationEngine`.
nonisolated struct MuseFeatureSnapshot: Sendable {
    static let expectedSchemaVersion = 1
    static let expectedDimensions = 200

    let snapshotID: String
    let generatedAt: String
    let dimensions: Int
    let tracksByID: [String: MuseTrackFeature]
    let vectors: [Float]

    var trackCount: Int { tracksByID.count }

    func trustedFeature(for song: SubsonicSong) -> MuseTrackFeature? {
        trustedFeature(id: song.id, title: song.title, artist: song.artist)
    }

    func trustedFeature(for song: NowPlayingSong) -> MuseTrackFeature? {
        trustedFeature(id: song.id, title: song.title, artist: song.artist)
    }

    func trustedFeature(id: String, title: String, artist: String) -> MuseTrackFeature? {
        guard let feature = tracksByID[id] else { return nil }
        guard feature.row >= 0, (feature.row + 1) * dimensions <= vectors.count else { return nil }
        guard Self.isTrustedMatch(songTitle: title, songArtist: artist, feature: feature) else {
            return nil
        }
        return feature
    }

    func cosineSimilarity(from lhs: MuseTrackFeature, to rhs: MuseTrackFeature) -> Double? {
        let dim = dimensions
        let offsetA = lhs.row * dim
        let offsetB = rhs.row * dim
        guard offsetA >= 0, offsetB >= 0,
              offsetA + dim <= vectors.count,
              offsetB + dim <= vectors.count else {
            return nil
        }
        var dot: Float = 0
        vectors.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_dotpr(base + offsetA, 1, base + offsetB, 1, &dot, vDSP_Length(dim))
        }
        guard dot.isFinite else { return nil }
        return Double(min(max(dot, -1), 1))
    }

    /// Whole-library acoustic recall before preference truncation so unfamiliar gems
    /// with strong sonic similarity can enter the candidate pool.
    func topSimilarSongIDs(
        to seed: MuseTrackFeature,
        among songs: [SubsonicSong],
        excludedIDs: Set<String>,
        limit: Int
    ) -> [String] {
        guard limit > 0 else { return [] }
        var scored: [(id: String, sim: Double)] = []
        scored.reserveCapacity(min(songs.count, 1024))
        for song in songs {
            guard song.id != seed.id, !excludedIDs.contains(song.id) else { continue }
            guard let feature = trustedFeature(for: song),
                  let sim = cosineSimilarity(from: seed, to: feature) else { continue }
            scored.append((song.id, sim))
        }
        scored.sort { lhs, rhs in
            if lhs.sim != rhs.sim { return lhs.sim > rhs.sim }
            return lhs.id < rhs.id
        }
        return Array(scored.prefix(limit).map(\.id))
    }

    func matchReport(for songs: [SubsonicSong]) -> (matched: Int, conflicts: Int, missing: Int) {
        var matched = 0
        var conflicts = 0
        var missing = 0
        for song in songs {
            if tracksByID[song.id] == nil {
                missing += 1
            } else if trustedFeature(for: song) != nil {
                matched += 1
            } else {
                conflicts += 1
            }
        }
        return (matched, conflicts, missing)
    }

    // MARK: - Strict-but-Benign Match Validation

    private static let hardVocalMarkers: Set<String> = [
        "instrumental", "karaoke", "acapella"
    ]
    private static let hardCJKMarkers: [String] = ["伴奏"]
    private static let softVersionMarkers: Set<String> = [
        "remix", "live", "cover", "demo"
    ]
    private static let placeholderAuthors: Set<String> = [
        "[unknown artist]", "unknown artist", "various artists", "unknown"
    ]
    private static let rawYouTubeTitleRegexes: [NSRegularExpression] = [
        "^\\d{2,3}\\s+",
        "\\s[-—–]\\s",
        "(?i)(?:official\\s+(?:video|audio|mv|lyric)|lyric\\s*video|\\(lyrics?\\)|\\[lyrics?\\]|\\(audio\\)|live\\s+clip|music\\s+video|youtube|\\bvevo\\b)",
        "[|【】『』《》]",
        "翻唱|翻跳"
    ].compactMap { try? NSRegularExpression(pattern: $0) }
    private static let benignParentheticalRegexes: [NSRegularExpression] = [
        "\\s*[\\(\\[]\\s*(?:feat\\.|ft\\.|with|interlude|explicit|deluxe|bonus track|movie edit|20\\d\\d remastered|remastered|original mix|festival mix|radio edit|acoustic(?:\\s+audio)?|audio|lyrics?|lyric video|official[^\\)\\]]*|prod\\.[^\\)\\]]*)[^\\)\\]]*[\\)\\]]",
        "\\s*-\\s*20\\d\\d\\s+remastered\\s*-?",
        "\\s+(?:feat\\.|ft\\.)\\s+[^-\\(\\[\\:：]+"
    ].compactMap { try? NSRegularExpression(pattern: $0) }
    private static let anyParentheticalRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "\\s*[\\(\\[][^\\)\\]]*[\\)\\]]"
    )
    private static let compactStripSet = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "()[]{}'\"《》「」『』【】-_~:,，、.。!！?？&＆/"))

    static func isTrustedMatch(songTitle: String, songArtist: String, feature: MuseTrackFeature) -> Bool {
        let sTitle = normalizeText(songTitle)
        let fTitle = normalizeText(feature.title)
        guard !sTitle.isEmpty, !fTitle.isEmpty else { return false }

        // 1. Always reject vocal vs instrumental/karaoke/acapella/伴奏 conflicts.
        if extractMarkers(from: sTitle, ascii: hardVocalMarkers, cjk: hardCJKMarkers)
            != extractMarkers(from: fTitle, ascii: hardVocalMarkers, cjk: hardCJKMarkers) {
            return false
        }

        let sArtists = filteredArtistTokens(songArtist)
        let fArtists = filteredArtistTokens(feature.author)
        let overlapCount = sArtists.intersection(fArtists).count

        // Fast path for clean identical titles with overlapping artist.
        if sTitle == fTitle && (overlapCount > 0 || sArtists.isEmpty || fArtists.isEmpty) {
            return true
        }

        let isRawYouTube = isRawYouTubeTitle(rawTitle: feature.title, rawAuthor: feature.author)

        // 2. Reject remix/live/cover/demo mismatch on clean non-YouTube tracks unless
        //    multi-artist collaboration overlaps on 2+ artists (e.g., "34+35 (remix)" vs "34+35").
        if extractMarkers(from: sTitle, ascii: softVersionMarkers, cjk: [])
            != extractMarkers(from: fTitle, ascii: softVersionMarkers, cjk: []) {
            if !isRawYouTube && overlapCount < 2 {
                return false
            }
        }

        let sBase = stripBenignParentheticals(sTitle)
        let fBase = stripBenignParentheticals(fTitle)
        let sc = compactText(sBase)
        let fc = compactText(fBase)
        let ftCompact = compactText(fTitle)

        var titleMatches = tolerantSubstringMatch(sc, fc) || tolerantSubstringMatch(sc, ftCompact)
        if !titleMatches && isRawYouTube {
            let scLoose = compactText(stripAllParentheticals(sBase))
            let fcLoose = compactText(stripAllParentheticals(fBase))
            titleMatches = tolerantSubstringMatch(scLoose, fcLoose) || tolerantSubstringMatch(scLoose, ftCompact)
        }

        let fAuthorCompact = compactText(normalizeText(feature.author))
        let artistSubMatch = !fAuthorCompact.isEmpty && sArtists.contains { tok in
            let tc = compactText(tok)
            return tc.count >= 2 && (fAuthorCompact.contains(tc) || tc.contains(fAuthorCompact))
        }
        let artistInRawTitle = isRawYouTube && sArtists.contains { tok in
            let tc = compactText(tok)
            return tc.count >= 2 && ftCompact.contains(tc)
        }

        // Handle Bilibili/YouTube cover compilations whose raw title names the artist + 翻唱/翻跳.
        if !titleMatches && artistInRawTitle && (feature.title.contains("翻唱") || feature.title.contains("翻跳")) {
            titleMatches = true
        }

        let artistMatches = overlapCount > 0
            || sArtists.isEmpty
            || fArtists.isEmpty
            || artistSubMatch
            || artistInRawTitle
            || (isRawYouTube && titleMatches)

        return titleMatches && artistMatches
    }

    private static func normalizeText(_ text: String) -> String {
        var s = text.precomposedStringWithCompatibilityMapping.lowercased()
        for (src, dst) in [
            ("’", "'"), ("‘", "'"), ("“", "\""), ("”", "\""),
            ("‐", "-"), ("–", "-"), ("—", "-"), ("－", "-"), ("∕", "/"),
            ("〜", "~"), ("～", "~"),
            ("（", "("), ("）", ")"), ("［", "["), ("］", "]"),
            ("「", "\""), ("」", "\""), ("『", "\""), ("』", "\"")
        ] {
            s = s.replacingOccurrences(of: src, with: dst)
        }
        return s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func compactText(_ normalized: String) -> String {
        String(normalized.unicodeScalars.filter { !compactStripSet.contains($0) })
    }

    private static func tolerantSubstringMatch(_ lhs: String, _ rhs: String) -> Bool {
        guard !lhs.isEmpty, !rhs.isEmpty else { return false }
        if lhs == rhs || lhs.contains(rhs) || rhs.contains(lhs) {
            return true
        }
        // Tolerate truncated pre-cleanup filenames (e.g., "I'm Yours Under the Mistlet" vs "...Mistletoe").
        if lhs.count >= 12, rhs.contains(String(lhs.prefix(12))) { return true }
        if rhs.count >= 12, lhs.contains(String(rhs.prefix(12))) { return true }
        return false
    }

    private static func filteredArtistTokens(_ artist: String) -> Set<String> {
        let normalized = normalizeText(artist)
        guard !placeholderAuthors.contains(normalized) else { return [] }
        return RadioContext.artistTokens(normalized).filter { !placeholderAuthors.contains($0) }
    }

    private static func isRawYouTubeTitle(rawTitle: String, rawAuthor: String) -> Bool {
        if placeholderAuthors.contains(normalizeText(rawAuthor)) {
            return true
        }
        let range = NSRange(rawTitle.startIndex..<rawTitle.endIndex, in: rawTitle)
        return rawYouTubeTitleRegexes.contains { $0.firstMatch(in: rawTitle, range: range) != nil }
    }

    private static func extractMarkers(from normalizedTitle: String, ascii: Set<String>, cjk: [String]) -> Set<String> {
        var found = Set<String>()
        for token in normalizedTitle.split(whereSeparator: { !($0.isLetter || $0.isNumber) }) {
            let word = String(token)
            if ascii.contains(word) {
                found.insert(word)
            }
        }
        for marker in cjk where normalizedTitle.contains(marker) {
            found.insert(marker)
        }
        return found
    }

    private static func stripBenignParentheticals(_ normalizedTitle: String) -> String {
        guard normalizedTitle.contains("(") || normalizedTitle.contains("[")
                || normalizedTitle.contains("remastered") || normalizedTitle.contains("feat.")
                || normalizedTitle.contains("ft.") else {
            return normalizedTitle
        }
        var s = normalizedTitle
        for regex in benignParentheticalRegexes {
            let range = NSRange(s.startIndex..<s.endIndex, in: s)
            s = regex.stringByReplacingMatches(in: s, range: range, withTemplate: "")
        }
        return s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func stripAllParentheticals(_ normalizedTitle: String) -> String {
        guard let regex = anyParentheticalRegex,
              normalizedTitle.contains("(") || normalizedTitle.contains("[") else {
            return normalizedTitle
        }
        let range = NSRange(normalizedTitle.startIndex..<normalizedTitle.endIndex, in: normalizedTitle)
        return regex.stringByReplacingMatches(in: normalizedTitle, range: range, withTemplate: "")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    // MARK: - Pack Validator

    static func validateAndBuild(
        manifestData: Data,
        tracksData: Data,
        vectorsData: Data
    ) throws -> MuseFeatureSnapshot {
        let manifest = try JSONDecoder().decode(MusePackManifest.self, from: manifestData)
        guard manifest.status == "ok",
              let snapshotID = manifest.snapshotID, !snapshotID.isEmpty,
              let files = manifest.files,
              manifest.trackCount > 0 else {
            throw MuseFeatureValidationError.emptyPack
        }
        guard manifest.schemaVersion == expectedSchemaVersion else {
            throw MuseFeatureValidationError.unsupportedSchema(manifest.schemaVersion)
        }
        let dim = manifest.dimensions ?? 0
        guard dim == expectedDimensions else {
            throw MuseFeatureValidationError.unsupportedDimensions(dim)
        }

        guard tracksData.count == files.tracks.bytes else {
            throw MuseFeatureValidationError.sizeMismatch("tracks.json")
        }
        guard sha256Hex(tracksData) == files.tracks.sha256.lowercased() else {
            throw MuseFeatureValidationError.digestMismatch("tracks.json")
        }
        guard vectorsData.count == files.vectors.bytes else {
            throw MuseFeatureValidationError.sizeMismatch("vectors.f32")
        }
        guard sha256Hex(vectorsData) == files.vectors.sha256.lowercased() else {
            throw MuseFeatureValidationError.digestMismatch("vectors.f32")
        }

        let tracks = try JSONDecoder().decode([MuseTrackFeature].self, from: tracksData)
        guard tracks.count == manifest.trackCount else {
            throw MuseFeatureValidationError.sizeMismatch("trackCount")
        }
        let expectedVectorBytes = tracks.count * dim * MemoryLayout<Float>.size
        guard vectorsData.count == expectedVectorBytes else {
            throw MuseFeatureValidationError.sizeMismatch("vectors.f32")
        }

        var tracksByID = [String: MuseTrackFeature](minimumCapacity: tracks.count)
        for (expectedRow, track) in tracks.enumerated() {
            guard track.row == expectedRow else {
                throw MuseFeatureValidationError.invalidRowIndex
            }
            if tracksByID[track.id] != nil {
                throw MuseFeatureValidationError.duplicateTrackID(track.id)
            }
            tracksByID[track.id] = track
        }

        var floats = [Float](repeating: 0, count: tracks.count * dim)
        vectorsData.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt32.self)
            for i in 0..<floats.count {
                floats[i] = Float(bitPattern: UInt32(littleEndian: ptr[i]))
            }
        }

        // Verify finiteness and non-zero norm per row; ensure unit length.
        for row in 0..<tracks.count {
            let start = row * dim
            var normSq: Double = 0
            for j in 0..<dim {
                let v = floats[start + j]
                guard v.isFinite else {
                    throw MuseFeatureValidationError.invalidVectorData
                }
                normSq += Double(v) * Double(v)
            }
            guard normSq.isFinite, normSq > 1e-12 else {
                throw MuseFeatureValidationError.invalidVectorData
            }
            if abs(normSq - 1.0) > 1e-3 {
                let inv = Float(1.0 / sqrt(normSq))
                for j in 0..<dim {
                    floats[start + j] *= inv
                }
            }
        }

        return MuseFeatureSnapshot(
            snapshotID: snapshotID,
            generatedAt: manifest.generatedAt ?? "",
            dimensions: dim,
            tracksByID: tracksByID,
            vectors: floats
        )
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

@MainActor
@Observable
final class MuseFeatureStore {
    static let shared = MuseFeatureStore()

    private(set) var activeAccount = ""
    private(set) var snapshot: MuseFeatureSnapshot?
    private(set) var isSyncing = false
    private(set) var lastSyncedAt: Date?
    private(set) var lastStatusMessage: String?
    private(set) var lastErrorMessage: String?

    private let rootDirectory: URL
    var storageRootDirectory: URL { rootDirectory }
    private let transport: any AnalyticsHTTPTransport
    private let defaults: UserDefaults
    private var syncTask: Task<Bool, Never>?
    private let autoSyncInterval: TimeInterval = 24 * 3600

    init(
        rootDirectory: URL? = nil,
        transport: any AnalyticsHTTPTransport = URLSessionAnalyticsTransport(timeout: 25),
        defaults: UserDefaults = .standard
    ) {
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            self.rootDirectory = PersistentStoragePaths.durableDirectory(
                subpath: "MuseFeatures",
                legacyCachesSubpath: "MuseFeatures",
                excludeFromBackup: true
            )
        }
        self.transport = transport
        self.defaults = defaults
    }

    func activate(account: String) {
        guard activeAccount != account else { return }
        syncTask?.cancel()
        syncTask = nil
        isSyncing = false
        activeAccount = account
        lastErrorMessage = nil
        lastStatusMessage = nil

        guard !account.isEmpty else {
            snapshot = nil
            lastSyncedAt = nil
            return
        }
        lastSyncedAt = defaults.object(forKey: syncedAtKey(for: account)) as? Date
        snapshot = loadPersistedSnapshot(for: account)
    }

    func deactivate() {
        syncTask?.cancel()
        syncTask = nil
        isSyncing = false
        activeAccount = ""
        snapshot = nil
        lastSyncedAt = nil
        lastStatusMessage = nil
        lastErrorMessage = nil
    }

    func currentSnapshot(for account: String) -> MuseFeatureSnapshot? {
        guard !account.isEmpty else { return nil }
        if activeAccount != account {
            activate(account: account)
        }
        return snapshot
    }

    func clearCache(for account: String) {
        guard !account.isEmpty else { return }
        if activeAccount == account {
            syncTask?.cancel()
            syncTask = nil
            isSyncing = false
            snapshot = nil
            lastSyncedAt = nil
            lastErrorMessage = nil
            lastStatusMessage = "已清除本地 AudioMuse 缓存，心动将使用 local-v2。"
        }
        defaults.removeObject(forKey: syncedAtKey(for: account))
        try? FileManager.default.removeItem(at: accountDirectory(for: account))
    }

    @discardableResult
    func syncIfEligible(
        settings: AppSettings,
        activeServerURL: String?,
        account: String,
        isDemoMode: Bool,
        isWiFi: Bool = NetworkPathMonitor.shared.isWiFi,
        force: Bool = false
    ) async -> Bool {
        guard !isDemoMode, !account.isEmpty else { return false }
        if activeAccount != account { activate(account: account) }
        if !force {
            guard settings.museAcousticRadioEnabled, isWiFi else { return false }
            if let lastSyncedAt, Date().timeIntervalSince(lastSyncedAt) < autoSyncInterval, snapshot != nil {
                return false
            }
        }
        guard !NASRouteManager.shared.companionCandidates(
            settings: settings,
            activeNavidromeURL: activeServerURL
        ).isEmpty else {
            if force {
                lastErrorMessage = "未找到可用的 NAS 伴侣服务地址，请先在「账号与连接通道」确认连接。"
            }
            return false
        }
        // Probe manifest through NASRouteManager so unreachable home LAN fails over to Remote in <=3s
        // instead of stalling 25s on away Wi-Fi.
        do {
            let (_, http, reachableCandidate) = try await NASRouteManager.shared.executeCompanionRequest(
                path: "api/v1/muse/manifest",
                method: "GET",
                settings: settings,
                activeNavidromeURL: activeServerURL,
                transport: transport
            )
            guard (200...299).contains(http.statusCode) else {
                if force {
                    lastErrorMessage = http.statusCode == 401
                        ? "NAS 校验令牌不匹配（HTTP 401）"
                        : "同步特征包失败（HTTP \(http.statusCode)）"
                }
                return false
            }
            return await sync(
                baseURL: reachableCandidate.url,
                token: settings.analyticsToken,
                account: account
            )
        } catch {
            if force {
                lastErrorMessage = "连接 NAS 同步特征包失败：\(error.localizedDescription)"
            }
            return false
        }
    }

    @discardableResult
    func sync(
        baseURL: URL,
        token: String,
        account: String
    ) async -> Bool {
        guard !account.isEmpty else { return false }
        if activeAccount != account { activate(account: account) }
        if let existing = syncTask {
            return await existing.value
        }

        isSyncing = true
        lastErrorMessage = nil
        lastStatusMessage = "正在检查 AudioMuse 特征包版本…"

        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            defer {
                if self.activeAccount == account {
                    self.isSyncing = false
                    self.syncTask = nil
                }
            }
            do {
                let manifestData = try await fetchData(
                    url: baseURL.appendingPathComponent("api/v1/muse/manifest"),
                    token: token
                )
                try Task.checkCancellation()
                guard self.activeAccount == account else { return false }

                let manifest = try JSONDecoder().decode(MusePackManifest.self, from: manifestData)
                guard manifest.status == "ok", let snapshotID = manifest.snapshotID, !snapshotID.isEmpty else {
                    throw MuseFeatureValidationError.emptyPack
                }

                if let current = self.snapshot, current.snapshotID == snapshotID {
                    let now = Date()
                    self.lastSyncedAt = now
                    self.defaults.set(now, forKey: self.syncedAtKey(for: account))
                    self.lastStatusMessage = "特征包已是最新（\(current.trackCount) 首）"
                    return true
                }

                self.lastStatusMessage = "正在下载特征包（\(manifest.trackCount) 首）…"
                async let tracksDataTask = fetchData(
                    url: baseURL.appendingPathComponent("api/v1/muse/tracks"),
                    token: token
                )
                async let vectorsDataTask = fetchData(
                    url: baseURL.appendingPathComponent("api/v1/muse/vectors"),
                    token: token
                )
                let (tracksData, vectorsData) = try await (tracksDataTask, vectorsDataTask)
                try Task.checkCancellation()
                guard self.activeAccount == account else { return false }

                let validated = try await Task.detached(priority: .utility) {
                    try MuseFeatureSnapshot.validateAndBuild(
                        manifestData: manifestData,
                        tracksData: tracksData,
                        vectorsData: vectorsData
                    )
                }.value
                try Task.checkCancellation()
                guard self.activeAccount == account else { return false }

                try persistAtomically(
                    manifestData: manifestData,
                    tracksData: tracksData,
                    vectorsData: vectorsData,
                    for: account
                )
                self.snapshot = validated
                let now = Date()
                self.lastSyncedAt = now
                self.defaults.set(now, forKey: self.syncedAtKey(for: account))
                self.lastStatusMessage = "已同步 \(validated.trackCount) 首 AudioMuse 声学特征"
                return true
            } catch is CancellationError {
                return false
            } catch {
                guard self.activeAccount == account else { return false }
                self.lastErrorMessage = error.localizedDescription
                self.lastStatusMessage = self.snapshot != nil
                    ? "本次同步失败，继续使用上次缓存（\(self.snapshot!.trackCount) 首）"
                    : "同步失败，当前继续使用 local-v2"
                return false
            }
        }
        syncTask = task
        return await task.value
    }

    // MARK: - Transport & Atomic Disk Persistence

    private func fetchData(url: URL, token: String) async throws -> Data {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            req.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await transport.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw NSError(
                domain: "MuseFeatureStore",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "NAS 令牌验证失败（HTTP \(http.statusCode)），请检查上报令牌。"]
            )
        }
        guard (200...299).contains(http.statusCode) else {
            throw NSError(
                domain: "MuseFeatureStore",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "NAS 返回异常状态（HTTP \(http.statusCode)）。"]
            )
        }
        return data
    }

    private func persistAtomically(
        manifestData: Data,
        tracksData: Data,
        vectorsData: Data,
        for account: String
    ) throws {
        let dir = accountDirectory(for: account)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try tracksData.write(to: dir.appendingPathComponent("tracks.json"), options: .atomic)
        try vectorsData.write(to: dir.appendingPathComponent("vectors.f32"), options: .atomic)
        try manifestData.write(to: dir.appendingPathComponent("manifest.json"), options: .atomic)
    }

    private func loadPersistedSnapshot(for account: String) -> MuseFeatureSnapshot? {
        let dir = accountDirectory(for: account)
        guard let mData = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
              let tData = try? Data(contentsOf: dir.appendingPathComponent("tracks.json")),
              let vData = try? Data(contentsOf: dir.appendingPathComponent("vectors.f32")) else {
            return nil
        }
        return try? MuseFeatureSnapshot.validateAndBuild(
            manifestData: mData,
            tracksData: tData,
            vectorsData: vData
        )
    }

    private func accountDirectory(for account: String) -> URL {
        let digest = MuseFeatureSnapshot.sha256Hex(Data(account.utf8))
        return rootDirectory.appendingPathComponent(digest, isDirectory: true)
    }

    private func syncedAtKey(for account: String) -> String {
        "muse.lastSyncedAt.v1." + MuseFeatureSnapshot.sha256Hex(Data(account.utf8))
    }
}
