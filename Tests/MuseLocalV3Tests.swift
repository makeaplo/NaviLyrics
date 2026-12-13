import Foundation
import XCTest
@testable import NaviLyrics

@MainActor
final class MuseLocalV3Tests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_797_150_000)

    private func makeSong(
        _ id: String,
        artist: String = "Artist",
        title: String? = nil,
        album: String = "Album",
        genre: String? = "Pop",
        bpm: Int? = nil
    ) -> SubsonicSong {
        SubsonicSong(
            id: id,
            title: title ?? id,
            artist: artist,
            album: album,
            duration: 210,
            suffix: "flac",
            bitRate: 1000,
            coverArt: nil,
            isStarred: false,
            bpm: bpm,
            genre: genre,
            year: 2020,
            samplingRate: 44100,
            bitDepth: 16,
            channelCount: 2
        )
    }

    private func makeVector(x0: Float, x1: Float) -> [Float] {
        var v = [Float](repeating: 0, count: 200)
        v[0] = x0
        v[1] = x1
        let norm = sqrt(x0 * x0 + x1 * x1)
        if norm > 0 {
            v[0] /= norm
            v[1] /= norm
        }
        return v
    }

    private func packFixtures(
        entries: [(id: String, title: String, author: String, bpm: Double?, energyPct: Double?, vec: [Float])],
        snapshotID: String = "snap-1",
        tamperDigest: Bool = false,
        overrideDim: Int = 200
    ) throws -> (manifest: Data, tracks: Data, vectors: Data) {
        let tracks = entries.enumerated().map { idx, e in
            MuseTrackFeature(
                id: e.id,
                row: idx,
                title: e.title,
                author: e.author,
                album: "Album",
                bpm: e.bpm,
                energy: e.energyPct,
                energyPct: e.energyPct,
                mood: ["pop"]
            )
        }
        let tracksData = try JSONEncoder().encode(tracks)

        var vectorsData = Data(capacity: entries.count * 200 * 4)
        for e in entries {
            for f in e.vec {
                var bits = f.bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { vectorsData.append(contentsOf: $0) }
            }
        }

        let tracksDigest = MuseFeatureSnapshot.sha256Hex(tracksData)
        let vectorsDigest = tamperDigest ? String(repeating: "0", count: 64) : MuseFeatureSnapshot.sha256Hex(vectorsData)
        let manifest = MusePackManifest(
            status: "ok",
            schemaVersion: 1,
            snapshotID: snapshotID,
            generatedAt: "2026-12-13T08:00:00Z",
            modelID: "musicnn-200",
            dimensions: overrideDim,
            trackCount: entries.count,
            sourceFile: "test.sql",
            files: MusePackFiles(
                tracks: MusePackFileDigest(path: "/api/v1/muse/tracks", bytes: tracksData.count, sha256: tracksDigest),
                vectors: MusePackFileDigest(path: "/api/v1/muse/vectors", bytes: vectorsData.count, sha256: vectorsDigest)
            )
        )
        let manifestData = try JSONEncoder().encode(manifest)
        return (manifestData, tracksData, vectorsData)
    }

    private nonisolated final class MockMuseTransport: AnalyticsHTTPTransport, @unchecked Sendable {
        var payloads: [String: (Int, Data)] = [:]
        var callCount = 0

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            callCount += 1
            let path = request.url?.path ?? ""
            let (status, body) = payloads[path] ?? (404, Data())
            let resp = HTTPURLResponse(
                url: request.url ?? URL(string: "http://localhost:8787")!,
                statusCode: status,
                httpVersion: nil,
                headerFields: nil
            )!
            return (body, resp)
        }
    }

    // MARK: - 1. Pack Validation & Failure Preservation

    func testValidatorRejectsDigestMismatchWrongDimensionAndZeroVector() throws {
        let validVec = makeVector(x0: 1, x1: 0)
        let tampered = try packFixtures(
            entries: [("a", "Song A", "Artist A", 100, 0.5, validVec)],
            tamperDigest: true
        )
        XCTAssertThrowsError(try MuseFeatureSnapshot.validateAndBuild(
            manifestData: tampered.manifest,
            tracksData: tampered.tracks,
            vectorsData: tampered.vectors
        )) { error in
            XCTAssertEqual(error as? MuseFeatureValidationError, .digestMismatch("vectors.f32"))
        }

        let wrongDim = try packFixtures(
            entries: [("a", "Song A", "Artist A", 100, 0.5, validVec)],
            overrideDim: 512
        )
        XCTAssertThrowsError(try MuseFeatureSnapshot.validateAndBuild(
            manifestData: wrongDim.manifest,
            tracksData: wrongDim.tracks,
            vectorsData: wrongDim.vectors
        )) { error in
            XCTAssertEqual(error as? MuseFeatureValidationError, .unsupportedDimensions(512))
        }

        let zeroVec = [Float](repeating: 0, count: 200)
        let zeroPack = try packFixtures(
            entries: [("a", "Song A", "Artist A", 100, 0.5, zeroVec)]
        )
        XCTAssertThrowsError(try MuseFeatureSnapshot.validateAndBuild(
            manifestData: zeroPack.manifest,
            tracksData: zeroPack.tracks,
            vectorsData: zeroPack.vectors
        )) { error in
            XCTAssertEqual(error as? MuseFeatureValidationError, .invalidVectorData)
        }
    }

    // MARK: - 2. Benign Metadata Match vs Version Conflict Isolation

    func testTrustGuardAllowsBenignPunctuationAndRejectsRemixOrInstrumentalConflict() throws {
        let vec = makeVector(x0: 1, x1: 0)
        let pack = try packFixtures(entries: [
            ("q1", "break up with your girlfriend, i'm bored", "Ariana Grande", 110, 0.7, vec),
            ("q2", "off the table", "Ariana Grande; The Weeknd", 88, 0.5, vec),
            ("q3", "Anti-Hero", "Taylor Swift", 97, 0.6, vec),
            ("q4", "Beautiful World (Da Capo Version [Instrumental])", "宇多田ヒカル", 112, 0.5, vec),
            ("q5", "帆高、逃走～子供達の画策", "RADWIMPS", 104, 0.4, vec),
            ("q6", "013 我想重复播放一首歌 - 满舒克 42", "[Unknown Artist]", 187.5, 0.6, vec),
            ("q7", "Kodaline - Follow Your Fire (Syn Cole Remix)", "The Vibe Guide", 125, 0.8, vec),
            ("q8", "34+35", "Ariana Grande; Doja Cat; Megan Thee Stallion", 110, 0.7, vec),
            ("c1", "Love Story (Remix)", "Taylor Swift", 128, 0.8, vec),
            ("c2", "晴天 (Instrumental)", "周杰伦", 134, 0.4, vec),
            ("c3", "Completely Other Track", "Other Singer", 120, 0.5, vec),
            ("c4", "Blank Space", "Taylor Swift", 96, 0.7, vec),
        ])
        let snap = try MuseFeatureSnapshot.validateAndBuild(
            manifestData: pack.manifest,
            tracksData: pack.tracks,
            vectorsData: pack.vectors
        )

        XCTAssertNotNil(snap.trustedFeature(for: makeSong("q1", artist: "Ariana Grande", title: "break up with your girlfriend, i’m bored")))
        XCTAssertNotNil(snap.trustedFeature(for: makeSong("q2", artist: "Ariana Grande & The Weeknd", title: "off the table")))
        XCTAssertNotNil(snap.trustedFeature(for: makeSong("q3", artist: "Taylor Swift", title: "Anti‐Hero")))
        XCTAssertNotNil(snap.trustedFeature(for: makeSong("q4", artist: "宇多田ヒカル", title: "Beautiful World (Da Capo Version) (Instrumental)")))
        XCTAssertNotNil(snap.trustedFeature(for: makeSong("q5", artist: "RADWIMPS", title: "帆高、逃走〜子供達の画策")))
        XCTAssertNotNil(snap.trustedFeature(for: makeSong("q6", artist: "满舒克 / 42", title: "我想重复播放一首歌")))
        XCTAssertNotNil(snap.trustedFeature(for: makeSong("q7", artist: "Kodaline", title: "Follow Your Fire (Syn Cole Remix)")))
        XCTAssertNotNil(snap.trustedFeature(for: makeSong("q8", artist: "Ariana Grande feat. Doja Cat & Megan Thee Stallion", title: "34+35 (remix)")))

        XCTAssertNil(snap.trustedFeature(for: makeSong("c1", artist: "Taylor Swift", title: "Love Story")))
        XCTAssertNil(snap.trustedFeature(for: makeSong("c2", artist: "周杰伦", title: "晴天")))
        XCTAssertNil(snap.trustedFeature(for: makeSong("c3", artist: "周杰伦", title: "晴天")))
        XCTAssertNil(snap.trustedFeature(for: makeSong("c4", artist: "Taylor Swift", title: "Love Story")))
    }

    // MARK: - 3. Sync, Account Isolation, Failure Retention & Clear Cache

    func testStoreSyncsIsolatesByAccountPreservesPreviousOnFailureAndClears() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MuseStoreTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let transport = MockMuseTransport()
        let v1 = try packFixtures(
            entries: [("s1", "Cruel Summer", "Taylor Swift", 85.2, 0.8, makeVector(x0: 1, x1: 0))],
            snapshotID: "snap-v1"
        )
        transport.payloads["/api/v1/muse/manifest"] = (200, v1.manifest)
        transport.payloads["/api/v1/muse/tracks"] = (200, v1.tracks)
        transport.payloads["/api/v1/muse/vectors"] = (200, v1.vectors)

        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let store = MuseFeatureStore(rootDirectory: dir, transport: transport, defaults: defaults)
        let baseURL = URL(string: "http://192.168.31.125:8787")!

        let ok1 = await store.sync(baseURL: baseURL, token: "", account: "acct-A")
        XCTAssertTrue(ok1)
        XCTAssertEqual(store.currentSnapshot(for: "acct-A")?.snapshotID, "snap-v1")
        XCTAssertEqual(transport.callCount, 3)

        // Second sync with unchanged snapshotID skips downloading tracks & vectors
        let ok2 = await store.sync(baseURL: baseURL, token: "", account: "acct-A")
        XCTAssertTrue(ok2)
        XCTAssertEqual(transport.callCount, 4)

        // Corrupt next pack must fail without clobbering snap-v1
        let bad = try packFixtures(
            entries: [("s1", "Cruel Summer", "Taylor Swift", 85.2, 0.8, makeVector(x0: 1, x1: 0))],
            snapshotID: "snap-v2-bad",
            tamperDigest: true
        )
        transport.payloads["/api/v1/muse/manifest"] = (200, bad.manifest)
        transport.payloads["/api/v1/muse/tracks"] = (200, bad.tracks)
        transport.payloads["/api/v1/muse/vectors"] = (200, bad.vectors)
        let okBad = await store.sync(baseURL: baseURL, token: "", account: "acct-A")
        XCTAssertFalse(okBad)
        XCTAssertEqual(store.currentSnapshot(for: "acct-A")?.snapshotID, "snap-v1")

        // Account isolation: acct-B must not see acct-A's snapshot
        XCTAssertNil(store.currentSnapshot(for: "acct-B"))

        // Clear cache removes acct-A immediately
        store.clearCache(for: "acct-A")
        XCTAssertNil(store.currentSnapshot(for: "acct-A"))
    }

    // MARK: - 4. Fixed Composite V3 Formula (PRD T06)

    func testCompositeV3ScoreMatchesExactWeights() {
        let score = RadioContext.compositeV3Score(
            preference: 1.0,
            similarity: 0.8,
            recent: 0.6,
            tempoEnergy: 0.4,
            freshness: 0.2,
            timeOfDay: 0.0
        )
        XCTAssertEqual(score, 67.0, accuracy: 0.0001)
    }

    // MARK: - 5. Whole-Library Top-40 Acoustic Recall & V3 Ranking

    func testLocalV3WholeLibraryRecallPullsAcousticallySimilarUnplayedGemIntoTopPicks() throws {
        // 180 familiar fillers + 60 unplayed Pop fillers push the cross-genre unplayed `twin` past
        // local-v2's 180+40 candidate cutoff. Only local-v3's whole-library Top-40 acoustic recall
        // can discover `twin` and surface it near the top.
        let seed = makeSong("seed", artist: "Taylor Swift", title: "Cruel Summer", genre: "Pop")
        let twin = makeSong("twin", artist: "Dua Lipa", title: "Cool", genre: "Electronic")

        var catalog = [seed, twin]
        var behavior: [PlaybackBehaviorSummary] = []
        var entries: [(id: String, title: String, author: String, bpm: Double?, energyPct: Double?, vec: [Float])] = [
            ("seed", "Cruel Summer", "Taylor Swift", 85.2, 0.80, makeVector(x0: 1.0, x1: 0.0)),
            ("twin", "Cool", "Dua Lipa", 89.3, 0.82, makeVector(x0: 0.995, x1: 0.10)),
        ]

        func makeSpreadVector(seedProj: Float, axis: Int) -> [Float] {
            var v = [Float](repeating: 0, count: 200)
            v[0] = seedProj
            v[2 + (axis % 195)] = sqrt(max(0.01, 1.0 - seedProj * seedProj))
            let norm = sqrt(v.reduce(0) { $0 + $1 * $1 })
            return norm > 0 ? v.map { $0 / norm } : v
        }

        for i in 0..<180 {
            let s = makeSong("familiar-\(i)", artist: "Familiar \(i)", title: "Track \(i)", genre: "Rock")
            catalog.append(s)
            var summary = PlaybackBehaviorSummary(song: SubsonicClient.demo().makeNowPlayingSong(from: s))
            summary.playCount = 3
            summary.completionCount = 3
            summary.lastPlayedAt = now.addingTimeInterval(-10 * 86_400)
            behavior.append(summary)
            let proj = Float(-0.20 + 0.35 * Double(i) / 180.0)
            entries.append(("familiar-\(i)", "Track \(i)", "Familiar \(i)", 168.0, 0.15, makeSpreadVector(seedProj: proj, axis: i)))
        }

        for i in 0..<60 {
            // Same genre as seed ("Pop") so these 60 unplayed tracks outrank Electronic `twin` in local-v2
            // and saturate the 40-track discovery cutoff before `twin`.
            let s = makeSong("unplayed-\(i)", artist: "Unplayed \(i)", title: "Pop Track \(i)", genre: "Pop")
            catalog.append(s)
            let proj = Float(-0.15 + 0.25 * Double(i) / 60.0)
            entries.append(("unplayed-\(i)", "Pop Track \(i)", "Unplayed \(i)", 155.0, 0.22, makeSpreadVector(seedProj: proj, axis: 100 + i)))
        }

        let pack = try packFixtures(entries: entries)
        let snap = try MuseFeatureSnapshot.validateAndBuild(
            manifestData: pack.manifest,
            tracksData: pack.tracks,
            vectorsData: pack.vectors
        )

        let seedNow = SubsonicClient.demo().makeNowPlayingSong(from: seed)

        // Control: local-v2 (without acoustic snapshot) cannot see `twin` past the 180+40 cutoff.
        let v2Picks = PersonalizedRecommendationEngine.recommend(
            songs: catalog,
            behavior: behavior,
            favorites: [],
            radio: RadioContext(seed: seedNow, recent: [], avoidIDs: [], museSnapshot: nil, salt: 42),
            now: now,
            limit: 6
        )
        XCTAssertFalse(v2Picks.map(\.id).contains("twin"))

        // Treatment: local-v3 pulls `twin` via whole-library acoustic recall and ranks it in the top picks.
        let v3Picks = PersonalizedRecommendationEngine.recommend(
            songs: catalog,
            behavior: behavior,
            favorites: [],
            radio: RadioContext(seed: seedNow, recent: [], avoidIDs: [], museSnapshot: snap, salt: 42),
            now: now,
            limit: 6
        )
        XCTAssertTrue(v3Picks.map(\.id).contains("twin"))
        XCTAssertLessThanOrEqual(v3Picks.firstIndex(where: { $0.id == "twin" }) ?? 99, 3)
    }

    // MARK: - 6. Fallback to local-v2 When No Acoustic Data Available

    func testNilOrUnmatchedSnapshotProducesIdenticalOrderToLocalV2() throws {
        let seed = makeSong("seed", artist: "A", title: "Seed", genre: "Pop", bpm: 100)
        let c1 = makeSong("c1", artist: "B", title: "One", genre: "Pop", bpm: 105)
        let c2 = makeSong("c2", artist: "C", title: "Two", genre: "Rock", bpm: 160)
        let c3 = makeSong("c3", artist: "D", title: "Three", genre: "Pop", bpm: 96)
        let seedNow = SubsonicClient.demo().makeNowPlayingSong(from: seed)

        let v2 = PersonalizedRecommendationEngine.recommend(
            songs: [seed, c1, c2, c3],
            behavior: [],
            favorites: [c1],
            radio: RadioContext(seed: seedNow, recent: [], avoidIDs: [], museSnapshot: nil, salt: 9),
            now: now,
            limit: 5
        ).map(\.id)

        // Snapshot containing only unrelated song IDs must fall back cleanly to exact local-v2 output
        let unrelatedPack = try packFixtures(entries: [
            ("other-id", "Unrelated", "Nobody", 120, 0.5, makeVector(x0: 1, x1: 0))
        ])
        let unrelatedSnap = try MuseFeatureSnapshot.validateAndBuild(
            manifestData: unrelatedPack.manifest,
            tracksData: unrelatedPack.tracks,
            vectorsData: unrelatedPack.vectors
        )
        let fallback = PersonalizedRecommendationEngine.recommend(
            songs: [seed, c1, c2, c3],
            behavior: [],
            favorites: [c1],
            radio: RadioContext(seed: seedNow, recent: [], avoidIDs: [], museSnapshot: unrelatedSnap, salt: 9),
            now: now,
            limit: 5
        ).map(\.id)

        XCTAssertEqual(fallback, v2)
    }
}
