import AVFAudio
import CryptoKit
import Foundation

/// Enforces at most one concurrent FLAC download/conversion job at a time so rapid
/// skipping or background prefetching never saturates home NAS upload bandwidth.
private nonisolated final class SerialDownloadGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isLocked = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    func acquire() async throws {
        let acquiredImmediately: Bool = lock.withLock {
            if !isLocked {
                isLocked = true
                return true
            }
            return false
        }
        if acquiredImmediately {
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let outcome: Int = lock.withLock {
                    if Task.isCancelled {
                        return -1
                    }
                    if !isLocked {
                        isLocked = true
                        return 1
                    }
                    waiters.append((id: waiterID, continuation: continuation))
                    return 0
                }
                if outcome == -1 {
                    continuation.resume(throwing: CancellationError())
                } else if outcome == 1 {
                    continuation.resume()
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Void, Error>? = lock.withLock {
                guard let index = waiters.firstIndex(where: { $0.id == waiterID }) else {
                    return nil
                }
                return waiters.remove(at: index).continuation
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }

    func release() {
        let next: CheckedContinuation<Void, Error>? = lock.withLock {
            if !waiters.isEmpty {
                return waiters.removeFirst().continuation
            }
            isLocked = false
            return nil
        }
        next?.resume()
    }
}

/// Downloads streaming FLAC tracks on-device and repackages them into bit-for-bit
/// lossless ALAC (`.m4a`) with an exact MP4 sample table (`stbl`), completely eliminating
/// iOS `AVPlayer` HTTP raw-FLAC VBR byte-offset seek drift while keeping 100% lossless audio.
nonisolated final class LosslessFLACCache: @unchecked Sendable {
    static let shared = LosslessFLACCache()

    private let rootDirectory: URL
    private let maxCachedFiles: Int
    private let lock = NSLock()
    private var inFlightTasks: [String: Task<URL?, Never>] = [:]
    private let downloadGate = SerialDownloadGate()
    private let downloadSession: URLSession
    private let customDownloader: (@Sendable (URL) async throws -> URL)?

    private static func makeDownloadSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 75
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: config)
    }

    init(
        rootDirectory: URL? = nil,
        maxCachedFiles: Int = 5,
        downloader: (@Sendable (URL) async throws -> URL)? = nil
    ) {
        self.maxCachedFiles = max(maxCachedFiles, 1)
        self.customDownloader = downloader
        self.downloadSession = Self.makeDownloadSession()
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            let caches = FileManager.default.urls(
                for: .cachesDirectory,
                in: .userDomainMask
            ).first ?? FileManager.default.temporaryDirectory
            self.rootDirectory = caches
                .appendingPathComponent("NaviLyrics", isDirectory: true)
                .appendingPathComponent("LosslessCache", isDirectory: true)
        }
    }

    func cachedALACURL(for songID: String) -> URL? {
        let destination = alacURL(for: songID)
        guard FileManager.default.fileExists(atPath: destination.path) else {
            return nil
        }
        // Touch modification date for LRU retention.
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: destination.path
        )
        return destination
    }

    /// Starts downloading & losslessly converting a FLAC stream to local `.m4a` (ALAC)
    /// if not already cached or in flight. Safe to call repeatedly for the same song.
    @discardableResult
    func prepareLosslessFile(
        songID: String,
        streamURL: URL
    ) -> Task<URL?, Never> {
        if let existing = cachedALACURL(for: songID) {
            return Task { existing }
        }
        return lock.withLock {
            if let existingTask = inFlightTasks[songID] {
                return existingTask
            }
            let task = Task<URL?, Never>(priority: .utility) { [weak self] in
                guard let self else { return nil }
                defer {
                    _ = self.lock.withLock {
                        self.inFlightTasks.removeValue(forKey: songID)
                    }
                }
                return await self.downloadAndConvertFLAC(
                    songID: songID,
                    streamURL: streamURL
                )
            }
            inFlightTasks[songID] = task
            return task
        }
    }

    func cancelPreparation(for songID: String) {
        let task = lock.withLock { inFlightTasks.removeValue(forKey: songID) }
        task?.cancel()
    }

    /// Cancels all in-flight background FLAC downloads except the specified song IDs
    /// (typically current + immediate next track) so fast skips immediately release bandwidth.
    func cancelAllExcept(keeping keptSongIDs: Set<String>) {
        let staleTasks = lock.withLock { () -> [Task<URL?, Never>] in
            let staleKeys = inFlightTasks.keys.filter { !keptSongIDs.contains($0) }
            var cancelled: [Task<URL?, Never>] = []
            cancelled.reserveCapacity(staleKeys.count)
            for key in staleKeys {
                if let task = inFlightTasks.removeValue(forKey: key) {
                    cancelled.append(task)
                }
            }
            return cancelled
        }
        staleTasks.forEach { $0.cancel() }
    }

    var inFlightSongIDs: Set<String> {
        lock.withLock { Set(inFlightTasks.keys) }
    }

    func cachedStats() -> (fileCount: Int, totalBytes: Int64) {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return (0, 0)
        }
        var count = 0
        var bytes: Int64 = 0
        for url in urls where url.pathExtension == "m4a" {
            count += 1
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                bytes += Int64(size)
            }
        }
        return (count, bytes)
    }

    func clearAll() {
        let tasks = lock.withLock { () -> [Task<URL?, Never>] in
            let active = Array(inFlightTasks.values)
            inFlightTasks.removeAll()
            return active
        }
        tasks.forEach { $0.cancel() }
        try? FileManager.default.removeItem(at: rootDirectory)
    }

    /// Converts a local `.flac` file into bit-perfect lossless ALAC (`.m4a`) using
    /// Apple's native `AVFAudio` / CoreAudio codec so `AVPlayer` has an exact MP4 `stbl` index.
    static func convertLocalFLACToALAC(
        sourceURL: URL,
        destinationURL: URL
    ) throws {
        let inputFile = try AVAudioFile(forReading: sourceURL)
        let sourceFormat = inputFile.fileFormat
        let sampleRate = sourceFormat.sampleRate > 0 ? sourceFormat.sampleRate : 44_100
        let channelCount = max(sourceFormat.channelCount, 1)
        let sourceSettings = sourceFormat.settings
        let bitDepth = (sourceSettings[AVLinearPCMBitDepthKey] as? Int) ?? 16
        let clampedBitDepth: Int = switch bitDepth {
        case ...16: 16
        case 17...24: 24
        default: 24
        }

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatAppleLossless,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channelCount,
            AVEncoderBitDepthHintKey: clampedBitDepth,
        ]

        let directory = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let tempOutputURL = directory
            .appendingPathComponent("tmp-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: tempOutputURL) }

        let processingFormat = inputFile.processingFormat
        let chunkCapacity: AVAudioFrameCount = 65_536
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: processingFormat,
            frameCapacity: chunkCapacity
        ) else {
            throw NSError(
                domain: "LosslessFLACCache",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to allocate PCM buffer"]
            )
        }

        // Scope `outputFile` so CoreAudio finalizes and flushes the MP4 `moov`/`stbl`
        // header atom before we atomically move the `.m4a` into the cache directory.
        var totalWrittenFrames: AVAudioFramePosition = 0
        do {
            let outputFile = try AVAudioFile(
                forWriting: tempOutputURL,
                settings: outputSettings,
                commonFormat: processingFormat.commonFormat,
                interleaved: processingFormat.isInterleaved
            )
            while inputFile.framePosition < inputFile.length {
                try Task.checkCancellation()
                buffer.frameLength = 0
                do {
                    try inputFile.read(into: buffer, frameCount: chunkCapacity)
                } catch {
                    if Self.isEndOfFileError(error) {
                        if buffer.frameLength > 0 {
                            try outputFile.write(from: buffer)
                            totalWrittenFrames += AVAudioFramePosition(buffer.frameLength)
                        }
                        break
                    }
                    throw error
                }
                if buffer.frameLength == 0 {
                    break
                }
                try outputFile.write(from: buffer)
                totalWrittenFrames += AVAudioFramePosition(buffer.frameLength)
            }
            outputFile.close()
        }

        // Guard against premature EOF on a truncated download poisoning the cache permanently,
        // while tolerating Apple CoreAudio's benign `OSStatus -39` (`eofErr`) on the final block
        // of otherwise complete real-world FLAC files (>= 95% of declared frames decoded).
        guard Self.hasSufficientDecodedFrames(
            written: totalWrittenFrames,
            expected: inputFile.length
        ) else {
            throw NSError(
                domain: "LosslessFLACCache",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Downloaded FLAC ended prematurely (\(totalWrittenFrames)/\(inputFile.length) frames)"]
            )
        }

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.moveItem(at: tempOutputURL, to: destinationURL)
    }

    nonisolated static func isEndOfFileError(_ error: Error) -> Bool {
        (error as NSError).code == -39
    }

    nonisolated static func hasSufficientDecodedFrames(
        written: AVAudioFramePosition,
        expected: AVAudioFramePosition
    ) -> Bool {
        guard written > 0 else { return false }
        if expected > 0 {
            return written * 20 >= expected * 19
        }
        return true
    }

    /// Validates that a downloaded temporary audio file is non-empty and matches
    /// the server's declared `Content-Length` (when provided) so partial 5G drops
    /// are never converted into poisoned ALAC cache entries.
    nonisolated static func validateDownloadedFile(
        at url: URL,
        expectedContentLength: Int64
    ) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let receivedBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        if receivedBytes <= 0 {
            throw URLError(.zeroByteResource)
        }
        if expectedContentLength > 0, receivedBytes < expectedContentLength {
            throw URLError(.networkConnectionLost)
        }
    }

    private func downloadAndConvertFLAC(
        songID: String,
        streamURL: URL
    ) async -> URL? {
        do {
            try await downloadGate.acquire()
        } catch {
            return nil
        }
        let result = await performDownloadAndConvert(songID: songID, streamURL: streamURL)
        downloadGate.release()
        return result
    }

    private func performDownloadAndConvert(
        songID: String,
        streamURL: URL
    ) async -> URL? {
        if Task.isCancelled {
            return nil
        }
        if let existing = cachedALACURL(for: songID) {
            return existing
        }

        let startTime = Date()
        let tempFLAC = FileManager.default.temporaryDirectory
            .appendingPathComponent("flac-\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: tempFLAC) }

        do {
            let downloadedURL: URL
            if let customDownloader {
                let fetchedURL = try await customDownloader(streamURL)
                try Task.checkCancellation()
                downloadedURL = fetchedURL
            } else if streamURL.isFileURL {
                downloadedURL = streamURL
            } else {
                var request = URLRequest(url: streamURL)
                request.timeoutInterval = 20
                let (tmpURL, response) = try await downloadSession.download(for: request)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode) else {
                    try? FileManager.default.removeItem(at: tmpURL)
                    return nil
                }
                do {
                    try Self.validateDownloadedFile(
                        at: tmpURL,
                        expectedContentLength: http.expectedContentLength
                    )
                } catch {
                    try? FileManager.default.removeItem(at: tmpURL)
                    throw error
                }
                try FileManager.default.moveItem(at: tmpURL, to: tempFLAC)
                downloadedURL = tempFLAC
            }

            try Task.checkCancellation()
            let destination = alacURL(for: songID)
            try Self.convertLocalFLACToALAC(
                sourceURL: downloadedURL,
                destinationURL: destination
            )
            evictOverflowIfNeeded()

            let elapsed = Date().timeIntervalSince(startTime)
            PlaybackDiagnosticsLog.shared.record(
                category: "AudioCache",
                event: "flacConvertedToALAC",
                fields: [
                    "songID": songID,
                    "elapsed": PlaybackDiagnosticsLog.fmtSeconds(elapsed),
                ]
            )
            return destination
        } catch is CancellationError {
            return nil
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                return nil
            }
            PlaybackDiagnosticsLog.shared.record(
                category: "AudioCache",
                event: "flacConvertFailed",
                fields: [
                    "songID": songID,
                    "error": error.localizedDescription,
                ]
            )
            return nil
        }
    }

    private func alacURL(for songID: String) -> URL {
        rootDirectory.appendingPathComponent("\(Self.sha256Hex(songID)).m4a")
    }

    private func evictOverflowIfNeeded() {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let staleCutoff = Date().addingTimeInterval(-300)
        for url in urls where url.lastPathComponent.hasPrefix("tmp-") {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if modified < staleCutoff {
                try? FileManager.default.removeItem(at: url)
            }
        }
        let m4aFiles = urls.filter {
            $0.pathExtension == "m4a" && !$0.lastPathComponent.hasPrefix("tmp-")
        }
        guard m4aFiles.count > maxCachedFiles else { return }
        let sorted = m4aFiles.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate < rDate
        }
        for stale in sorted.prefix(m4aFiles.count - maxCachedFiles) {
            try? FileManager.default.removeItem(at: stale)
        }
    }

    private static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
