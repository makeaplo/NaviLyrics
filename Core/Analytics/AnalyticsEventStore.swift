import Foundation
import Observation

/// On-device privacy-first store for UI interaction telemetry and detailed
/// listening session ledger records. Persists inside `Application Support/NaviLyrics/Analytics`
/// so pending records survive restarts until uploaded to the user's own NAS (or pruned by cap).
@MainActor
@Observable
final class AnalyticsEventStore {
    static let shared = AnalyticsEventStore()

    private struct DiskSnapshot: Codable {
        var uiEvents: [UIInteractionEvent]
        var listeningSessions: [ListeningSessionRecord]
        var shadowEvaluations: [ShadowEvaluationRecord]?
        var lastUploadedDiagnosticTimestamp: Date?
    }

    private(set) var pendingUIEvents: [UIInteractionEvent] = []
    private(set) var pendingListeningSessions: [ListeningSessionRecord] = []
    private(set) var pendingShadowEvaluations: [ShadowEvaluationRecord] = []
    /// Permanent rolling local archive (up to 365 days / 4,000 sessions) that is NEVER
    /// cleared on NAS upload, powering Weekly/Monthly Recaps & time-of-day recommendations.
    private(set) var archivedListeningSessions: [ListeningSessionRecord] = []
    private(set) var totalRecordedSessionsCount: Int = 0
    private(set) var lastUploadedDiagnosticTimestamp: Date?

    private let maxPendingUIEvents = 600
    private let maxPendingSessions = 400
    private let maxPendingShadowEvaluations = 80
    private let maxArchivedSessions = 4_000
    let storageRootDirectory: URL
    private let storageURL: URL
    private let archiveURL: URL
    private let defaults: UserDefaults
    private var saveTask: Task<Void, Never>?

    var pendingEventCount: Int {
        pendingUIEvents.count + pendingListeningSessions.count + pendingShadowEvaluations.count
    }

    var anonymousDeviceID: String {
        let key = "analytics.anonymousDeviceID"
        if let existing = defaults.string(forKey: key), !existing.isEmpty {
            return existing
        }
        let created = UUID().uuidString
        defaults.set(created, forKey: key)
        return created
    }

    init(
        storageDirectory: URL? = nil,
        defaults: UserDefaults = .standard
    ) {
        self.defaults = defaults
        let baseDir: URL
        if let storageDirectory {
            baseDir = storageDirectory
        } else {
            baseDir = PersistentStoragePaths.durableDirectory(
                subpath: "Analytics",
                excludeFromBackup: false
            )
        }
        self.storageRootDirectory = baseDir
        self.storageURL = baseDir.appendingPathComponent("pending_queue.json")
        self.archiveURL = baseDir.appendingPathComponent("ledger_archive.json")
        self.totalRecordedSessionsCount = defaults.integer(forKey: "analytics.totalSessionsCount")
        loadFromDisk()
    }

    func trackUI(
        _ name: String,
        screen: String,
        properties: [String: String] = [:]
    ) {
        let event = UIInteractionEvent(
            name: name,
            screen: screen,
            properties: properties
        )
        pendingUIEvents.append(event)
        if pendingUIEvents.count > maxPendingUIEvents {
            pendingUIEvents.removeFirst(pendingUIEvents.count - maxPendingUIEvents)
        }
        schedulePersist()
    }

    func recordListeningSession(_ record: ListeningSessionRecord) {
        pendingListeningSessions.append(record)
        if pendingListeningSessions.count > maxPendingSessions {
            pendingListeningSessions.removeFirst(pendingListeningSessions.count - maxPendingSessions)
        }
        archivedListeningSessions.append(record)
        if archivedListeningSessions.count > maxArchivedSessions {
            archivedListeningSessions.removeFirst(archivedListeningSessions.count - maxArchivedSessions)
        }
        totalRecordedSessionsCount += 1
        defaults.set(totalRecordedSessionsCount, forKey: "analytics.totalSessionsCount")
        schedulePersist()
    }

    func recordShadowEvaluation(_ record: ShadowEvaluationRecord) {
        pendingShadowEvaluations.append(record)
        if pendingShadowEvaluations.count > maxPendingShadowEvaluations {
            pendingShadowEvaluations.removeFirst(pendingShadowEvaluations.count - maxPendingShadowEvaluations)
        }
        schedulePersist()
    }

