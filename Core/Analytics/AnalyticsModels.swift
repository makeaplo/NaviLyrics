import Foundation

/// Source surface from which playback was started, enabling richer analytics
/// and future time/context-aware recommendations without cloud tracking.
nonisolated enum PlaybackSourceContext: String, Codable, Sendable {
    case homeShuffle = "home_shuffle"
    case heartbeatMode = "heartbeat_mode"
    case homeRecommend = "home_recommend"
    case homeHeavyRotation = "home_heavy_rotation"
    case homeRediscover = "home_rediscover"
    case homeRecent = "home_recent"
    case album = "album"
    case artist = "artist"
    case playlist = "playlist"
    case favorites = "favorites"
    case allSongs = "all_songs"
    case search = "search"
    case queue = "queue"
    case restore = "restore"
    case unknown = "unknown"
}

/// Immutable per-queue-entry provenance attached when a track enters the playback queue
/// from a recommendation surface (For You, Heartbeat Mode, or Apple Reunion).
/// Persisted alongside the queue so switching queues or restarting the app never misattributes outcomes.
nonisolated struct QueueEntryAttribution: Codable, Hashable, Sendable {
    let source: PlaybackSourceContext
    let engine: String
    let automatic: Bool
    let shelfID: String?
    let rank: Int?
    let slotKind: String?

    init(
        source: PlaybackSourceContext,
        engine: String,
        automatic: Bool,
        shelfID: String? = nil,
        rank: Int? = nil,
        slotKind: String? = nil
    ) {
        self.source = source
        self.engine = engine
        self.automatic = automatic
        self.shelfID = shelfID
        self.rank = rank
        self.slotKind = slotKind
    }
}

nonisolated struct UIInteractionEvent: Codable, Sendable, Identifiable, Equatable {
    let id: String
    let timestamp: Date
    let name: String
    let screen: String
    let properties: [String: String]

    init(
        id: String = UUID().uuidString,
        timestamp: Date = Date(),
        name: String,
        screen: String,
        properties: [String: String] = [:]
    ) {
        self.id = id
        self.timestamp = timestamp
        self.name = name
        self.screen = screen
        self.properties = properties
    }
}

