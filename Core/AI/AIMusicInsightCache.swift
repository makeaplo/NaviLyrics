import CryptoKit
import Foundation

nonisolated struct AIMusicInsightRecord: Codable, Identifiable, Hashable, Sendable {
    let targetKey: String
    let kind: AIMusicInsightKind
    let title: String
    let subtitle: String
    let generatedAt: Date
    let model: String?

    var id: String { targetKey }
}

/// Persists AI-generated objective/subjective music notes per library account on disk
/// alongside a lightweight browseable metadata index so revisiting an album, playlist,
/// artist, or song displays immediately and users can inspect/manage all generated items.
nonisolated final class AIMusicInsightCache: @unchecked Sendable {
    static let shared = AIMusicInsightCache()

    private static let indexFilename = "index.json"
    private let rootDirectory: URL
    private let lock = NSLock()

    var storageRootDirectory: URL { rootDirectory }

    nonisolated struct VaultEntry: Codable, Equatable, Sendable {
        let record: AIMusicInsightRecord
        let insight: AIMusicInsight
    }

    init(rootDirectory: URL? = nil) {
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            self.rootDirectory = PersistentStoragePaths.durableDirectory(
                subpath: "AIInsights",
                legacyCachesSubpath: "AIInsights",
                excludeFromBackup: false
            )
        }
    }

    func hasCached(
        accountKey: String,
        legacyAccountKey: String? = nil,
        targetKey: String
    ) -> Bool {
        guard !accountKey.isEmpty else { return false }
        let url = fileURL(accountKey: accountKey, targetKey: targetKey)
        if FileManager.default.fileExists(atPath: url.path) {
            return true
        }
        if let legacyAccountKey, legacyAccountKey != accountKey {
            let legacyURL = fileURL(accountKey: legacyAccountKey, targetKey: targetKey)
            return FileManager.default.fileExists(atPath: legacyURL.path)
        }
        return false
    }

    func load(
        accountKey: String,
        legacyAccountKey: String? = nil,
        targetKey: String
    ) -> AIMusicInsight? {
        guard !accountKey.isEmpty else { return nil }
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

    /// Saves an insight and updates the browseable metadata index with full target info.
    func save(
        _ insight: AIMusicInsight,
        for target: AIMusicInsightTarget,
        accountKey: String,
        model: String? = nil
    ) {
        save(
            insight,
            accountKey: accountKey,
            targetKey: target.cacheKey,
            kind: target.kind,
            title: target.displayTitle,
            subtitle: target.displaySubtitle,
            model: model
        )
    }

    func save(
        _ insight: AIMusicInsight,
        accountKey: String,
        targetKey: String,
        kind: AIMusicInsightKind? = nil,
        title: String? = nil,
        subtitle: String? = nil,
        model: String? = nil
    ) {
        guard !accountKey.isEmpty else { return }
        lock.withLock {
            let directory = accountDirectory(for: accountKey)
            let destination = fileURL(accountKey: accountKey, targetKey: targetKey)
            do {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true
                )
                let data = try JSONEncoder().encode(insight)
                try data.write(to: destination, options: .atomic)

                var index = readIndexLocked(accountKey: accountKey)
                let existing = index[targetKey]
                let resolvedKind = kind ?? existing?.kind ?? AIMusicInsightKind.infer(from: targetKey)
                let resolvedTitle: String = {
                    if let title, !title.isEmpty { return title }
                    if let existingTitle = existing?.title, !existingTitle.isEmpty { return existingTitle }
                    return targetKey
                }()
                let resolvedSubtitle = subtitle ?? existing?.subtitle ?? ""
                index[targetKey] = AIMusicInsightRecord(
                    targetKey: targetKey,
                    kind: resolvedKind,
                    title: resolvedTitle,
                    subtitle: resolvedSubtitle,
                    generatedAt: insight.generatedAt,
                    model: model ?? existing?.model
                )
                writeIndexLocked(index, accountKey: accountKey)
            } catch {
                // Best-effort disk caching.
            }
        }
    }

    /// Backfills index metadata when revisiting a pre-upgrade cached insight.
    func ensureIndexed(
        target: AIMusicInsightTarget,
        insight: AIMusicInsight,
        accountKey: String,
        model: String? = nil
    ) {
        guard !accountKey.isEmpty else { return }
        lock.withLock {
            var index = readIndexLocked(accountKey: accountKey)
            if let existing = index[target.cacheKey],
               existing.title == target.displayTitle,
               existing.subtitle == target.displaySubtitle {
                return
            }
            index[target.cacheKey] = AIMusicInsightRecord(
                targetKey: target.cacheKey,
                kind: target.kind,
                title: target.displayTitle,
                subtitle: target.displaySubtitle,
                generatedAt: insight.generatedAt,
                model: model ?? index[target.cacheKey]?.model
            )
            writeIndexLocked(index, accountKey: accountKey)
        }
    }

    func records(accountKey: String, kind: AIMusicInsightKind? = nil) -> [AIMusicInsightRecord] {
        guard !accountKey.isEmpty else { return [] }
        return lock.withLock {
            let index = readIndexLocked(accountKey: accountKey)
            return index.values
                .filter { record in
                    guard kind == nil || record.kind == kind else { return false }
                    return FileManager.default.fileExists(
                        atPath: fileURL(accountKey: accountKey, targetKey: record.targetKey).path
                    )
                }
                .sorted { lhs, rhs in
                    if lhs.generatedAt != rhs.generatedAt {
                        return lhs.generatedAt > rhs.generatedAt
                    }
                    return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
                }
        }
    }

    func countsByKind(accountKey: String) -> [AIMusicInsightKind: Int] {
        guard !accountKey.isEmpty else { return [:] }
        return lock.withLock {
            let index = readIndexLocked(accountKey: accountKey)
            var counts: [AIMusicInsightKind: Int] = [:]
            for record in index.values {
                guard FileManager.default.fileExists(
                    atPath: fileURL(accountKey: accountKey, targetKey: record.targetKey).path
                ) else { continue }
                counts[record.kind, default: 0] += 1
            }
            return counts
        }
    }

    func remove(accountKey: String, targetKey: String) {
        guard !accountKey.isEmpty else { return }
        lock.withLock {
            try? FileManager.default.removeItem(
                at: fileURL(accountKey: accountKey, targetKey: targetKey)
            )
            var index = readIndexLocked(accountKey: accountKey)
            if index.removeValue(forKey: targetKey) != nil {
                writeIndexLocked(index, accountKey: accountKey)
            }
        }
    }

    func removeAll(accountKey: String, kind: AIMusicInsightKind) {
        guard !accountKey.isEmpty else { return }
        lock.withLock {
            var index = readIndexLocked(accountKey: accountKey)
            let targets = index.values.filter { $0.kind == kind }.map(\.targetKey)
            for key in targets {
                try? FileManager.default.removeItem(
                    at: fileURL(accountKey: accountKey, targetKey: key)
                )
                index.removeValue(forKey: key)
            }
            writeIndexLocked(index, accountKey: accountKey)
        }
    }

    func clearAccount(accountKey: String) {
        guard !accountKey.isEmpty else { return }
        lock.withLock {
            try? FileManager.default.removeItem(at: accountDirectory(for: accountKey))
        }
    }

    /// Merges any insights & metadata stored under an alternate route key (e.g. a
    /// secondary LAN URL) into the canonical primary account directory.
    func mergeAccount(from sourceAccountKey: String, into destinationAccountKey: String) {
        guard !sourceAccountKey.isEmpty,
              !destinationAccountKey.isEmpty,
              sourceAccountKey != destinationAccountKey else {
            return
        }
        lock.withLock {
            let sourceDir = accountDirectory(for: sourceAccountKey)
            guard FileManager.default.fileExists(atPath: sourceDir.path) else { return }

            let sourceIndex = readIndexLocked(accountKey: sourceAccountKey)
            var destinationIndex = readIndexLocked(accountKey: destinationAccountKey)
            let destDir = accountDirectory(for: destinationAccountKey)

            // Merge non-index insight JSON files first.
            if let items = try? FileManager.default.contentsOfDirectory(
                at: sourceDir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) {
                PersistentStoragePaths.prepareDurableDirectory(destDir)
                for item in items where item.lastPathComponent != Self.indexFilename {
                    let target = destDir.appendingPathComponent(item.lastPathComponent)
                    if !FileManager.default.fileExists(atPath: target.path) {
                        try? FileManager.default.moveItem(at: item, to: target)
                    } else {
                        let sDate = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                        let dDate = (try? target.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                        if sDate > dDate {
                            try? FileManager.default.removeItem(at: target)
                            try? FileManager.default.moveItem(at: item, to: target)
                        } else {
                            try? FileManager.default.removeItem(at: item)
                        }
                    }
                }
            }

            // Merge metadata index keeping newer timestamps.
            var indexChanged = false
            for (key, record) in sourceIndex {
                if let existing = destinationIndex[key] {
                    if record.generatedAt > existing.generatedAt {
                        destinationIndex[key] = record
                        indexChanged = true
                    }
                } else {
                    destinationIndex[key] = record
                    indexChanged = true
                }
            }
            if indexChanged {
                writeIndexLocked(destinationIndex, accountKey: destinationAccountKey)
            }
            try? FileManager.default.removeItem(at: sourceDir)
        }
    }

    /// Exports all indexed AI insights & metadata for the given account so they can be
    /// backed up to the user's self-hosted NAS vault.
    func exportVaultEntries(accountKey: String) -> [VaultEntry] {
        guard !accountKey.isEmpty else { return [] }
        return lock.withLock {
            let index = readIndexLocked(accountKey: accountKey)
            var result: [VaultEntry] = []
            result.reserveCapacity(index.count)
            for record in index.values {
                let url = fileURL(accountKey: accountKey, targetKey: record.targetKey)
                guard let data = try? Data(contentsOf: url),
                      let insight = try? JSONDecoder().decode(AIMusicInsight.self, from: data) else {
                    continue
                }
                result.append(VaultEntry(record: record, insight: insight))
            }
            return result
        }
    }

    /// Non-destructively merges restored vault entries into local storage, keeping
    /// the newer entry on collision. Returns how many items were added or updated.
    @discardableResult
    func importVaultEntries(_ entries: [VaultEntry], accountKey: String) -> Int {
        guard !accountKey.isEmpty, !entries.isEmpty else { return 0 }
        return lock.withLock {
            let directory = accountDirectory(for: accountKey)
            PersistentStoragePaths.prepareDurableDirectory(directory, excludeFromBackup: false)
            var index = readIndexLocked(accountKey: accountKey)
            var changed = 0

            for entry in entries {
                let targetKey = entry.record.targetKey
                guard !targetKey.isEmpty else { continue }
                let destination = fileURL(accountKey: accountKey, targetKey: targetKey)
                let existingRecord = index[targetKey]
                let fileExists = FileManager.default.fileExists(atPath: destination.path)
                if fileExists,
                   let existingRecord,
                   existingRecord.generatedAt >= entry.record.generatedAt {
                    continue
                }
                if let data = try? JSONEncoder().encode(entry.insight) {
                    do {
                        try data.write(to: destination, options: .atomic)
                        index[targetKey] = entry.record
                        changed += 1
                    } catch {
                        // Continue merging remaining entries even if one write fails.
                    }
                }
            }
            if changed > 0 {
                writeIndexLocked(index, accountKey: accountKey)
            }
            return changed
        }
    }

    func cachedCount(accountKey: String) -> Int {
        guard !accountKey.isEmpty else { return 0 }
        return lock.withLock {
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: accountDirectory(for: accountKey),
                includingPropertiesForKeys: nil
            ) else {
                return 0
            }
            return items.filter {
                $0.pathExtension == "json" && $0.lastPathComponent != Self.indexFilename
            }.count
        }
    }

    private func readIndexLocked(accountKey: String) -> [String: AIMusicInsightRecord] {
        let url = indexURL(accountKey: accountKey)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: AIMusicInsightRecord].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func writeIndexLocked(_ index: [String: AIMusicInsightRecord], accountKey: String) {
        let directory = accountDirectory(for: accountKey)
        let url = indexURL(accountKey: accountKey)
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(index)
            try data.write(to: url, options: .atomic)
        } catch {
            // Best-effort metadata index persistence.
        }
    }

    private func accountDirectory(for accountKey: String) -> URL {
        rootDirectory.appendingPathComponent(Self.sha256Hex(accountKey), isDirectory: true)
    }

    private func indexURL(accountKey: String) -> URL {
        accountDirectory(for: accountKey).appendingPathComponent(Self.indexFilename)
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
