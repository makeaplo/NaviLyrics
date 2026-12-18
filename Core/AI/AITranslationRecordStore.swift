import CryptoKit
import Foundation

nonisolated struct AITranslationRecord: Codable, Identifiable, Hashable, Sendable {
    let songID: String
    let title: String
    let artist: String
    let album: String
    let translatedLineCount: Int
    let translatedAt: Date
    let model: String?

    var id: String { songID }
}

/// Tracks songs translated into Chinese by DeepSeek as well as songs verified to
/// not need AI translation (e.g. Chinese lyrics or existing bilingual lyrics),
/// powering the Personal Center AI Record browser and resumable 4-layer batch runs.
nonisolated final class AITranslationRecordStore: @unchecked Sendable {
    static let shared = AITranslationRecordStore()

    private struct AccountPayload: Codable {
        var records: [String: AITranslationRecord] = [:]
        var skippedSongIDs: Set<String> = []
    }

    private let rootDirectory: URL
    private let lock = NSLock()

    var storageRootDirectory: URL { rootDirectory }

    nonisolated struct VaultSnapshot: Codable, Equatable, Sendable {
        let records: [AITranslationRecord]
        let skippedSongIDs: [String]
    }

    init(rootDirectory: URL? = nil) {
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            self.rootDirectory = PersistentStoragePaths.durableDirectory(
                subpath: "AITranslations",
                legacyCachesSubpath: "AITranslations",
                excludeFromBackup: false
            )
        }
    }

    func recordTranslation(
        accountKey: String,
        songID: String,
        title: String,
        artist: String,
        album: String,
        lineCount: Int,
        model: String? = nil,
        at date: Date = Date()
    ) {
        guard !accountKey.isEmpty, !songID.isEmpty else { return }
        lock.withLock {
            var payload = loadPayloadLocked(accountKey: accountKey)
            payload.skippedSongIDs.remove(songID)
            payload.records[songID] = AITranslationRecord(
                songID: songID,
                title: title,
                artist: artist,
                album: album,
                translatedLineCount: max(lineCount, 1),
                translatedAt: date,
                model: model
            )
            savePayloadLocked(payload, accountKey: accountKey)
        }
    }

    func markSkipped(accountKey: String, songID: String) {
        guard !accountKey.isEmpty, !songID.isEmpty else { return }
        lock.withLock {
            var payload = loadPayloadLocked(accountKey: accountKey)
            guard payload.records[songID] == nil else { return }
            if payload.skippedSongIDs.insert(songID).inserted {
                savePayloadLocked(payload, accountKey: accountKey)
            }
        }
    }

    func isTranslated(accountKey: String, songID: String) -> Bool {
        guard !accountKey.isEmpty, !songID.isEmpty else { return false }
        return lock.withLock {
            loadPayloadLocked(accountKey: accountKey).records[songID] != nil
        }
    }

    func isSkipped(accountKey: String, songID: String) -> Bool {
        guard !accountKey.isEmpty, !songID.isEmpty else { return false }
        return lock.withLock {
            loadPayloadLocked(accountKey: accountKey).skippedSongIDs.contains(songID)
        }
    }

    func translatedRecords(accountKey: String) -> [AITranslationRecord] {
        guard !accountKey.isEmpty else { return [] }
        return lock.withLock {
            loadPayloadLocked(accountKey: accountKey).records.values.sorted { lhs, rhs in
                if lhs.translatedAt != rhs.translatedAt {
                    return lhs.translatedAt > rhs.translatedAt
                }
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
        }
    }

    func translatedCount(accountKey: String) -> Int {
        guard !accountKey.isEmpty else { return 0 }
        return lock.withLock {
            loadPayloadLocked(accountKey: accountKey).records.count
        }
    }

    func skippedCount(accountKey: String) -> Int {
        guard !accountKey.isEmpty else { return 0 }
        return lock.withLock {
            loadPayloadLocked(accountKey: accountKey).skippedSongIDs.count
        }
    }

    func translatedSongIDs(accountKey: String) -> Set<String> {
        guard !accountKey.isEmpty else { return [] }
        return lock.withLock {
            Set(loadPayloadLocked(accountKey: accountKey).records.keys)
        }
    }

    func skippedSongIDs(accountKey: String) -> Set<String> {
        guard !accountKey.isEmpty else { return [] }
        return lock.withLock {
            loadPayloadLocked(accountKey: accountKey).skippedSongIDs
        }
    }

    func removeRecord(accountKey: String, songID: String) {
        guard !accountKey.isEmpty, !songID.isEmpty else { return }
        lock.withLock {
            var payload = loadPayloadLocked(accountKey: accountKey)
            let removedRecord = payload.records.removeValue(forKey: songID) != nil
            let removedSkip = payload.skippedSongIDs.remove(songID) != nil
            if removedRecord || removedSkip {
                savePayloadLocked(payload, accountKey: accountKey)
            }
        }
    }

    func clearSkipped(accountKey: String) {
        guard !accountKey.isEmpty else { return }
        lock.withLock {
            var payload = loadPayloadLocked(accountKey: accountKey)
            guard !payload.skippedSongIDs.isEmpty else { return }
            payload.skippedSongIDs.removeAll()
            savePayloadLocked(payload, accountKey: accountKey)
        }
    }

    func clearAccount(accountKey: String) {
        guard !accountKey.isEmpty else { return }
        lock.withLock {
            try? FileManager.default.removeItem(at: fileURL(accountKey: accountKey))
        }
    }

    /// Merges translation records & skipped IDs from an alternate route account key
    /// into the canonical primary account key.
    func mergeAccount(from sourceAccountKey: String, into destinationAccountKey: String) {
        guard !sourceAccountKey.isEmpty,
              !destinationAccountKey.isEmpty,
              sourceAccountKey != destinationAccountKey else {
            return
        }
        lock.withLock {
            let sourceURL = fileURL(accountKey: sourceAccountKey)
            guard FileManager.default.fileExists(atPath: sourceURL.path) else { return }
            let sourcePayload = loadPayloadLocked(accountKey: sourceAccountKey)
            var destPayload = loadPayloadLocked(accountKey: destinationAccountKey)

            for (songID, record) in sourcePayload.records {
                if let existing = destPayload.records[songID] {
                    if record.translatedAt > existing.translatedAt {
                        destPayload.records[songID] = record
                    }
                } else {
                    destPayload.records[songID] = record
                }
            }
            for skippedID in sourcePayload.skippedSongIDs where destPayload.records[skippedID] == nil {
                destPayload.skippedSongIDs.insert(skippedID)
            }
            savePayloadLocked(destPayload, accountKey: destinationAccountKey)
            try? FileManager.default.removeItem(at: sourceURL)
        }
    }

    func exportVaultSnapshot(accountKey: String) -> VaultSnapshot {
        guard !accountKey.isEmpty else {
            return VaultSnapshot(records: [], skippedSongIDs: [])
        }
        return lock.withLock {
            let payload = loadPayloadLocked(accountKey: accountKey)
            return VaultSnapshot(
                records: Array(payload.records.values),
                skippedSongIDs: Array(payload.skippedSongIDs).sorted()
            )
        }
    }

    @discardableResult
    func importVaultSnapshot(_ snapshot: VaultSnapshot, accountKey: String) -> Int {
        guard !accountKey.isEmpty else { return 0 }
        return lock.withLock {
            var payload = loadPayloadLocked(accountKey: accountKey)
            var changed = 0
            for record in snapshot.records {
                guard !record.songID.isEmpty else { continue }
                if let existing = payload.records[record.songID] {
                    if record.translatedAt > existing.translatedAt {
                        payload.records[record.songID] = record
                        payload.skippedSongIDs.remove(record.songID)
                        changed += 1
                    }
                } else {
                    payload.records[record.songID] = record
                    payload.skippedSongIDs.remove(record.songID)
                    changed += 1
                }
            }
            for skippedID in snapshot.skippedSongIDs where !skippedID.isEmpty && payload.records[skippedID] == nil {
                if payload.skippedSongIDs.insert(skippedID).inserted {
                    changed += 1
                }
            }
            if changed > 0 {
                savePayloadLocked(payload, accountKey: accountKey)
            }
            return changed
        }
    }

    private func loadPayloadLocked(accountKey: String) -> AccountPayload {
        let url = fileURL(accountKey: accountKey)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(AccountPayload.self, from: data) else {
            return AccountPayload()
        }
        return decoded
    }

    private func savePayloadLocked(_ payload: AccountPayload, accountKey: String) {
        let url = fileURL(accountKey: accountKey)
        do {
            try FileManager.default.createDirectory(
                at: rootDirectory,
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(payload)
            try data.write(to: url, options: .atomic)
        } catch {
            // Best-effort persistence.
        }
    }

    private func fileURL(accountKey: String) -> URL {
        rootDirectory.appendingPathComponent("\(Self.sha256Hex(accountKey)).json")
    }

    private static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
