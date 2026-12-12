import Foundation
import XCTest
@testable import NaviLyrics

final class V06FeaturesTests: XCTestCase {
    // MARK: 1. Listening Recap Aggregation & Personality Classification

    func testListeningRecapComputesHourlyDistributionTopSongsAndLateNightPersonality() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 23, minute: 30))!
        let night1 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 23, minute: 10))!
        let night2 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 1, minute: 15))!
        let oldSession = calendar.date(from: DateComponents(year: 2026, month: 10, day: 1, hour: 9, minute: 0))!

        let sessions = [
            ListeningSessionRecord(
                startedAt: night1,
                endedAt: night1.addingTimeInterval(200),
                songID: "s1",
                title: "Blinding Lights",
                artist: "The Weeknd",
                album: "After Hours",
                durationSeconds: 200,
                playedSeconds: 196,
                sourceContext: .album,
                wasSkipped: false,
                wasCompleted: true,
                networkType: "wifi",
                crossfadeUsed: true,
                calendar: calendar
            ),
            ListeningSessionRecord(
                startedAt: night2,
                endedAt: night2.addingTimeInterval(220),
                songID: "s2",
                title: "Out of Time",
                artist: "The Weeknd",
                album: "Dawn FM",
                durationSeconds: 220,
                playedSeconds: 210,
                sourceContext: .homeRecommend,
                wasSkipped: false,
                wasCompleted: true,
                networkType: "wifi",
                crossfadeUsed: true,
                calendar: calendar
            ),
            // Outside 7-day window -> excluded from weekly recap
            ListeningSessionRecord(
                startedAt: oldSession,
                endedAt: oldSession.addingTimeInterval(240),
                songID: "s3",
                title: "晴天",
                artist: "周杰伦",
                album: "叶惠美",
                durationSeconds: 240,
                playedSeconds: 240,
                sourceContext: .album,
                wasSkipped: false,
                wasCompleted: true,
                networkType: "wifi",
                crossfadeUsed: false,
                calendar: calendar
            ),
        ]

        let weekly = ListeningRecapEngine.buildRecap(
            period: .weekly,
            sessions: sessions,
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(weekly.totalSessions, 2)
        XCTAssertEqual(weekly.uniqueSongCount, 2)
        XCTAssertEqual(weekly.uniqueArtistCount, 1)
        XCTAssertEqual(weekly.dominantSlot, .lateNight)
        XCTAssertEqual(weekly.hourlyCounts[23], 1)
        XCTAssertEqual(weekly.hourlyCounts[1], 1)
        XCTAssertEqual(weekly.topArtists.first?.name, "The Weeknd")
        XCTAssertEqual(weekly.personalityTitle, "深夜沉浸派")
    }

    // MARK: 2. Time-of-Day Aware Recommendations Boost

    func testTimeOfDayAffinityProfileBoostsSlotPreferredArtistInRecommendations() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 23, minute: 0))!
        let night = calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 23, minute: 0))!
        let morning = calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 8, minute: 0))!

        let sessions = [
            ListeningSessionRecord(
                startedAt: night,
                endedAt: night.addingTimeInterval(210),
                songID: "night-seed",
                title: "After Hours",
                artist: "The Weeknd",
                album: "After Hours",
                durationSeconds: 210,
                playedSeconds: 210,
                sourceContext: .album,
                wasSkipped: false,
                wasCompleted: true,
                networkType: "wifi",
                crossfadeUsed: false,
                calendar: calendar
            ),
            ListeningSessionRecord(
                startedAt: morning,
                endedAt: morning.addingTimeInterval(200),
                songID: "morning-seed",
                title: "Cruel Summer",
                artist: "Taylor Swift",
                album: "Lover",
                durationSeconds: 200,
                playedSeconds: 200,
                sourceContext: .album,
                wasSkipped: false,
                wasCompleted: true,
                networkType: "wifi",
                crossfadeUsed: false,
                calendar: calendar
            ),
        ]

        let lateNightProfile = ListeningRecapEngine.buildTimeOfDayProfile(
            sessions: sessions,
            for: .lateNight,
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(lateNightProfile.artistAffinities["The Weeknd"], 1.0)
        XCTAssertNil(lateNightProfile.artistAffinities["Taylor Swift"])

        let catalog = [
            SubsonicSong(id: "w1", title: "Save Your Tears", artist: "The Weeknd", album: "After Hours", duration: 215, suffix: "flac", bitRate: 900, coverArt: nil, isStarred: false),
            SubsonicSong(id: "t1", title: "Lover", artist: "Taylor Swift", album: "Lover", duration: 221, suffix: "flac", bitRate: 900, coverArt: nil, isStarred: false),
        ]

        let recs = PersonalizedRecommendationEngine.recommend(
            songs: catalog,
            behavior: [],
            favorites: [],
            timeOfDayProfile: lateNightProfile,
            now: now,
            limit: 4
        )
        XCTAssertEqual(recs.first?.song.id, "w1")
        XCTAssertEqual(recs.first?.reason, .timeOfDayArtist(.lateNight, "The Weeknd"))
        XCTAssertEqual(recs.first?.reason.title, "你在深夜常听 The Weeknd")
    }

    // MARK: 3. DeepSeek Mood Playlist & Smart Radio Strict NAS Catalog Validation

    func testMoodPlaylistAndSmartRadioRejectHallucinatedIDsAndPreserveValidSongs() throws {
        let catalog = [
            SubsonicSong(id: "id-1", title: "Blinding Lights", artist: "The Weeknd", album: "After Hours", duration: 200, suffix: "flac", bitRate: 900, coverArt: nil, isStarred: false),
            SubsonicSong(id: "id-2", title: "黑色柳丁", artist: "陶喆", album: "黑色柳丁", duration: 250, suffix: "flac", bitRate: 900, coverArt: nil, isStarred: false),
            SubsonicSong(id: "id-3", title: "恋人", artist: "李荣浩", album: "黑马", duration: 230, suffix: "flac", bitRate: 900, coverArt: nil, isStarred: false),
        ]

        let moodJSON = """
        ```json
        {
          "name": "深夜微醺律动",
          "note": "合成器与温暖人声交织的午夜歌单。",
          "tracks": [
            {"id": "id-1", "reason": "复古合成器点亮夜色"},
            {"id": "hallucinated-999", "reason": "不存在的歌"},
            {"id": "id-2", "reason": "情绪张力十足"},
            {"id": "id-1", "reason": "重复 ID 应去重"}
          ]
        }
        ```
        """
        let playlist = try DeepSeekCreativeService.parseMoodPlaylist(
            rawContent: moodJSON,
            catalog: catalog
        )
        XCTAssertEqual(playlist.suggestedName, "深夜微醺律动")
        XCTAssertEqual(playlist.tracks.map(\.song.id), ["id-1", "id-2"])

        let radioJSON = #"{"ids":["id-3","fake-id","id-2","id-3"]}"#
        let radio = try DeepSeekCreativeService.parseSmartRadio(
            rawContent: radioJSON,
            catalog: catalog
        )
        XCTAssertEqual(radio.map(\.id), ["id-3", "id-2"])
    }

    // MARK: 4. Persistent Archive Survives NAS Upload Queue Clear

    @MainActor
    func testArchivedListeningSessionsPersistAfterPendingQueueUploadClears() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NaviLyrics-V06Archive-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let suite = "NaviLyrics.V06Archive.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AnalyticsEventStore(storageDirectory: tempDir, defaults: defaults)
        let now = Date()
        store.recordListeningSession(
            ListeningSessionRecord(
                startedAt: now.addingTimeInterval(-180),
                endedAt: now,
                songID: "track-keep",
                title: "Melody",
                artist: "陶喆",
                album: "黑色柳丁",
                durationSeconds: 200,
                playedSeconds: 180,
                sourceContext: .album,
                wasSkipped: false,
                wasCompleted: true,
                networkType: "wifi",
                crossfadeUsed: false
            )
        )
        let batch = store.makeUploadBatch(trigger: "auto_background")
        store.markUploaded(batch: batch)

        XCTAssertEqual(store.pendingListeningSessions.count, 0)
        XCTAssertEqual(store.archivedListeningSessions.count, 1)

        // Reload from disk in a fresh store instance -> archive survives!
        let reloaded = AnalyticsEventStore(storageDirectory: tempDir, defaults: defaults)
        XCTAssertEqual(reloaded.archivedListeningSessions.count, 1)
        XCTAssertEqual(reloaded.archivedListeningSessions.first?.songID, "track-keep")
    }

    // MARK: 5. Cross-IP History & Behavior Merge + Track Issue Flagging

    @MainActor
    func testCrossIPAccountMergeCombinesPlayCountsAndClearsAlternateBucket() {
        let suite = "NaviLyrics.V06Merge.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let lanKey = LibraryIdentity.account(serverURL: "http://192.168.31.125:4533", username: "makeapp")
        let tsKey = LibraryIdentity.account(serverURL: "http://100.124.22.25:4533", username: "makeapp")

        let history = ListeningHistoryStore(defaults: defaults)
        let behavior = PlaybackBehaviorStore(defaults: defaults)

        let oldDate = Date(timeIntervalSince1970: 1_700_000_000)
        let newDate = Date(timeIntervalSince1970: 1_700_100_000)
        let songShared = NowPlayingSong(
            id: "song-shared",
            title: "山丘",
            artist: "李宗盛",
            album: "李宗盛经典金曲",
            duration: 380,
            streamURL: URL(string: "http://192.168.31.125:4533/rest/stream.view?id=song-shared")!,
            artworkURL: nil
        )
        let songOldOnly = NowPlayingSong(
            id: "song-lan-only",
            title: "凡人歌",
            artist: "李宗盛",
            album: "李宗盛经典金曲",
            duration: 230,
            streamURL: URL(string: "http://192.168.31.125:4533/rest/stream.view?id=song-lan-only")!,
            artworkURL: nil
        )

        // Recorded earlier under LAN IP
        history.record(PlaybackHistoryEvent(song: songShared, playedAt: oldDate, kind: .qualified), for: lanKey)
        history.record(PlaybackHistoryEvent(song: songOldOnly, playedAt: oldDate, kind: .qualified), for: lanKey)
        behavior.record(PlaybackHistoryEvent(song: songShared, playedAt: oldDate, kind: .qualified), for: lanKey)
        behavior.record(PlaybackHistoryEvent(song: songOldOnly, playedAt: oldDate, kind: .completed), for: lanKey)

        // Recorded later under Tailscale IP
        history.record(PlaybackHistoryEvent(song: songShared, playedAt: newDate, kind: .qualified), for: tsKey)
        behavior.record(PlaybackHistoryEvent(song: songShared, playedAt: newDate, kind: .qualified), for: tsKey)

        XCTAssertEqual(history.items.count, 1)
        XCTAssertEqual(history.otherStoredAccountsItemCount, 2)

        let mergedCount = history.mergeAlternateAccount(from: lanKey, into: tsKey)
        let mergedBehavior = behavior.mergeAlternateAccount(from: lanKey, into: tsKey)
        XCTAssertEqual(mergedCount, 2)
        XCTAssertEqual(mergedBehavior, 2)
        XCTAssertEqual(history.items.count, 2)
        XCTAssertEqual(history.otherStoredAccountsItemCount, 0)

        let mergedShared = history.items.first { $0.id == "song-shared" }
        XCTAssertEqual(mergedShared?.playCount, 2)
        XCTAssertEqual(mergedShared?.lastPlayedAt, newDate)
        XCTAssertNotNil(history.items.first { $0.id == "song-lan-only" })
        XCTAssertEqual(behavior.items.first { $0.id == "song-shared" }?.playCount, 2)
        XCTAssertEqual(behavior.items.first { $0.id == "song-lan-only" }?.completionCount, 1)

        // Verify track issue flag properties payload
        let flag = FlaggableTrack(song: songOldOnly, progress: 83.4)
        let props = flag.buildEventProperties(category: .lyrics, note: "内嵌空白歌词")
        XCTAssertEqual(props["songID"], "song-lan-only")
        XCTAssertEqual(props["issueType"], "lyrics_error")
        XCTAssertEqual(props["progressSeconds"], "83.4")
        XCTAssertEqual(props["note"], "内嵌空白歌词")
    }

    @MainActor
    func testRecapMergesMorningSessionsWithLastNightHistoryWithoutDroppingOrDoubleCounting() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 11, minute: 30))!
        let lastNight = calendar.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 3, minute: 45))!
        let thisMorning = calendar.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 10, minute: 15))!

        let morningSessions = [
            ListeningSessionRecord(
                startedAt: thisMorning,
                endedAt: thisMorning.addingTimeInterval(200),
                songID: "song-both",
                title: "After Hours",
                artist: "The Weeknd",
                album: "After Hours",
                durationSeconds: 200,
                playedSeconds: 200,
                sourceContext: .album,
                wasSkipped: false,
                wasCompleted: true,
                networkType: "wifi",
                crossfadeUsed: false,
                calendar: calendar
            ),
        ]
        let historyItems = [
            // Played 3 times total (2 last night + 1 this morning) -> only +2 missing added
            ListeningHistoryItem(
                id: "song-both",
                title: "After Hours",
                artist: "The Weeknd",
                album: "After Hours",
                duration: 200,
                artworkIdentifier: nil,
                lastPlayedAt: thisMorning,
                playCount: 3
            ),
            // Played only last night (before v0.6 session archive existed) -> all 4 preserved!
            ListeningHistoryItem(
                id: "song-night-only",
                title: "Blinding Lights",
                artist: "The Weeknd",
                album: "After Hours",
                duration: 200,
                artworkIdentifier: nil,
                lastPlayedAt: lastNight,
                playCount: 4
            ),
        ]

        let recap = ListeningRecapEngine.buildRecap(
            period: .weekly,
            sessions: morningSessions,
            fallbackHistory: historyItems,
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(recap.totalSessions, 7) // 1 morning + 2 missing + 4 night = 7 (not 8, not 1!)
        XCTAssertEqual(recap.uniqueSongCount, 2)
        XCTAssertEqual(recap.hourlyCounts[3], 4)
        XCTAssertEqual(recap.hourlyCounts[10], 3)
        XCTAssertEqual(recap.topSongs.first?.id, "song-night-only")
        XCTAssertEqual(recap.topSongs.first?.playCount, 4)
    }
}