/// High-precision listening session ledger record captured on track completion,
/// skip, or track switch. Powers self-hosted analytics, Heartbeat Mode, and recaps.
nonisolated struct ListeningSessionRecord: Codable, Sendable, Identifiable, Equatable {
    let id: String
    let startedAt: Date
    let endedAt: Date
    let songID: String
    let title: String
    let artist: String
    let album: String
    let durationSeconds: Double
    let playedSeconds: Double
    let completionRatio: Double
    let hourOfDay: Int
    let dayOfWeek: Int
    let isWeekend: Bool
    let sourceContext: String
    let wasSkipped: Bool
    let wasCompleted: Bool
    let networkType: String
    let crossfadeUsed: Bool
    // v0.7.0 audio & playback-rate telemetry
    let bpm: Int?
    let bitRate: Int?
    let samplingRate: Int?
    let bitDepth: Int?
    let suffix: String?
    let genre: String?
    let year: Int?
    let playbackRate: Double
    let seekCount: Int
    let pauseCount: Int
    let skipPositionSeconds: Double?
    let isHeartbeatMode: Bool
    let isAutoAdvanced: Bool?

    init(
        id: String = UUID().uuidString,
        startedAt: Date,
        endedAt: Date,
        songID: String,
        title: String,
        artist: String,
        album: String,
        durationSeconds: Double,
        playedSeconds: Double,
        sourceContext: PlaybackSourceContext,
        wasSkipped: Bool,
        wasCompleted: Bool,
        networkType: String,
        crossfadeUsed: Bool,
        bpm: Int? = nil,
        bitRate: Int? = nil,
        samplingRate: Int? = nil,
        bitDepth: Int? = nil,
        suffix: String? = nil,
        genre: String? = nil,
        year: Int? = nil,
        playbackRate: Double = 1.0,
        seekCount: Int = 0,
        pauseCount: Int = 0,
        skipPositionSeconds: Double? = nil,
        isHeartbeatMode: Bool = false,
        isAutoAdvanced: Bool? = nil,
        calendar: Calendar = .current
    ) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.songID = songID
        self.title = title
        self.artist = artist
        self.album = album
        let safeDuration = durationSeconds.isFinite && durationSeconds > 0 ? durationSeconds : 0
        let safePlayed = playedSeconds.isFinite && playedSeconds > 0 ? playedSeconds : 0
        self.durationSeconds = safeDuration
        self.playedSeconds = safePlayed
        if safeDuration > 0 {
            self.completionRatio = min(max(safePlayed / safeDuration, 0), 1)
        } else {
            self.completionRatio = wasCompleted ? 1 : 0
        }
        let comps = calendar.dateComponents([.hour, .weekday], from: startedAt)
        self.hourOfDay = comps.hour ?? 0
        let weekday = comps.weekday ?? 1
        self.dayOfWeek = weekday
        self.isWeekend = (weekday == 1 || weekday == 7)
        self.sourceContext = sourceContext.rawValue
        self.wasSkipped = wasSkipped
        self.wasCompleted = wasCompleted
        self.networkType = networkType
        self.crossfadeUsed = crossfadeUsed
        self.bpm = bpm.flatMap { $0 > 0 ? $0 : nil }
        self.bitRate = bitRate.flatMap { $0 > 0 ? $0 : nil }
        self.samplingRate = samplingRate.flatMap { $0 > 0 ? $0 : nil }
        self.bitDepth = bitDepth.flatMap { $0 > 0 ? $0 : nil }
        let trimmedSuffix = suffix?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.suffix = trimmedSuffix?.isEmpty == false ? trimmedSuffix : nil
        let trimmedGenre = genre?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.genre = trimmedGenre?.isEmpty == false ? trimmedGenre : nil
        self.year = year.flatMap { $0 > 0 ? $0 : nil }
        self.playbackRate = playbackRate.isFinite && playbackRate > 0 ? playbackRate : 1.0
        self.seekCount = max(seekCount, 0)
        self.pauseCount = max(pauseCount, 0)
        self.skipPositionSeconds = skipPositionSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.isHeartbeatMode = isHeartbeatMode
        self.isAutoAdvanced = isAutoAdvanced
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        endedAt = try c.decode(Date.self, forKey: .endedAt)
        songID = try c.decode(String.self, forKey: .songID)
        title = try c.decode(String.self, forKey: .title)
        artist = try c.decode(String.self, forKey: .artist)
        album = try c.decode(String.self, forKey: .album)
        durationSeconds = try c.decode(Double.self, forKey: .durationSeconds)
        playedSeconds = try c.decode(Double.self, forKey: .playedSeconds)
        completionRatio = try c.decode(Double.self, forKey: .completionRatio)
        hourOfDay = try c.decode(Int.self, forKey: .hourOfDay)
        dayOfWeek = try c.decode(Int.self, forKey: .dayOfWeek)
        isWeekend = try c.decode(Bool.self, forKey: .isWeekend)
        sourceContext = try c.decode(String.self, forKey: .sourceContext)
        wasSkipped = try c.decode(Bool.self, forKey: .wasSkipped)
        wasCompleted = try c.decode(Bool.self, forKey: .wasCompleted)
        networkType = try c.decode(String.self, forKey: .networkType)
        crossfadeUsed = try c.decode(Bool.self, forKey: .crossfadeUsed)
        bpm = try c.decodeIfPresent(Int.self, forKey: .bpm)
        bitRate = try c.decodeIfPresent(Int.self, forKey: .bitRate)
        samplingRate = try c.decodeIfPresent(Int.self, forKey: .samplingRate)
        bitDepth = try c.decodeIfPresent(Int.self, forKey: .bitDepth)
        suffix = try c.decodeIfPresent(String.self, forKey: .suffix)
        genre = try c.decodeIfPresent(String.self, forKey: .genre)
        year = try c.decodeIfPresent(Int.self, forKey: .year)
        playbackRate = try c.decodeIfPresent(Double.self, forKey: .playbackRate) ?? 1.0
        seekCount = try c.decodeIfPresent(Int.self, forKey: .seekCount) ?? 0
        pauseCount = try c.decodeIfPresent(Int.self, forKey: .pauseCount) ?? 0
        skipPositionSeconds = try c.decodeIfPresent(Double.self, forKey: .skipPositionSeconds)
        isHeartbeatMode = try c.decodeIfPresent(Bool.self, forKey: .isHeartbeatMode) ?? false
        isAutoAdvanced = try c.decodeIfPresent(Bool.self, forKey: .isAutoAdvanced)
    }
}

