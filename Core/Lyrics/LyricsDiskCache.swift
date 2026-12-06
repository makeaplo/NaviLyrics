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

    init(rootDirectory: URL? = nil) {
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            let caches = FileManager.default.urls(
                for: .cachesDirectory,
                in: .userDomainMask
            ).first ?? FileManager.default.temporaryDirectory
            self.rootDirectory = caches
                .appendingPathComponent("NaviLyrics", isDirectory: true)
                .appendingPathComponent("Lyrics", isDirectory: true)
        }
    }

    func load(accountKey: String, songID: String) -> CachedLyricsRecord? {
        let url = fileURL(accountKey: accountKey, songID: songID)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CachedLyricsRecord.self, from: data)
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
