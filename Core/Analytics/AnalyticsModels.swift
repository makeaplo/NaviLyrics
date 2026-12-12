import Foundation

/// Source surface from which playback was started, enabling richer analytics
/// and future time/context-aware recommendations without cloud tracking.
nonisolated enum PlaybackSourceContext: String, Codable, Sendable {
    case homeShuffle = "home_shuffle"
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
/// skip, or track switch. Powers self-hosted analytics and upcoming v0.6 recaps.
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
    }
}

nonisolated struct AnalyticsDeviceInfo: Codable, Sendable, Equatable {
    let deviceID: String
    let appVersion: String
    let buildNumber: String
    let osVersion: String
    let deviceModel: String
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
}

nonisolated struct AnalyticsIngestResponse: Codable, Sendable {
    struct AcceptedCounts: Codable, Sendable {
        let uiEvents: Int
        let listeningSessions: Int
        let diagnosticLogs: Int
    }

    let status: String
    let batchID: String?
    let accepted: AcceptedCounts?
}
