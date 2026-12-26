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
        let baseURL = URL(string: "http://192.168.1.10:8787")!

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

    // MARK: - 7. Rich Features: CLAP-512 Dual-Vector Fusion, 6D Vibes & Harmonic Key

    func testClapDualVectorSyncAndBlendedSimilarity() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MuseClapTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func makeClap(_ x0: Float, _ x1: Float) -> [Float] {
            var v = [Float](repeating: 0, count: 512)
            v[0] = x0
            v[1] = x1
            let n = sqrt(x0 * x0 + x1 * x1)
            if n > 0 { v[0] /= n; v[1] /= n }
            return v
        }

        let tA = MuseTrackFeature(
            id: "a", row: 0, title: "Night", author: "Singer A", album: "Alb",
            bpm: 90, energy: 0.15, energyPct: 0.2, mood: ["pop"],
            key: "C",
            moodScores: ["pop": 0.8, "chill": 0.7],
            vibes: MuseTrackVibes(danceable: 0.40, aggressive: 0.20, happy: 0.45, party: 0.25, relaxed: 0.82, sad: 0.62),
            clapRow: 0,
            mapXY: [-0.5, 0.2]
        )
        let tB = MuseTrackFeature(
            id: "b", row: 1, title: "Moon", author: "Singer B", album: "Alb",
            bpm: 92, energy: 0.18, energyPct: 0.24, mood: ["pop"],
            key: "G",
            vibes: MuseTrackVibes(danceable: 0.44, aggressive: 0.22, happy: 0.48, party: 0.28, relaxed: 0.80, sad: 0.58),
            clapRow: 1
        )
        let tC = MuseTrackFeature(
            id: "c", row: 2, title: "Club", author: "Singer C", album: "Alb",
            bpm: 128, energy: 0.35, energyPct: 0.92, mood: ["pop"],
            key: "F#",
            vibes: MuseTrackVibes(danceable: 0.90, aggressive: 0.78, happy: 0.80, party: 0.92, relaxed: 0.18, sad: 0.15),
            clapRow: 2
        )
        let tracksData = try JSONEncoder().encode([tA, tB, tC])

        func encodeFloats(_ rows: [[Float]]) -> Data {
            var out = Data()
            for row in rows {
                for f in row {
                    var bits = f.bitPattern.littleEndian
                    withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
                }
            }
            return out
        }

        // Musicnn thinks C is slightly closer to A, while CLAP strongly matches B to A.
        let vectorsData = encodeFloats([
            makeVector(x0: 1.0, x1: 0.0),
            makeVector(x0: 0.6, x1: 0.8),
            makeVector(x0: 0.85, x1: 0.52),
        ])
        let clapData = encodeFloats([
            makeClap(1.0, 0.0),
            makeClap(0.99, 0.14),
            makeClap(0.0, 1.0),
        ])

        let manifest = MusePackManifest(
            status: "ok",
            schemaVersion: 1,
            snapshotID: "snap-clap-1",
            generatedAt: "2026-12-26T01:40:00Z",
            modelID: "musicnn-200",
            dimensions: 200,
            trackCount: 3,
            sourceFile: "rich.sql",
            files: MusePackFiles(
                tracks: MusePackFileDigest(path: "/api/v1/muse/tracks", bytes: tracksData.count, sha256: MuseFeatureSnapshot.sha256Hex(tracksData)),
                vectors: MusePackFileDigest(path: "/api/v1/muse/vectors", bytes: vectorsData.count, sha256: MuseFeatureSnapshot.sha256Hex(vectorsData)),
                clap: MusePackClapDigest(path: "/api/v1/muse/clap", bytes: clapData.count, sha256: MuseFeatureSnapshot.sha256Hex(clapData), dimensions: 512, count: 3, modelID: "clap-512")
            )
        )
        let manifestData = try JSONEncoder().encode(manifest)

        let transport = MockMuseTransport()
        transport.payloads["/api/v1/muse/manifest"] = (200, manifestData)
        transport.payloads["/api/v1/muse/tracks"] = (200, tracksData)
        transport.payloads["/api/v1/muse/vectors"] = (200, vectorsData)
        transport.payloads["/api/v1/muse/clap"] = (200, clapData)

        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let store = MuseFeatureStore(rootDirectory: dir, transport: transport, defaults: defaults)
        let ok = await store.sync(baseURL: URL(string: "http://192.168.1.10:8787")!, token: "", account: "acct-clap")
        XCTAssertTrue(ok)
        let snap = try XCTUnwrap(store.currentSnapshot(for: "acct-clap"))
        XCTAssertTrue(snap.hasClapVectors)

        let simAB = try XCTUnwrap(snap.cosineSimilarity(from: tA, to: tB))
        let simAC = try XCTUnwrap(snap.cosineSimilarity(from: tA, to: tC))
        XCTAssertGreaterThan(simAB, simAC)

        // Verify 6D vibes improve Chill & Energy steering separation and anti-whiplash cohesion
        let chillB = try XCTUnwrap(RadioContext.chillFit(bpm: tB.bpm, energyPct: tB.energyPct, moods: tB.mood, vibes: tB.vibes))
        let chillC = try XCTUnwrap(RadioContext.chillFit(bpm: tC.bpm, energyPct: tC.energyPct, moods: tC.mood, vibes: tC.vibes))
        XCTAssertGreaterThan(chillB, chillC + 0.4)

        let energyC = try XCTUnwrap(RadioContext.energyFit(bpm: tC.bpm, energyPct: tC.energyPct, moods: tC.mood, vibes: tC.vibes))
        let energyB = try XCTUnwrap(RadioContext.energyFit(bpm: tB.bpm, energyPct: tB.energyPct, moods: tB.mood, vibes: tB.vibes))
        XCTAssertGreaterThan(energyC, energyB + 0.4)

        let vibeBonusSame = RadioContext.vibeCohesionBonus(last: tA.vibes, seed: tA.vibes, candidate: tB.vibes, steerMode: .flow)
        let vibeBonusClash = RadioContext.vibeCohesionBonus(last: tA.vibes, seed: tA.vibes, candidate: tC.vibes, steerMode: .flow)
        XCTAssertGreaterThan(vibeBonusSame, vibeBonusClash + 4.0)

        // Verify circle-of-fifths harmonic distance & bonus
        XCTAssertEqual(MuseFeatureSnapshot.harmonicDistance(from: "C", to: "C"), 0)
        XCTAssertEqual(MuseFeatureSnapshot.harmonicDistance(from: "C", to: "G"), 1)
        XCTAssertEqual(MuseFeatureSnapshot.harmonicDistance(from: "C", to: "F#"), 6)
        XCTAssertGreaterThan(RadioContext.harmonicKeyBonus(lastKey: "C", candidateKey: "G"), 2.0)
        XCTAssertEqual(RadioContext.harmonicKeyBonus(lastKey: "C", candidateKey: "F#"), 0.0)
    }

    func testCalibratedVibesSeparateCompressedAudioMuseDistribution() throws {
        // Real AudioMuse CLAP vibes cluster tightly around [0.58, 0.70].
        // Verify rank-percentile calibration restores true Chill/Energy & anti-whiplash separation.
        var tracksByID: [String: MuseTrackFeature] = [:]
        var vectors: [Float] = []
        let unitVec = makeVector(x0: 1.0, x1: 0.0)

        for i in 0..<24 {
            let frac = Double(i) / 23.0
            let id = "t\(i)"
            let vibes = MuseTrackVibes(
                danceable: 0.60 + 0.10 * frac,
                aggressive: 0.58 + 0.09 * frac,
                happy: 0.60 + 0.08 * frac,
                party: 0.58 + 0.12 * frac,
                relaxed: 0.70 - 0.12 * frac,
                sad: 0.68 - 0.10 * frac
            )
            tracksByID[id] = MuseTrackFeature(
                id: id, row: i, title: "Track \(i)", author: "Artist \(i)", album: "Alb",
                bpm: 105, energy: 0.2, energyPct: 0.5, mood: ["pop"],
                vibes: vibes
            )
            vectors.append(contentsOf: unitVec)
        }

        let snap = MuseFeatureSnapshot(
            snapshotID: "cal-test",
            generatedAt: "2026-12-26T00:40:00Z",
            dimensions: 200,
            tracksByID: tracksByID,
            vectors: vectors
        )

        let calm0 = try XCTUnwrap(tracksByID["t0"])
        let calm1 = try XCTUnwrap(tracksByID["t1"])
        let club23 = try XCTUnwrap(tracksByID["t23"])

        let calCalm0 = try XCTUnwrap(snap.calibratedVibes(for: calm0))
        let calCalm1 = try XCTUnwrap(snap.calibratedVibes(for: calm1))
        let calClub23 = try XCTUnwrap(snap.calibratedVibes(for: club23))

        let bonusSame = RadioContext.vibeCohesionBonus(
            last: calCalm0, seed: calCalm0, candidate: calCalm1, steerMode: .flow
        )
        let bonusClash = RadioContext.vibeCohesionBonus(
            last: calCalm0, seed: calCalm0, candidate: calClub23, steerMode: .flow
        )
        XCTAssertGreaterThan(bonusSame, 4.0)
        XCTAssertLessThan(bonusClash, -5.0)

        let chillCalm = try XCTUnwrap(RadioContext.chillFit(bpm: 105, energyPct: 0.5, moods: nil, vibes: calCalm0))
        let chillClub = try XCTUnwrap(RadioContext.chillFit(bpm: 105, energyPct: 0.5, moods: nil, vibes: calClub23))
        XCTAssertGreaterThan(chillCalm - chillClub, 0.35)
    }
}
