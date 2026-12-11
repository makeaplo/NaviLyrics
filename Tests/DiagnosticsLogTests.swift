import AVFoundation
import Foundation
import XCTest
@testable import NaviLyrics

final class DiagnosticsLogTests: XCTestCase {
    func testRingBufferCapsEntriesAndRedactsSensitiveFields() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NaviLyrics-DiagTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let log = PlaybackDiagnosticsLog(logDirectory: dir, maxMemoryEntries: 3)
        for index in 0..<5 {
            log.record(
                category: "Player",
                event: "evt-\(index)",
                fields: [
                    "password": "super-secret-password",
                    "apiKey": "sk-secret",
                    "url": "https://music.example.com/rest/stream.view?u=alice&t=abcdef&s=1234",
                ]
            )
        }

        XCTAssertEqual(log.entryCount, 3)
        let recent = log.recentEntries(limit: 10)
        XCTAssertEqual(recent.map(\.event), ["evt-2", "evt-3", "evt-4"])
        XCTAssertEqual(recent.last?.fields["password"], "<redacted>")
        XCTAssertEqual(recent.last?.fields["apiKey"], "<redacted>")
        XCTAssertEqual(
            recent.last?.fields["url"],
            "https://music.example.com/rest/stream.view?<redacted>"
        )
    }

    func testBuildReportIncludesLiveSnapshotAndExportsFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NaviLyrics-DiagReport-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let log = PlaybackDiagnosticsLog(logDirectory: dir)
        log.record(category: "Sync", event: "heartbeat", fields: ["progress": "120.50s"])

        let snapshot = PlaybackDiagnosticsLog.LivePlaybackSnapshot(
            songID: "song-42",
            title: "New Romantics",
            artist: "Taylor Swift",
            suffix: "flac",
            bitRate: 1788,
            isDemo: false,
            isPlaying: true,
            isBuffering: false,
            isRestoring: false,
            playerRate: 1.0,
            timeControlStatus: "playing",
            waitingReason: "none",
            itemStatus: "readyToPlay",
            songDuration: 230,
            itemDuration: 230.4,
            storeProgress: 120.5,
            itemCurrentTime: 120.6,
            loadedRangeSummary: "[0.0..180.0]",
            seekableRangeSummary: "[0.0..230.4]",
            queueCount: 5,
            queueIndex: 1,
            repeatMode: "off",
            isShuffleEnabled: false,
            seekRevision: 2,
            playbackError: nil,
            lyricsOrigin: "navidrome",
            lyricsFromCache: true,
            lyricsCount: 40,
            lyricsSyllableSynced: true,
            lyricsAdvanceTime: 0,
            highlightedLyricTime: 119.2,
            highlightedLyricText: "The best people in life are free",
            nextLyricTime: 124.0,
            nextLyricText: "Next lyric line"
        )

        let report = log.buildReport(
            issueCategory: "歌词与进度/声音对不上",
            userNote: "副歌快了大约 5 秒",
            snapshot: snapshot
        )
        XCTAssertTrue(report.contains("New Romantics"))
        XCTAssertTrue(report.contains("1788 kbps"))
        XCTAssertTrue(report.contains("副歌快了大约 5 秒"))
        XCTAssertTrue(report.contains("The best people in life are free"))
        XCTAssertTrue(report.contains("[Sync] heartbeat"))

        let fileURL = try XCTUnwrap(log.exportReportFile(content: report))
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let fileContent = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertEqual(fileContent, report)

        log.clear()
        XCTAssertEqual(log.entryCount, 0)
    }

    func testLosslessFLACCacheConvertsRealFLACToExactDurationALACAndEnforcesLRU() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NaviLyrics-FLACCacheTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let flacURL = tempDir.appendingPathComponent("sample.flac")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        // Generate and close a real 2.0-second 44.1kHz stereo FLAC file.
        do {
            let flacFile = try AVAudioFile(
                forWriting: flacURL,
                settings: [
                    AVFormatIDKey: kAudioFormatFLAC,
                    AVSampleRateKey: 44_100.0,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitDepthHintKey: 16,
                ]
            )
            let totalFrames: AVAudioFrameCount = 88_200
            let pcmBuffer = try XCTUnwrap(
                AVAudioPCMBuffer(
                    pcmFormat: flacFile.processingFormat,
                    frameCapacity: totalFrames
                )
            )
            pcmBuffer.frameLength = totalFrames
            if let channels = pcmBuffer.floatChannelData {
                for frame in 0..<Int(totalFrames) {
                    let sample = sinf(Float(frame) * 2.0 * .pi * 440.0 / 44_100.0) * 0.25
                    channels[0][frame] = sample
                    channels[1][frame] = sample
                }
            }
            try flacFile.write(from: pcmBuffer)
            flacFile.close()
        }

        let cacheDir = tempDir.appendingPathComponent("cache", isDirectory: true)
        let cache = LosslessFLACCache(rootDirectory: cacheDir, maxCachedFiles: 2)

        let alacURL = await cache.prepareLosslessFile(songID: "song-1", streamURL: flacURL).value
        let resolvedURL = try XCTUnwrap(alacURL)
        XCTAssertEqual(resolvedURL.pathExtension, "m4a")
        XCTAssertTrue(FileManager.default.fileExists(atPath: resolvedURL.path))

        // Verify the converted ALAC .m4a has exact 2.00s duration via AVURLAsset.
        let asset = AVURLAsset(
            url: resolvedURL,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        )
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 2.0, accuracy: 0.05)

        // Verify cached hit & LRU eviction when exceeding maxCachedFiles (2).
        XCTAssertEqual(cache.cachedALACURL(for: "song-1"), resolvedURL)
        _ = await cache.prepareLosslessFile(songID: "song-2", streamURL: flacURL).value
        try await Task.sleep(for: .milliseconds(50))
        _ = await cache.prepareLosslessFile(songID: "song-3", streamURL: flacURL).value
        let remaining = try FileManager.default.contentsOfDirectory(atPath: cacheDir.path)
            .filter { $0.hasSuffix(".m4a") }
        XCTAssertEqual(remaining.count, 2)
    }
}
