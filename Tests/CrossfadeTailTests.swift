import AVFoundation
import XCTest
@testable import NaviLyrics

@MainActor
final class CrossfadeTailTests: XCTestCase {
    // A 16 s track: three distinct, quiet tone markers in the last three seconds.
    // Deck-level tests use isMuted, so no device or system volume changes are needed.
    private func file(markers: Bool = true) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 8000,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
        ])
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 128000))
        buffer.frameLength = buffer.frameCapacity
        let audio = try XCTUnwrap(buffer.floatChannelData?[0])
        audio.initialize(repeating: 0, count: Int(buffer.frameLength))
        if markers {
            for second in 13...15 {
                for sample in 0..<8000 {
                    let hz = Double(second - 12) * 250
                    audio[second * 8000 + sample] = Float(0.02 * sin(2 * .pi * hz * Double(sample) / 8000))
                }
            }
        }
        try file.write(from: buffer)
        return url
    }

    private func waitFor(_ predicate: () -> Bool, steps: Int = 250) async throws {
        for _ in 0..<steps {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for the player")
    }

    func testOutgoingCannotReplayTailAfterBackwardTimeJump() async throws {
        let url = try file()
        defer { try? FileManager.default.removeItem(at: url) }
        let out = AVQueuePlayer(items: [AVPlayerItem(url: url)])
        let next = AVQueuePlayer(items: [AVPlayerItem(url: url)])
        let deck = CrossfadeDeckController()
        defer { deck.cancelAll(); out.pause(); next.pause() }
        out.isMuted = true
        next.isMuted = true
        out.actionAtItemEnd = .pause
        try await waitFor { out.currentItem?.status == .readyToPlay && next.currentItem?.status == .readyToPlay }
        await out.seek(to: CMTime(seconds: 13.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        out.play()
        next.play()
        try await waitFor { out.timeControlStatus == .playing && next.timeControlStatus == .playing }
        deck.startCrossfade(outgoing: out, incoming: next, duration: 2.4)
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertTrue(deck.isCrossfading)
        // Reproduce a decoder discontinuity without relying on a specific NAS stream.
        await out.seek(to: CMTime(seconds: 13, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertFalse(deck.isCrossfading)
        XCTAssertNil(out.currentItem)
        XCTAssertEqual(next.volume, 1, accuracy: 0.01)
    }

    func testEndedDeckCannotComeBackWhileTimerStillRuns() async throws {
        let url = try file()
        defer { try? FileManager.default.removeItem(at: url) }
        let out = AVQueuePlayer(items: [AVPlayerItem(url: url)])
        let next = AVQueuePlayer(items: [AVPlayerItem(url: url)])
        let deck = CrossfadeDeckController()
        defer { deck.cancelAll(); out.pause(); next.pause() }
        out.isMuted = true
        next.isMuted = true
        out.actionAtItemEnd = .pause
        try await waitFor { out.currentItem?.status == .readyToPlay && next.currentItem?.status == .readyToPlay }
        await out.seek(to: CMTime(seconds: 15.4, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        out.play()
        next.play()
        try await waitFor { out.timeControlStatus == .playing }
        deck.startCrossfade(outgoing: out, incoming: next, duration: 4)
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(deck.isCrossfading)
        XCTAssertNil(out.currentItem)
        XCTAssertEqual(next.volume, 1, accuracy: 0.01)
    }

    func testOnlyOneAutomaticTransitionAndGaplessRemainsAvailable() async throws {
        let a = try file(markers: false)
        let b = try file(markers: false)
        defer { for url in [a, b] { try? FileManager.default.removeItem(at: url) } }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let player = PlayerStore(defaults: defaults)
        defer { player.reset(); defaults.removePersistentDomain(forName: suite) }
        var starts = [String]()
        player.onNowPlayingStarted = { starts.append($0.id) }
        let songs = [a, b].enumerated().map { index, url in
            NowPlayingSong(id: "tone\(index)", title: "Tone", artist: "", album: "\(index)", duration: 16, streamURL: url, artworkURL: nil)
        }
        player.crossfadePolicyProvider = { (.twoSeconds, true) }
        player.load(queue: songs, startingAt: 0, autoplay: false)
        try await waitFor { player.preloadedUpcomingSongID == "tone1" }
        XCTAssertEqual(player.activeDeckItemCount, 1, "A fading deck must not also auto-advance")
        player.seek(to: 13)
        try await Task.sleep(for: .milliseconds(250))
        player.play()
        try await waitFor { player.isCrossfading }
        try await waitFor { !player.isCrossfading }
        XCTAssertEqual(player.queueIndex, 1)
        XCTAssertEqual(starts, ["tone0", "tone1"])
        XCTAssertTrue(player.isPlaying)
        XCTAssertGreaterThan(player.progress, 0.5)
        let events = PlaybackDiagnosticsLog.shared.recentEntries().filter { $0.category == "Crossfade" }
        let start = try XCTUnwrap(events.last { $0.event == "start" })
        let key = try XCTUnwrap(start.fields["transitionID"])
        XCTAssertEqual(events.filter { $0.event == "finish" && $0.fields["transitionID"] == key }.count, 1)
    }

    func testLateTickFallsThroughToNaturalEndAndSettingsReplaceStandby() async throws {
        let a = try file(markers: false)
        let b = try file(markers: false)
        defer { for url in [a, b] { try? FileManager.default.removeItem(at: url) } }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let player = PlayerStore(defaults: defaults)
        defer { player.reset(); defaults.removePersistentDomain(forName: suite) }
        var starts = [String]()
        player.onNowPlayingStarted = { starts.append($0.id) }
        let songs = [a, b].enumerated().map { index, url in
            NowPlayingSong(id: "late\(index)", title: "Silent", artist: "Same", album: "Album", duration: 16, streamURL: url, artworkURL: nil)
        }
        player.crossfadePolicyProvider = { (.fourSeconds, true) }
        player.load(queue: songs, startingAt: 0, autoplay: false)
        try await waitFor { player.preloadedUpcomingSongID == "late1" }
        XCTAssertEqual(player.activeDeckItemCount, 2)
        player.crossfadePolicyProvider = { (.fourSeconds, false) }
        player.refreshTransitionPreload()
        XCTAssertEqual(player.activeDeckItemCount, 1)
        player.crossfadePolicyProvider = { (.off, false) }
        player.refreshTransitionPreload()
        XCTAssertEqual(player.activeDeckItemCount, 2)
        player.crossfadePolicyProvider = { (.fourSeconds, false) }
        player.refreshTransitionPreload()
        XCTAssertEqual(player.activeDeckItemCount, 1)
        player.seek(to: 15.6)
        try await Task.sleep(for: .milliseconds(300))
        player.play()
        try await waitFor { player.queueIndex == 1 && player.progress > 0.5 }
        XCTAssertTrue(player.isPlaying)
        XCTAssertFalse(player.isCrossfading)
        XCTAssertEqual(starts, ["late0", "late1"])
        XCTAssertFalse(PlaybackDiagnosticsLog.shared.recentEntries().contains {
            $0.event == "start" && $0.fields["fromSongID"] == "late0"
        })
    }
}
