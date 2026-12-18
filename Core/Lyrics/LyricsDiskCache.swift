import CryptoKit
import Foundation

/// Persisted on-device lyrics entry supporting both Navidrome structured tracks
/// (preserving word-level timing and translation tracks losslessly) and raw `.lrc` text.
nonisolated struct CachedLyricsRecord: Codable, Sendable {
    let songID: String
    let origin: LyricsOrigin
    let rawLRC: String
    let structuredTracks: [SubsonicStructuredLyrics]?
    let savedAt: Date
}

/// Account-isolated persistent on-device lyrics cache stored under `Caches/NaviLyrics/Lyrics`.
/// Allows instant offline/local loading on repeat plays and retains LRCLIB matches locally.
nonisolated final class LyricsDiskCache: Sendable {
    static let shared = LyricsDiskCache()

    private let rootDirectory: URL

    var storageRootDirectory: URL { rootDirectory }

    init(rootDirectory: URL? = nil) {
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            self.rootDirectory = PersistentStoragePaths.durableDirectory(
                subpath: "Lyrics",
                legacyCachesSubpath: "Lyrics",
                excludeFromBackup: false
            )
        }
    }

    func load(
        accountKey: String,
        legacyAccountKey: String? = nil,
        songID: String
    ) -> CachedLyricsRecord? {
        let url = fileURL(accountKey: accountKey, songID: songID)
        if let data = try? Data(contentsOf: url),
           let record = try? JSONDecoder().decode(CachedLyricsRecord.self, from: data) {
            return record
        }
        guard let legacyAccountKey,
              legacyAccountKey != accountKey else {
            return nil
        }
        let legacyURL = fileURL(accountKey: legacyAccountKey, songID: songID)
        guard let data = try? Data(contentsOf: legacyURL),
              let record = try? JSONDecoder().decode(CachedLyricsRecord.self, from: data) else {
            return nil
        }
        // Migrate pre-upgrade cache entry once to the canonical account directory.
        save(record, accountKey: accountKey)
        try? FileManager.default.removeItem(at: legacyURL)
        return record
    }

    func save(_ record: CachedLyricsRecord, accountKey: String) {
        let directory = accountDirectory(for: accountKey)
        let destination = fileURL(accountKey: accountKey, songID: record.songID)
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(record)
            try data.write(to: destination, options: .atomic)
        } catch {
            // Disk caching is best-effort and must never interrupt playback or lyrics display.
        }
    }

    func remove(accountKey: String, songID: String) {
        let url = fileURL(accountKey: accountKey, songID: songID)
        try? FileManager.default.removeItem(at: url)
    }

    func clearAccount(accountKey: String) {
        let directory = accountDirectory(for: accountKey)
        try? FileManager.default.removeItem(at: directory)
    }

    func mergeAccount(from sourceAccountKey: String, into destinationAccountKey: String) {
        guard !sourceAccountKey.isEmpty,
              !destinationAccountKey.isEmpty,
              sourceAccountKey != destinationAccountKey else {
            return
        }
        PersistentStoragePaths.migrateDirectoryContents(
            from: accountDirectory(for: sourceAccountKey),
            to: accountDirectory(for: destinationAccountKey),
            excludeFromBackup: false
        )
    }

    /// Exports cached lyrics records for the specified `songIDs` (e.g. songs with
    /// DeepSeek AI translations) so paid translations can be backed up and restored.
    func exportRecords(accountKey: String, songIDs: Set<String>) -> [CachedLyricsRecord] {
        guard !accountKey.isEmpty, !songIDs.isEmpty else { return [] }
        var result: [CachedLyricsRecord] = []
        result.reserveCapacity(songIDs.count)
        for songID in songIDs {
            if let record = load(accountKey: accountKey, songID: songID) {
                result.append(record)
            }
        }
        return result
    }

    /// Non-destructively merges restored cached lyrics records, keeping newer records on collision.
    @discardableResult
    func importRecords(_ records: [CachedLyricsRecord], accountKey: String) -> Int {
        guard !accountKey.isEmpty, !records.isEmpty else { return 0 }
        var changed = 0
        for record in records where !record.songID.isEmpty {
            if let existing = load(accountKey: accountKey, songID: record.songID),
               existing.savedAt >= record.savedAt {
                continue
            }
            save(record, accountKey: accountKey)
            changed += 1
        }
        return changed
    }

    func clearAll() {
        try? FileManager.default.removeItem(at: rootDirectory)
    }

    func cachedCount(accountKey: String) -> Int {
        let directory = accountDirectory(for: accountKey)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) else {
            return 0
        }
        return items.filter { $0.pathExtension == "json" }.count
    }

    private func accountDirectory(for accountKey: String) -> URL {
        rootDirectory.appendingPathComponent(Self.sha256Hex(accountKey), isDirectory: true)
    }

    private func fileURL(accountKey: String, songID: String) -> URL {
        accountDirectory(for: accountKey)
            .appendingPathComponent("\(Self.sha256Hex(songID)).json")
    }

    private static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
