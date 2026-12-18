import CryptoKit
import Foundation

/// Persisted user-selected lyrics override (e.g. a version manually chosen from LRCLIB).
/// Stored under `Application Support/NaviLyrics/UserLyrics` so clearing temporary caches
/// under `Caches/` never deletes user choices.
nonisolated struct UserLyricsOverrideRecord: Codable, Sendable {
    let songID: String
    let origin: LyricsOrigin
    let rawLRC: String
    let structuredTracks: [SubsonicStructuredLyrics]?
    let selectedTitle: String?
    let selectedAlbum: String?
    let savedAt: Date
}

/// Account-isolated user-authored lyrics selection store kept outside `Caches/`.
nonisolated final class UserLyricsOverrideStore: Sendable {
    static let shared = UserLyricsOverrideStore()

    private let rootDirectory: URL

    var storageRootDirectory: URL { rootDirectory }

    init(rootDirectory: URL? = nil) {
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            self.rootDirectory = PersistentStoragePaths.durableDirectory(
                subpath: "UserLyrics",
                excludeFromBackup: false
            )
        }
    }

    func load(accountKey: String, songID: String) -> UserLyricsOverrideRecord? {
        let url = fileURL(accountKey: accountKey, songID: songID)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(UserLyricsOverrideRecord.self, from: data)
    }

    func save(_ record: UserLyricsOverrideRecord, accountKey: String) {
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
            // Best-effort persistence; never interrupt playback or UI.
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

    func exportAll(accountKey: String) -> [UserLyricsOverrideRecord] {
        guard !accountKey.isEmpty else { return [] }
        let directory = accountDirectory(for: accountKey)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) else {
            return []
        }
        return items.compactMap { url -> UserLyricsOverrideRecord? in
            guard url.pathExtension == "json",
                  let data = try? Data(contentsOf: url) else {
                return nil
            }
            return try? JSONDecoder().decode(UserLyricsOverrideRecord.self, from: data)
        }
    }

    @discardableResult
    func importMerged(_ records: [UserLyricsOverrideRecord], accountKey: String) -> Int {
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

    func overrideCount(accountKey: String) -> Int {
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
