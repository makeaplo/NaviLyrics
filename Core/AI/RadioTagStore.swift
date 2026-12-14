import CryptoKit
import Foundation

nonisolated struct RadioTag: Codable, Sendable, Equatable {
    let mood: String
    let energy: String

    var isValid: Bool {
        ["calm", "bright", "melancholy", "intense", "dreamy", "neutral", "unknown"].contains(mood)
            && ["low", "medium", "high", "unknown"].contains(energy)
    }
}

/// Opportunistic enrichment only. No result from this task can change the current queue.
@MainActor
final class RadioTagStore {
    static let shared = RadioTagStore()
    private struct Entry: Codable {
        let title: String
        let artist: String
        let genre: String?
        let tag: RadioTag
        let date: Date

        func matches(_ song: SubsonicSong) -> Bool {
            title == song.title && artist == song.artist && genre == song.genre
        }
    }

    private let defaults: UserDefaults
    private var storageKey = ""
    private var entries: [String: Entry] = [:]
    private(set) var task: Task<Void, Never>?
    private var revision = 0
    private let quotaKey = "radio.analysis.attempts.v1"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func cancel() {
        revision &+= 1
        task?.cancel()
        task = nil
    }

    func activate(account: String, configuration: AIConfiguration?) {
        guard !account.isEmpty, let configuration else {
            cancel()
            storageKey = ""
            entries = [:]
            return
        }
        let identity = [account, configuration.baseURL, configuration.model].joined(separator: "\u{1f}")
        let key = "radio.tags.v1." + Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
        guard key != storageKey else { return }
        cancel()
        storageKey = key
        entries = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }

    func tags() -> [String: RadioTag] { entries.mapValues(\.tag) }

    var cachedTagCount: Int { entries.count }

    func dailyBatchesUsed(at now: Date = Date()) -> Int {
        (defaults.array(forKey: quotaKey) as? [Date] ?? [])
            .filter { now.timeIntervalSince($0) < 86_400 }
            .count
    }

    func clearCurrentAccount() {
        cancel()
        entries = [:]
        if !storageKey.isEmpty {
            defaults.removeObject(forKey: storageKey)
        }
    }

    func schedule(songs: [SubsonicSong], configuration: AIConfiguration,
                  service: DeepSeekCreativeService = DeepSeekCreativeService(),
                  now: Date = Date(), allowed: @escaping @MainActor () -> Bool) {
        guard task == nil, !storageKey.isEmpty, configuration.isUsable, allowed() else { return }
        let attempts = (defaults.array(forKey: quotaKey) as? [Date] ?? []).filter { now.timeIntervalSince($0) < 86_400 }
        guard attempts.count < 2, attempts.allSatisfy({ now.timeIntervalSince($0) >= 900 }) else { return }
        var batch: [SubsonicSong] = []
        var seen = Set<String>()
        for song in songs where !song.title.isEmpty && seen.insert(song.id).inserted {
            if let entry = entries[song.id], entry.matches(song), now.timeIntervalSince(entry.date) < 90 * 86_400 { continue }
            batch.append(song)
            if batch.count == 12 { break }
        }
        guard !batch.isEmpty else { return }
        let current = revision
        defaults.set(attempts + [now], forKey: quotaKey)
        task = Task(priority: .utility) { [weak self, batch] in
            guard let self else { return }
            defer { if current == revision { task = nil } }
            guard !Task.isCancelled, allowed(),
                  let labels = try? await service.radioTags(for: batch, configuration: configuration),
                  !Task.isCancelled, current == revision, allowed() else { return }
            for (index, tag) in labels where batch.indices.contains(index) {
                let song = batch[index]
                entries[song.id] = Entry(title: song.title, artist: song.artist, genre: song.genre, tag: tag, date: now)
            }
            if entries.count > 500 {
                entries = Dictionary(uniqueKeysWithValues: entries.sorted { $0.value.date > $1.value.date }.prefix(500).map { ($0.key, $0.value) })
            }
            if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: storageKey) }
        }
    }
}