nonisolated struct AnalyticsDeviceInfo: Codable, Sendable, Equatable {
    let deviceID: String
    let appVersion: String
    let buildNumber: String
    let osVersion: String
    let deviceModel: String
}

nonisolated struct ShadowTrackSummary: Codable, Sendable, Equatable {
    let songID: String
    let title: String
    let artist: String
    let album: String
    let bpm: Int?
    let acousticSimilarity: Double?
    let reason: String?
}

nonisolated struct ShadowRoundMetrics: Codable, Sendable, Equatable {
    let trackCount: Int
    let uniqueArtistCount: Int
    let topArtistName: String?
    let topArtistCount: Int
    let topArtistShare: Double
    let avgAcousticSimilarity: Double?
    let avgBPMJump: Double?
    let adjacentSameArtistCount: Int
}

nonisolated struct ShadowEvaluationRecord: Codable, Sendable, Identifiable, Equatable {
    let id: String
    let createdAt: Date
    let experimentID: String
    let experimentName: String
    let prodEngine: String
    let shadowEngine: String
    let steerMode: String
    let trigger: String
    let seedSongID: String?
    let seedTitle: String?
    let seedArtist: String?
    let sessionWindowSize: Int
    let candidateCount: Int
    let overlapCount: Int
    let replacedCount: Int
    let prodMetrics: ShadowRoundMetrics
    let shadowMetrics: ShadowRoundMetrics
    let prodTracks: [ShadowTrackSummary]
    let shadowTracks: [ShadowTrackSummary]
    let elapsedMs: Double
}

nonisolated struct AnalyticsUploadBatch: Codable, Sendable {
    let schemaVersion: Int
    let batchID: String
    let sentAt: Date
    let device: AnalyticsDeviceInfo
    let uiEvents: [UIInteractionEvent]
    let listeningSessions: [ListeningSessionRecord]
    let diagnosticLogs: [PlaybackDiagnosticsLog.Entry]
    let trigger: String
    let shadowEvaluations: [ShadowEvaluationRecord]?

    init(
        schemaVersion: Int,
        batchID: String,
        sentAt: Date,
        device: AnalyticsDeviceInfo,
        uiEvents: [UIInteractionEvent],
        listeningSessions: [ListeningSessionRecord],
        diagnosticLogs: [PlaybackDiagnosticsLog.Entry],
        trigger: String,
        shadowEvaluations: [ShadowEvaluationRecord]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.batchID = batchID
        self.sentAt = sentAt
        self.device = device
        self.uiEvents = uiEvents
        self.listeningSessions = listeningSessions
        self.diagnosticLogs = diagnosticLogs
        self.trigger = trigger
        self.shadowEvaluations = shadowEvaluations
    }
}

nonisolated struct AnalyticsIngestResponse: Codable, Sendable {
    struct AcceptedCounts: Codable, Sendable {
        let uiEvents: Int
        let listeningSessions: Int
        let diagnosticLogs: Int
        let shadowEvaluations: Int?
    }

    let status: String
    let batchID: String?
    let serverVersion: String?
    let capabilities: [String]?
    let accepted: AcceptedCounts?
}
