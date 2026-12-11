import CryptoKit
import Foundation
import Observation

/// A single queued scrobble waiting to be uploaded to Navidrome (`rest/scrobble.view`).
nonisolated struct PendingScrobbleEntry: Codable, Sendable, Equatable, Identifiable {
    let id: UUID
    let songID: String
    let playedAtMilliseconds: Int64
}

/// Manages optional (default-ON) OpenSubsonic `scrobble.view` synchronization with
/// deduplication and persistent offline retry queue, kept strictly decoupled from
/// local recommendation scoring.
@MainActor
@Observable
final class ScrobbleSyncStore {
    typealias ScrobbleSender = @Sendable (String, Int64?, Bool) async throws -> Void

    private static let duplicateWindowSeconds: TimeInterval = 15
    private static let maximumQueuedEntries = 200

    private(set) var pendingCount = 0
    private(set) var lastSyncError: String?

    @ObservationIgnored private let rootDirectory: URL
    @ObservationIgnored private var activeAccountKey = ""
    @ObservationIgnored private var pendingQueue: [PendingScrobbleEntry] = []
    @ObservationIgnored private var recentSubmissions: [String: Date] = [:]
    @ObservationIgnored private var isFlushing = false

    init(rootDirectory: URL? = nil) {
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            let appSupport = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? FileManager.default.temporaryDirectory
            self.rootDirectory = appSupport
                .appendingPathComponent("NaviLyrics", isDirectory: true)
                .appendingPathComponent("ScrobbleQueue", isDirectory: true)
        }
    }

    func activate(accountKey: String) {
        activeAccountKey = accountKey
        pendingQueue = loadQueue(for: accountKey)
        pendingCount = pendingQueue.count
        lastSyncError = nil
    }

    func deactivate() {
        activeAccountKey = ""
        pendingQueue = []
        pendingCount = 0
        recentSubmissions = [:]
        lastSyncError = nil
    }

    func reportNowPlaying(
        songID: String,
        using client: SubsonicClient,
        enabled: Bool
    ) {
        guard enabled, !client.isDemoMode, !songID.isEmpty else { return }
        Task {
            try? await client.scrobble(
                songID: songID,
                timeMilliseconds: nil,
                submission: false
            )
        }
    }

    func submitPlay(
        songID: String,
        playedAt: Date = Date(),
        accountKey: String,
        enabled: Bool,
        sender: @escaping ScrobbleSender
    ) async {
        guard enabled, !accountKey.isEmpty, !songID.isEmpty else { return }
        if activeAccountKey != accountKey {
            activate(accountKey: accountKey)
        }
        if let previous = recentSubmissions[songID],
           abs(playedAt.timeIntervalSince(previous)) < Self.duplicateWindowSeconds {
            return
        }
        recentSubmissions[songID] = playedAt

        let timestampMS = Int64((playedAt.timeIntervalSince1970 * 1_000).rounded())
        let entry = PendingScrobbleEntry(
            id: UUID(),
            songID: songID,
            playedAtMilliseconds: timestampMS
        )

        do {
            try await sender(entry.songID, entry.playedAtMilliseconds, true)
            lastSyncError = nil
            if !pendingQueue.isEmpty {
                await flushPending(accountKey: accountKey, enabled: enabled, sender: sender)
            }
        } catch is CancellationError {
            return
        } catch {
            enqueue(entry, accountKey: accountKey)
            lastSyncError = error.localizedDescription
        }
    }

    func submitPlay(
        songID: String,
        playedAt: Date = Date(),
        accountKey: String,
        using client: SubsonicClient,
        enabled: Bool
    ) async {
        guard !client.isDemoMode else { return }
        await submitPlay(
            songID: songID,
            playedAt: playedAt,
            accountKey: accountKey,
            enabled: enabled
        ) { id, timeMS, submission in
            try await client.scrobble(
                songID: id,
                timeMilliseconds: timeMS,
                submission: submission
            )
        }
    }

    func flushPending(
        accountKey: String,
        enabled: Bool,
        sender: @escaping ScrobbleSender
    ) async {
        guard enabled, !accountKey.isEmpty, !isFlushing else { return }
        if activeAccountKey != accountKey {
            activate(accountKey: accountKey)
        }
        guard !pendingQueue.isEmpty else { return }

        isFlushing = true
        defer { isFlushing = false }

        while let next = pendingQueue.first {
            do {
                try await sender(next.songID, next.playedAtMilliseconds, true)
                guard activeAccountKey == accountKey else { return }
                pendingQueue.removeFirst()
                persistQueue(pendingQueue, for: accountKey)
                pendingCount = pendingQueue.count
                lastSyncError = nil
            } catch is CancellationError {
                return
            } catch {
                lastSyncError = error.localizedDescription
                break
            }
        }
    }

    func flushPending(
        accountKey: String,
        using client: SubsonicClient,
        enabled: Bool
    ) async {
        guard !client.isDemoMode else { return }
        await flushPending(accountKey: accountKey, enabled: enabled) { id, timeMS, submission in
            try await client.scrobble(
                songID: id,
                timeMilliseconds: timeMS,
                submission: submission
            )
        }
    }

    func clearPending(for accountKey: String) {
        if activeAccountKey == accountKey {
            pendingQueue = []
            pendingCount = 0
            lastSyncError = nil
        }
        let url = fileURL(for: accountKey)
        try? FileManager.default.removeItem(at: url)
    }

    private func enqueue(_ entry: PendingScrobbleEntry, accountKey: String) {
        guard !pendingQueue.contains(where: {
            $0.songID == entry.songID
                && abs($0.playedAtMilliseconds - entry.playedAtMilliseconds) < Int64(Self.duplicateWindowSeconds * 1_000)
        }) else {
            return
        }
        pendingQueue.append(entry)
        if pendingQueue.count > Self.maximumQueuedEntries {
            pendingQueue.removeFirst(pendingQueue.count - Self.maximumQueuedEntries)
        }
        persistQueue(pendingQueue, for: accountKey)
        pendingCount = pendingQueue.count
    }

    private func loadQueue(for accountKey: String) -> [PendingScrobbleEntry] {
        guard !accountKey.isEmpty else { return [] }
        let url = fileURL(for: accountKey)
        guard let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([PendingScrobbleEntry].self, from: data) else {
            return []
        }
        return entries
    }

    private func persistQueue(_ entries: [PendingScrobbleEntry], for accountKey: String) {
        guard !accountKey.isEmpty else { return }
        let url = fileURL(for: accountKey)
        if entries.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: rootDirectory,
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(entries)
            try data.write(to: url, options: .atomic)
        } catch {
            // Best-effort persistence.
        }
    }

    private func fileURL(for accountKey: String) -> URL {
        let digest = SHA256.hash(data: Data(accountKey.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return rootDirectory.appendingPathComponent("\(digest).json")
    }
}
