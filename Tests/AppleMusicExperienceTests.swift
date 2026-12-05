import AVFoundation
import SwiftUI
import UIKit
import XCTest
@testable import NaviLyrics

final class AppleMusicExperienceTests: XCTestCase {
    @MainActor
    func testAudioQualityBadgeDistinguishesLosslessAndPersistsAcrossRestore() throws {
        let suite = "AudioQuality.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let flac = NowPlayingSong(
            id: "s1", title: "Lossless Track", artist: "Artist", album: "Album",
            duration: 200, streamURL: URL(string: "navi-demo://song/s1")!,
            artworkURL: nil, suffix: "flac", bitRate: 960
        )
        let aac = NowPlayingSong(
            id: "s2", title: "Lossy Track", artist: "Artist", album: "Album",
            duration: 180, streamURL: URL(string: "navi-demo://song/s2")!,
            artworkURL: nil, suffix: "aac", bitRate: 256
        )
        let unknown = NowPlayingSong(
            id: "s3", title: "Unknown", artist: "Artist", album: "Album",
            duration: 180, streamURL: URL(string: "navi-demo://song/s3")!,
            artworkURL: nil
        )

        XCTAssertEqual(flac.audioQualityBadge, AudioQualityBadge(label: "无损 · FLAC · 960 kbps", isLossless: true))
        XCTAssertEqual(aac.audioQualityBadge, AudioQualityBadge(label: "AAC · 256 kbps", isLossless: false))
        XCTAssertNil(unknown.audioQualityBadge)

        let persistence = PlaybackPersistenceStore(defaults: defaults)
        let account = LibraryIdentity.account(serverURL: "https://music.example", username: "alice")
        persistence.saveSnapshot(
            account: account,
            queue: [flac, aac],
            queueIndex: 0,
            resolvedDuration: 200,
            progress: 15,
            queueRevision: "rev-1"
        )
        let restored = try XCTUnwrap(persistence.loadRestoredState(for: account, using: .demo()))
        XCTAssertEqual(restored.queue.first?.suffix, "flac")
        XCTAssertEqual(restored.queue.first?.bitRate, 960)
        XCTAssertEqual(restored.queue.last?.suffix, "aac")
        XCTAssertEqual(restored.queue.last?.bitRate, 256)
    }

    @MainActor
    func testArtworkColorExtractorSamplesQuadrantsAndBuildsNineMeshColors() async throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 48))
        let image = renderer.image { context in
            UIColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
            UIColor(red: 0.1, green: 0.8, blue: 0.2, alpha: 1).setFill()
            context.fill(CGRect(x: 24, y: 0, width: 24, height: 24))
            UIColor(red: 0.1, green: 0.2, blue: 0.9, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 24, width: 24, height: 24))
            UIColor(red: 0.9, green: 0.8, blue: 0.1, alpha: 1).setFill()
            context.fill(CGRect(x: 24, y: 24, width: 24, height: 24))
        }

        let extracted = await ArtworkColorExtractor.extract(from: image)
        let palette = try XCTUnwrap(extracted)
        XCTAssertGreaterThan(palette.topLeading.red, palette.topLeading.blue)
        XCTAssertGreaterThan(palette.topTrailing.green, palette.topTrailing.red)
        XCTAssertGreaterThan(palette.bottomLeading.blue, palette.bottomLeading.red)
        XCTAssertEqual(palette.meshColors(for: .dark).count, 9)
        XCTAssertEqual(palette.meshColors(for: .light).count, 9)

        let fallbackA = ArtworkColorExtractor.fallback(seed: "Midnight Signals")
        let fallbackB = ArtworkColorExtractor.fallback(seed: "Midnight Signals")
        XCTAssertEqual(fallbackA, fallbackB)
    }

    @MainActor
    func testGaplessQueuePrebuffersUpcomingTrackAndClearsOnRepeatOne() async throws {
        let suite = "GaplessPrebuffer.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let url1 = FileManager.default.temporaryDirectory.appendingPathComponent("gapless-1-\(UUID()).wav")
        let url2 = FileManager.default.temporaryDirectory.appendingPathComponent("gapless-2-\(UUID()).wav")
        defer {
            try? FileManager.default.removeItem(at: url1)
            try? FileManager.default.removeItem(at: url2)
        }
        try writeSilentWAV(to: url1)
        try writeSilentWAV(to: url2)

        let player = PlayerStore(defaults: defaults)
        defer { player.reset() }
        let song1 = NowPlayingSong(
            id: "track-1", title: "One", artist: "Artist", album: "Album",
            duration: 0, streamURL: url1, artworkURL: nil, suffix: "wav", bitRate: 128
        )
        let song2 = NowPlayingSong(
            id: "track-2", title: "Two", artist: "Artist", album: "Album",
            duration: 0, streamURL: url2, artworkURL: nil, suffix: "wav", bitRate: 128
        )

        player.load(queue: [song1, song2], startingAt: 0, autoplay: false)
        for _ in 0..<500 where player.preloadedUpcomingSongID == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(player.preloadedUpcomingSongID, "track-2")
        // Resolved duration update must preserve audio quality metadata.
        XCTAssertEqual(player.currentSong?.suffix, "wav")
        XCTAssertEqual(player.currentSong?.bitRate, 128)

        player.setRepeatMode(.one)
        XCTAssertNil(player.preloadedUpcomingSongID)

        player.setRepeatMode(.off)
        XCTAssertEqual(player.preloadedUpcomingSongID, "track-2")
    }

    @MainActor
    private func writeSilentWAV(to url: URL) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 8_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8_000))
        buffer.frameLength = 8_000
        buffer.floatChannelData?[0].initialize(repeating: 0, count: 8_000)
        try file.write(from: buffer)
    }
}