    func makeUploadBatch(
        trigger: String,
        includeAllDiagnostics: Bool = false,
        diagnosticsLog: PlaybackDiagnosticsLog = .shared
    ) -> AnalyticsUploadBatch {
        let allDiag = diagnosticsLog.recentEntries(limit: includeAllDiagnostics ? 250 : 120)
        let diagToSend: [PlaybackDiagnosticsLog.Entry]
        if includeAllDiagnostics {
            diagToSend = allDiag
        } else {
            // Routine background batches skip noisy 5s Sync:heartbeat ticks (saved ~80% bandwidth/storage)
            // while preserving all actionable playback, lyrics, crossfade, cache, and error diagnostics.
            let actionable = allDiag.filter { !($0.category == "Sync" && $0.event == "heartbeat") }
            if let cutoff = lastUploadedDiagnosticTimestamp {
                diagToSend = actionable.filter { $0.timestamp > cutoff }
            } else {
                diagToSend = actionable
            }
        }

        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.5.0"
        let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "5"
        let device = AnalyticsDeviceInfo(
            deviceID: anonymousDeviceID,
            appVersion: appVersion,
            buildNumber: buildNumber,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            deviceModel: "iPhone"
        )
        return AnalyticsUploadBatch(
            schemaVersion: 1,
            batchID: UUID().uuidString,
            sentAt: Date(),
            device: device,
            uiEvents: pendingUIEvents,
            listeningSessions: pendingListeningSessions,
            diagnosticLogs: diagToSend,
            trigger: trigger,
            shadowEvaluations: pendingShadowEvaluations.isEmpty ? nil : pendingShadowEvaluations
        )
    }

    func markUploaded(batch: AnalyticsUploadBatch) {
        let sentUIIDs = Set(batch.uiEvents.map(\.id))
        let sentSessionIDs = Set(batch.listeningSessions.map(\.id))
        let sentShadowIDs = Set((batch.shadowEvaluations ?? []).map(\.id))
        if !sentUIIDs.isEmpty {
            pendingUIEvents.removeAll { sentUIIDs.contains($0.id) }
        }
        if !sentSessionIDs.isEmpty {
            pendingListeningSessions.removeAll { sentSessionIDs.contains($0.id) }
        }
        if !sentShadowIDs.isEmpty {
            pendingShadowEvaluations.removeAll { sentShadowIDs.contains($0.id) }
        }
        if let newestDiag = batch.diagnosticLogs.map(\.timestamp).max() {
            if let existing = lastUploadedDiagnosticTimestamp {
                lastUploadedDiagnosticTimestamp = max(existing, newestDiag)
            } else {
                lastUploadedDiagnosticTimestamp = newestDiag
            }
        }
        persistNow()
    }

    func clearPending() {
        pendingUIEvents.removeAll()
        pendingListeningSessions.removeAll()
        pendingShadowEvaluations.removeAll()
        lastUploadedDiagnosticTimestamp = nil
        persistNow()
    }

    /// Idempotently merges restored listening session records into the local archive
    /// (deduplicating by `id`, sorted chronologically, capped at `maxArchivedSessions`).
    @discardableResult
    func importArchivedSessions(_ incoming: [ListeningSessionRecord]) -> Int {
        guard !incoming.isEmpty else { return 0 }
        var byID = Dictionary(uniqueKeysWithValues: archivedListeningSessions.map { ($0.id, $0) })
        var added = 0
        for record in incoming where byID[record.id] == nil {
            byID[record.id] = record
            added += 1
        }
        guard added > 0 else { return 0 }
        var merged = Array(byID.values).sorted { $0.startedAt < $1.startedAt }
        if merged.count > maxArchivedSessions {
            merged = Array(merged.suffix(maxArchivedSessions))
        }
        archivedListeningSessions = merged
        totalRecordedSessionsCount = max(totalRecordedSessionsCount, merged.count)
        defaults.set(totalRecordedSessionsCount, forKey: "analytics.totalSessionsCount")
        persistNow()
        return added
    }

    // MARK: - Persistence

    private func schedulePersist() {
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.persistNow()
        }
    }

    func persistNow() {
        saveTask?.cancel()
        saveTask = nil
        let snapshot = DiskSnapshot(
            uiEvents: pendingUIEvents,
            listeningSessions: pendingListeningSessions,
            shadowEvaluations: pendingShadowEvaluations.isEmpty ? nil : pendingShadowEvaluations,
            lastUploadedDiagnosticTimestamp: lastUploadedDiagnosticTimestamp
        )
        let encoder = Self.makeEncoder()
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? encoder.encode(snapshot) {
            try? data.write(to: storageURL, options: .atomic)
        }
        if let archiveData = try? encoder.encode(archivedListeningSessions) {
            try? archiveData.write(to: archiveURL, options: .atomic)
        }
    }

    private func loadFromDisk() {
        let decoder = Self.makeDecoder()
        if let data = try? Data(contentsOf: storageURL),
           let snapshot = try? decoder.decode(DiskSnapshot.self, from: data) {
            pendingUIEvents = snapshot.uiEvents
            pendingListeningSessions = snapshot.listeningSessions
            pendingShadowEvaluations = snapshot.shadowEvaluations ?? []
            lastUploadedDiagnosticTimestamp = snapshot.lastUploadedDiagnosticTimestamp
        }
        if let archiveData = try? Data(contentsOf: archiveURL),
           let archived = try? decoder.decode([ListeningSessionRecord].self, from: archiveData) {
            archivedListeningSessions = archived
        } else if !pendingListeningSessions.isEmpty {
            archivedListeningSessions = pendingListeningSessions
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
