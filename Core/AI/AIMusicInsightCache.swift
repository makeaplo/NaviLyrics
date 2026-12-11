import CryptoKit
import Foundation

/// Persists AI-generated objective/subjective music notes per library account on disk
/// so revisiting an album, playlist, or song displays immediately with zero repeated API calls.
nonisolated final class AIMusicInsightCache: Sendable {
    static let shared = AIMusicInsightCache()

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
                .appendingPathComponent("AIInsights", isDirectory: true)
        }
    }

    func load(
        accountKey: String,
        legacyAccountKey: String? = nil,
        targetKey: String
    ) -> AIMusicInsight? {
        let url = fileURL(accountKey: accountKey, targetKey: targetKey)
        if let data = try? Data(contentsOf: url),
           let insight = try? JSONDecoder().decode(AIMusicInsight.self, from: data) {
            return insight
        }
        guard let legacyAccountKey,
              legacyAccountKey != accountKey else {
            return nil
        }
        let legacyURL = fileURL(accountKey: legacyAccountKey, targetKey: targetKey)
        guard let data = try? Data(contentsOf: legacyURL),
              let insight = try? JSONDecoder().decode(AIMusicInsight.self, from: data) else {
            return nil
        }
        // Migrate pre-upgrade cache entry once to the canonical account directory.
        save(insight, accountKey: accountKey, targetKey: targetKey)
        try? FileManager.default.removeItem(at: legacyURL)
        return insight
    }

    func save(_ insight: AIMusicInsight, accountKey: String, targetKey: String) {
        let directory = accountDirectory(for: accountKey)
        let destination = fileURL(accountKey: accountKey, targetKey: targetKey)
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(insight)
            try data.write(to: destination, options: .atomic)
        } catch {
            // Best-effort disk caching.
        }
    }

    func clearAccount(accountKey: String) {
        try? FileManager.default.removeItem(at: accountDirectory(for: accountKey))
    }

    func cachedCount(accountKey: String) -> Int {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: accountDirectory(for: accountKey),
            includingPropertiesForKeys: nil
        ) else {
            return 0
        }
        return items.filter { $0.pathExtension == "json" }.count
    }

    private func accountDirectory(for accountKey: String) -> URL {
        rootDirectory.appendingPathComponent(Self.sha256Hex(accountKey), isDirectory: true)
    }

    private func fileURL(accountKey: String, targetKey: String) -> URL {
        accountDirectory(for: accountKey)
            .appendingPathComponent("\(Self.sha256Hex(targetKey)).json")
    }

    private static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
