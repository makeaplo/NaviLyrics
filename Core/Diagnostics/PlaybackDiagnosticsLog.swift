import Foundation

/// Lightweight, privacy-safe on-device diagnostic ring buffer + log file for troubleshooting
/// real-device playback, FLAC timing/seek sync, lyrics loading, and audio session issues.
/// Never stores passwords, Subsonic auth tokens, server host credentials, or AI API keys.
nonisolated final class PlaybackDiagnosticsLog: @unchecked Sendable {
    static let shared = PlaybackDiagnosticsLog()

    struct Entry: Codable, Sendable, Equatable {
        let id: String
        let timestamp: Date
        let category: String
        let event: String
        let fields: [String: String]

        init(
            id: String = UUID().uuidString,
            timestamp: Date,
            category: String,
            event: String,
            fields: [String: String]
        ) {
            self.id = id
            self.timestamp = timestamp
            self.category = category
            self.event = event
            self.fields = fields
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
            timestamp = try c.decode(Date.self, forKey: .timestamp)
            category = try c.decode(String.self, forKey: .category)
            event = try c.decode(String.self, forKey: .event)
            fields = try c.decode([String: String].self, forKey: .fields)
        }
    }

    struct LivePlaybackSnapshot: Sendable {
        let songID: String
        let title: String
        let artist: String
        let suffix: String
        let bitRate: Int?
        let isDemo: Bool
        let isPlaying: Bool
        let isBuffering: Bool
        let isRestoring: Bool
        let playerRate: Float
        let timeControlStatus: String
        let waitingReason: String
        let itemStatus: String
        let songDuration: TimeInterval
        let itemDuration: TimeInterval?
        let storeProgress: TimeInterval
        let itemCurrentTime: TimeInterval?
        let loadedRangeSummary: String
        let seekableRangeSummary: String
        let queueCount: Int
        let queueIndex: Int?
        let repeatMode: String
        let isShuffleEnabled: Bool
        let seekRevision: Int
        let playbackError: String?
        let lyricsOrigin: String
        let lyricsFromCache: Bool
        let lyricsCount: Int
        let lyricsSyllableSynced: Bool
        let lyricsAdvanceTime: TimeInterval
        let highlightedLyricTime: TimeInterval?
        let highlightedLyricText: String?
        let nextLyricTime: TimeInterval?
        let nextLyricText: String?
    }

    private let lock = NSLock()
    private let maxMemoryEntries: Int
    private let maxDiskBytes: Int
    private let logFileURL: URL
    private var entries: [Entry] = []
    private let ioQueue = DispatchQueue(
        label: "com.makeapp.NaviLyrics.diagnostics-io",
        qos: .utility
    )

    init(
        logDirectory: URL? = nil,
        maxMemoryEntries: Int = 600,
        maxDiskBytes: Int = 512 * 1024
    ) {
        self.maxMemoryEntries = maxMemoryEntries
        self.maxDiskBytes = maxDiskBytes
        let directory: URL
        if let logDirectory {
            directory = logDirectory
        } else {
            let caches = FileManager.default.urls(
                for: .cachesDirectory,
                in: .userDomainMask
            ).first ?? FileManager.default.temporaryDirectory
            directory = caches
                .appendingPathComponent("NaviLyrics", isDirectory: true)
                .appendingPathComponent("Diagnostics", isDirectory: true)
        }
        self.logFileURL = directory.appendingPathComponent("playback.log")
    }

    func record(
        category: String,
        event: String,
        fields: [String: String] = [:]
    ) {
        let sanitized = Self.sanitizeFields(fields)
        let entry = Entry(
            timestamp: Date(),
            category: category,
            event: event,
            fields: sanitized
        )
        let line = Self.formatLine(entry) + "\n"

        lock.withLock {
            entries.append(entry)
            if entries.count > maxMemoryEntries {
                entries.removeFirst(entries.count - maxMemoryEntries)
            }
        }

        let fileURL = logFileURL
        let maxBytes = maxDiskBytes
        ioQueue.async {
            Self.appendLine(line, to: fileURL, maxBytes: maxBytes)
        }
    }

    var entryCount: Int {
        lock.withLock { entries.count }
    }

    func recentEntries(limit: Int = 200) -> [Entry] {
        lock.withLock {
            guard limit > 0 else { return [] }
            return Array(entries.suffix(limit))
        }
    }

    func clear() {
        lock.withLock {
            entries.removeAll()
        }
        let fileURL = logFileURL
        ioQueue.async {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    func buildReport(
        issueCategory: String,
        userNote: String,
        snapshot: LivePlaybackSnapshot?,
        appVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?",
        buildNumber: String = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?",
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        recentLimit: Int = 180
    ) -> String {
        let nowText = Self.isoTimestamp(Date())
        var sections: [String] = []
        sections.append("""
        === NaviLyrics 诊断报告 ===
        时间: \(nowText)
        版本: \(appVersion) (\(buildNumber))
        系统: \(osVersion)
        问题分类: \(issueCategory)
        """)

        let trimmedNote = userNote.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNote.isEmpty {
            sections.append("用户描述: \(trimmedNote)")
        }

        if let s = snapshot {
            let itemDur = s.itemDuration.map { Self.fmtSeconds($0) } ?? "nil"
            let itemCur = s.itemCurrentTime.map { Self.fmtSeconds($0) } ?? "nil"
            let driftText: String = {
                guard let cur = s.itemCurrentTime else { return "n/a" }
                return String(format: "%+.3fs", cur - s.storeProgress)
            }()
            let hiTime = s.highlightedLyricTime.map { Self.fmtSeconds($0) } ?? "nil"
            let hiText = s.highlightedLyricText ?? "(none)"
            let nextTime = s.nextLyricTime.map { Self.fmtSeconds($0) } ?? "nil"
            let nextText = s.nextLyricText ?? "(none)"
            sections.append("""
            --- 当前播放与歌词实时快照 ---
            歌曲: \(s.title) — \(s.artist) [id=\(s.songID)]
            格式: \(s.suffix.isEmpty ? "unknown" : s.suffix) · \(s.bitRate.map { "\($0) kbps" } ?? "n/a") · demo=\(s.isDemo)
            状态: playing=\(s.isPlaying) buffering=\(s.isBuffering) restoring=\(s.isRestoring) rate=\(s.playerRate)
            AVPlayer: timeControl=\(s.timeControlStatus) waiting=\(s.waitingReason) itemStatus=\(s.itemStatus)
            时长: songDuration=\(Self.fmtSeconds(s.songDuration)) itemDuration=\(itemDur)
            进度: storeProgress=\(Self.fmtSeconds(s.storeProgress)) itemCurrentTime=\(itemCur) diff=\(driftText) seekRev=\(s.seekRevision)
            缓冲区间: loaded=\(s.loadedRangeSummary) seekable=\(s.seekableRangeSummary)
            队列: index=\(s.queueIndex.map(String.init) ?? "nil")/\(s.queueCount) repeat=\(s.repeatMode) shuffle=\(s.isShuffleEnabled)
            错误: \(s.playbackError ?? "none")
            歌词: origin=\(s.lyricsOrigin) fromCache=\(s.lyricsFromCache) count=\(s.lyricsCount) syllableSynced=\(s.lyricsSyllableSynced) advance=\(String(format: "%+.2fs", s.lyricsAdvanceTime))
            当前高亮行: [\(hiTime)] \(hiText)
            下一歌词行: [\(nextTime)] \(nextText)
            """)
        } else {
            sections.append("--- 当前无正在播放的歌曲 ---")
        }

        let memoryLines = recentEntries(limit: recentLimit).map(Self.formatLine)
        if !memoryLines.isEmpty {
            sections.append("--- 最近事件日志（最新 \(memoryLines.count) 条）---\n" + memoryLines.joined(separator: "\n"))
        } else if let persisted = loadPersistedLogTail(maxLines: recentLimit), !persisted.isEmpty {
            sections.append("--- 本机历史日志（最新 \(recentLimit) 行）---\n" + persisted)
        } else {
            sections.append("--- 暂无事件日志 ---")
        }

        return sections.joined(separator: "\n\n")
    }

    func exportReportFile(content: String) -> URL? {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let fileName = "NaviLyrics-Diagnostics-\(formatter.string(from: Date())).txt"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        do {
            try Data(content.utf8).write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    private func loadPersistedLogTail(maxLines: Int) -> String? {
        guard let data = try? Data(contentsOf: logFileURL),
              let content = String(data: data, encoding: .utf8) else {
            return nil
        }
        let lines = content.split(separator: "\n", omittingEmptySubsequences: true)
        return lines.suffix(maxLines).joined(separator: "\n")
    }

    static func sanitizeFields(_ fields: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        result.reserveCapacity(fields.count)
        let blockedKeys: Set<String> = [
            "password", "apikey", "api_key", "token", "salt", "authorization",
        ]
        for (key, value) in fields {
            if blockedKeys.contains(key.lowercased()) {
                result[key] = "<redacted>"
                continue
            }
            var safeValue = value
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
            if safeValue.count > 120 {
                safeValue = String(safeValue.prefix(120)) + "…"
            }
            // Strip any query string tokens if a URL ever slips through.
            if safeValue.contains("http://") || safeValue.contains("https://"),
               let qIndex = safeValue.firstIndex(of: "?") {
                safeValue = String(safeValue[..<qIndex]) + "?<redacted>"
            }
            result[key] = safeValue
        }
        return result
    }

    static func formatLine(_ entry: Entry) -> String {
        let time = shortTimestamp(entry.timestamp)
        let sortedPairs = entry.fields
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: " ")
        if sortedPairs.isEmpty {
            return "[\(time)] [\(entry.category)] \(entry.event)"
        }
        return "[\(time)] [\(entry.category)] \(entry.event) | \(sortedPairs)"
    }

    static func fmtSeconds(_ value: TimeInterval) -> String {
        guard value.isFinite else { return "nan" }
        return String(format: "%.2fs", value)
    }

    private static func isoTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = .current
        return formatter.string(from: date)
    }

    private static func shortTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter.string(from: date)
    }

    private static func appendLine(_ line: String, to fileURL: URL, maxBytes: Int) {
        let directory = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let data = Data(line.utf8)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                   let size = attrs[.size] as? Int,
                   size > maxBytes,
                   let existing = try? Data(contentsOf: fileURL) {
                    // Keep the newest half of the log file to stay bounded on disk.
                    let keepFrom = max(existing.count - (maxBytes / 2), 0)
                    let trimmed = existing.subdata(in: keepFrom..<existing.count)
                    try trimmed.write(to: fileURL, options: .atomic)
                }
                let handle = try FileHandle(forWritingTo: fileURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: fileURL, options: .atomic)
            }
        } catch {
            // Diagnostics persistence is strictly best-effort.
        }
    }
}
