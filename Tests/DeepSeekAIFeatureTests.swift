import Foundation
import XCTest
@testable import NaviLyrics

final class DeepSeekAIFeatureTests: XCTestCase {
    @MainActor
    private final class MemoryCredentialStore: PasswordCredentialStore {
        var value: String?
        func load() -> String? { value }
        func save(_ password: String) -> Bool {
            value = password
            return true
        }
        func delete() { value = nil }
    }

    private nonisolated final class StubAIService: AIMusicService, @unchecked Sendable {
        var translationsToReturn: [Int: String] = [:]
        var insightToReturn: AIMusicInsight?
        var errorToThrow: Error?

        func testConnection(configuration: AIConfiguration) async throws {
            if let errorToThrow { throw errorToThrow }
        }

        func translateLyrics(
            song: NowPlayingSong,
            lines: [LyricLine],
            configuration: AIConfiguration
        ) async throws -> [Int: String] {
            if let errorToThrow { throw errorToThrow }
            return translationsToReturn
        }

        func generateInsight(
            for target: AIMusicInsightTarget,
            configuration: AIConfiguration
        ) async throws -> AIMusicInsight {
            if let errorToThrow { throw errorToThrow }
            return insightToReturn ?? AIMusicInsight(
                objectiveNotes: "客观测试",
                subjectiveNotes: "主观测试",
                listeningMood: "夜晚独处",
                tags: ["流行"],
                generatedAt: Date()
            )
        }
    }

    private nonisolated final class StaticSubsonicTransport: SubsonicTransport, @unchecked Sendable {
        let handler: @Sendable (URLRequest) throws -> [String: Any]

        init(handler: @escaping @Sendable (URLRequest) throws -> [String: Any]) {
            self.handler = handler
        }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let payload = try handler(request)
            let data = try JSONSerialization.data(
                withJSONObject: ["subsonic-response": payload]
            )
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (data, response)
        }
    }

    func testEnhancedLRCBracketInlineTimestampsParsedIntoSyllables() async throws {
        let rawLRC = """
        [00:35.00]爱[00:35.67]你[00:36.36]我[00:36.54]穿[00:36.79]上[00:37.04]迷[00:37.25]彩[00:37.43]
        [00:38.00]下[00:38.40]一[00:38.80]句[00:39.20]
        """

        let parsed = LyricParser.parseLRC(rawLRC)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].text, "爱你我穿上迷彩")
        XCTAssertFalse(parsed[0].text.contains("["))
        XCTAssertTrue(parsed[0].isSyllableSynced)
        XCTAssertEqual(parsed[0].syllables.map(\.text), ["爱", "你", "我", "穿", "上", "迷", "彩"])
        XCTAssertEqual(parsed[0].syllables[0].startTime, 35.00, accuracy: 0.01)
        XCTAssertEqual(parsed[0].syllables[0].endTime, 35.67, accuracy: 0.01)
        XCTAssertEqual(parsed[0].syllables[6].startTime, 37.25, accuracy: 0.01)
        XCTAssertEqual(parsed[0].syllables[6].endTime, 37.43, accuracy: 0.01)

        // Also verify Navidrome structuredLyrics `line.value` carrying inline Enhanced LRC tags.
        let structured = SubsonicStructuredLyrics(
            displayArtist: "Artist",
            displayTitle: "Song",
            lang: "zho",
            kind: "main",
            synced: true,
            line: [
                SubsonicStructuredLyricLine(
                    start: 35_000,
                    value: "爱[00:35.67]你[00:36.36]我[00:36.54]穿[00:36.79]上[00:37.04]迷[00:37.25]彩[00:37.43]"
                ),
            ],
            cueLine: nil
        )
        let built = try await NaviLyricsStore.buildLyrics(
            from: .structured([structured]),
            songDuration: 200
        )
        XCTAssertEqual(built.count, 1)
        XCTAssertEqual(built[0].text, "爱你我穿上迷彩")
        XCTAssertEqual(built[0].syllables.count, 7)
    }

    func testEnhancedLRCAngleBracketInlineTimestampsParsedIntoSyllables() {
        let rawLRC = "[00:12.00]<00:12.00>City <00:12.50>lights <00:13.20>fade"
        let parsed = LyricParser.parseLRC(rawLRC)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0].text, "City lights fade")
        XCTAssertTrue(parsed[0].isSyllableSynced)
        XCTAssertEqual(parsed[0].syllables.map(\.text), ["City ", "lights ", "fade"])
        XCTAssertEqual(parsed[0].syllables[0].startTime, 12.00, accuracy: 0.01)
        XCTAssertEqual(parsed[0].syllables[0].endTime, 12.50, accuracy: 0.01)
        XCTAssertEqual(parsed[0].syllables[1].startTime, 12.50, accuracy: 0.01)
        XCTAssertEqual(parsed[0].syllables[1].endTime, 13.20, accuracy: 0.01)
    }

    func testDeepSeekNeedsChineseTranslationDetection() {
        let englishLines = [
            LyricLine(time: 1, text: "The best people in life are free"),
            LyricLine(time: 5, text: "We are too busy dancing to get knocked off our feet"),
        ]
        XCTAssertTrue(DeepSeekService.needsChineseTranslation(lines: englishLines))

        let alreadyTranslated = [
            LyricLine(
                time: 1,
                text: "The best people in life are free",
                translation: "佼佼者从来来去自由"
            ),
            LyricLine(time: 5, text: "We are too busy dancing"),
        ]
        XCTAssertFalse(DeepSeekService.needsChineseTranslation(lines: alreadyTranslated))

        let chineseLines = [
            LyricLine(time: 1, text: "爱你我穿上迷彩走向远方的星空"),
            LyricLine(time: 5, text: "在夜色里听见风吹过熟悉街口"),
        ]
        XCTAssertFalse(DeepSeekService.needsChineseTranslation(lines: chineseLines))
    }

    func testDeepSeekTranslateLyricsRequestAndFencedJSONParsing() async throws {
        let config = AIConfiguration(
            baseURL: AIConfiguration.defaultBaseURL,
            model: AIConfiguration.defaultModel,
            apiKey: "test-key-123"
        )
        let song = NowPlayingSong(
            id: "s1",
            title: "New Romantics",
            artist: "Taylor Swift",
            album: "1989",
            duration: 230,
            streamURL: URL(string: "https://music.example.com/stream/s1")!,
            artworkURL: nil
        )
        let lines = [
            LyricLine(time: 10, text: "The best people in life are free"),
            LyricLine(time: 14, text: "Heartbreak is the national anthem"),
        ]

        let service = DeepSeekService { request in
            XCTAssertEqual(
                request.url?.absoluteString,
                "https://api.deepseek.com/chat/completions"
            )
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer test-key-123"
            )
            let bodyJSON = try XCTUnwrap(
                request.httpBody.flatMap {
                    try JSONSerialization.jsonObject(with: $0) as? [String: Any]
                }
            )
            XCTAssertEqual(bodyJSON["model"] as? String, "deepseek-flash")
            let thinking = bodyJSON["thinking"] as? [String: String]
            XCTAssertEqual(thinking?["type"], "disabled")
            let content = """
            ```json
            {"translations":[{"index":0,"zh":"生命中最棒的人皆自在如风"},{"index":1,"zh":"心碎不过是我们的国歌"}]}
            ```
            """
            let responseBody: [String: Any] = [
                "choices": [
                    ["message": ["content": content]],
                ],
            ]
            let data = try JSONSerialization.data(withJSONObject: responseBody)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (data, response)
        }

        let translated = try await service.translateLyrics(
            song: song,
            lines: lines,
            configuration: config
        )
        XCTAssertEqual(translated[0], "生命中最棒的人皆自在如风")
        XCTAssertEqual(translated[1], "心碎不过是我们的国歌")
    }

    @MainActor
    func testNaviLyricsStoreAITranslationPreservesSyllablesAndPersistsToDiskCache() async throws {
        NaviLyricsStore.clearSharedCache()
        defer { NaviLyricsStore.clearSharedCache() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NaviLyrics-AI-Lyrics-\(UUID().uuidString)", isDirectory: true)
        let diskCache = LyricsDiskCache(rootDirectory: tempDir)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let transport = StaticSubsonicTransport { request in
            if request.url!.path.contains("getLyricsBySongId") {
                return [
                    "status": "ok",
                    "lyricsList": [
                        "structuredLyrics": [[
                            "kind": "main",
                            "synced": true,
                            "line": [
                                [
                                    "start": 10_000,
                                    "value": "<00:10.00>City <00:10.60>lights <00:11.20>fade",
                                ],
                                [
                                    "start": 15_000,
                                    "value": "<00:15.00>Hold <00:15.50>my <00:16.00>hand",
                                ],
                            ],
                        ]],
                    ],
                ]
            }
            return ["status": "ok"]
        }

        let aiStub = StubAIService()
        aiStub.translationsToReturn = [
            0: "城市的灯火渐渐褪去",
            1: "请紧握我的双手",
        ]

        let client = SubsonicClient(
            baseURL: URL(string: "https://music.example.com")!,
            username: "listener",
            password: "secret",
            transport: transport
        )
        let song = NowPlayingSong(
            id: "ai-song-1",
            title: "City Lights",
            artist: "Midnight",
            album: "Drive",
            duration: 180,
            streamURL: URL(string: "https://music.example.com/stream/ai-song-1")!,
            artworkURL: nil
        )
        let config = AIConfiguration(
            baseURL: AIConfiguration.defaultBaseURL,
            model: AIConfiguration.defaultModel,
            apiKey: "dummy-key"
        )

        let store = NaviLyricsStore(
            client: client,
            allowsExternalFallback: false,
            externalProvider: nil,
            diskCache: diskCache,
            aiService: aiStub
        )
        await store.load(for: song)
        XCTAssertEqual(store.lyrics.count, 2)
        XCTAssertTrue(store.lyrics[0].isSyllableSynced)
        XCTAssertFalse(store.lyrics[0].hasTranslation)

        await store.translateLyricsWithAI(for: song, configuration: config)
        XCTAssertEqual(store.lyrics[0].translation, "城市的灯火渐渐褪去")
        XCTAssertEqual(store.lyrics[1].translation, "请紧握我的双手")
        XCTAssertTrue(store.lyrics[0].isSyllableSynced)
        XCTAssertTrue(store.exportableLRC?.contains("城市的灯火渐渐褪去") == true)

        // Simulate app restart and confirm both syllables AND AI Chinese translations survive reload.
        NaviLyricsStore.clearSharedCache()
        let reloadedStore = NaviLyricsStore(
            client: SubsonicClient(
                baseURL: URL(string: "https://music.example.com")!,
                username: "listener",
                password: "secret",
                transport: transport
            ),
            allowsExternalFallback: false,
            externalProvider: nil,
            diskCache: diskCache,
            aiService: aiStub
        )
        await reloadedStore.load(for: song)
        XCTAssertTrue(reloadedStore.loadedFromLocalCache)
        XCTAssertEqual(reloadedStore.lyrics.count, 2)
        XCTAssertTrue(reloadedStore.lyrics[0].isSyllableSynced)
        XCTAssertEqual(reloadedStore.lyrics[0].translation, "城市的灯火渐渐褪去")
        XCTAssertEqual(reloadedStore.lyrics[1].translation, "请紧握我的双手")
    }

    func testDeepSeekGenerateInsightAndDiskCacheRoundTrip() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NaviLyrics-AI-Insights-\(UUID().uuidString)", isDirectory: true)
        let cache = AIMusicInsightCache(rootDirectory: tempDir)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let config = AIConfiguration(
            baseURL: AIConfiguration.defaultBaseURL,
            model: AIConfiguration.defaultModel,
            apiKey: "dummy-key"
        )
        let target = AIMusicInsightTarget.album(
            id: "alb-1",
            title: "陶喆同名专辑",
            artist: "陶喆",
            year: 1997,
            trackTitles: ["Airport Take Off", "飞机场的10:30", "爱，很简单"]
        )

        let service = DeepSeekService { request in
            let jsonContent = """
            {
              "objective": "发行于1997年，是华语乐坛 R&B 风格的里程碑式首张个人专辑。",
              "subjective": "整张专辑松弛真挚，律动与旋律平衡得恰到好处。",
              "mood": "适合傍晚散步或深夜戴上耳机慢慢听。",
              "tags": ["华语 R&B", "九十年代经典", "都市松弛"]
            }
            """
            let responseBody: [String: Any] = [
                "choices": [["message": ["content": jsonContent]]],
            ]
            let data = try JSONSerialization.data(withJSONObject: responseBody)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (data, response)
        }

        let insight = try await service.generateInsight(for: target, configuration: config)
        XCTAssertTrue(insight.objectiveNotes.contains("1997"))
        XCTAssertEqual(insight.tags, ["华语 R&B", "九十年代经典", "都市松弛"])

        let accountKey = "https://music.example.com|listener"
        cache.save(insight, accountKey: accountKey, targetKey: target.cacheKey)
        XCTAssertEqual(cache.cachedCount(accountKey: accountKey), 1)

        let loaded = cache.load(accountKey: accountKey, targetKey: target.cacheKey)
        XCTAssertEqual(loaded?.objectiveNotes, insight.objectiveNotes)
        XCTAssertEqual(loaded?.subjectiveNotes, insight.subjectiveNotes)

        cache.clearAccount(accountKey: accountKey)
        XCTAssertEqual(cache.cachedCount(accountKey: accountKey), 0)
    }

    @MainActor
    func testAppSettingsAIConfigurationDefaultsAndKeychainPersistence() {
        let suiteName = "NaviLyrics.AITests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let passwordStore = MemoryCredentialStore()
        let aiKeyStore = MemoryCredentialStore()

        let settings = AppSettings(
            defaults: defaults,
            credentialStore: passwordStore,
            aiKeyStore: aiKeyStore
        )
        XCTAssertTrue(settings.aiEnabled)
        XCTAssertEqual(settings.aiBaseURL, AIConfiguration.defaultBaseURL)
        XCTAssertEqual(settings.aiModel, AIConfiguration.defaultModel)
        XCTAssertTrue(settings.aiAutoTranslateLyrics)
        XCTAssertNil(settings.aiConfiguration)

        settings.aiAPIKey = "sk-unit-test-only"
        XCTAssertEqual(aiKeyStore.value, "sk-unit-test-only")
        XCTAssertNil(defaults.string(forKey: "ai.apiKey"))
        XCTAssertNotNil(settings.aiConfiguration)
        XCTAssertEqual(settings.aiConfiguration?.model, "deepseek-flash")
        XCTAssertEqual(settings.aiConfiguration?.isDeepSeekEndpoint, true)

        settings.aiEnabled = false
        XCTAssertNil(settings.aiConfiguration)

        // Simulate legacy V3 model stored in UserDefaults -> auto-migrates to V4 deepseek-flash.
        defaults.set("deepseek-chat", forKey: "ai.model")

        // Reload in a fresh AppSettings instance and verify persistence + migration.
        let reloaded = AppSettings(
            defaults: defaults,
            credentialStore: passwordStore,
            aiKeyStore: aiKeyStore
        )
        XCTAssertFalse(reloaded.aiEnabled)
        XCTAssertEqual(reloaded.aiModel, "deepseek-flash")
        XCTAssertEqual(reloaded.aiAPIKey, "sk-unit-test-only")
        reloaded.aiEnabled = true
        XCTAssertEqual(reloaded.aiConfiguration?.apiKey, "sk-unit-test-only")
    }

    func testCustomOpenAIEndpointOmitsDeepSeekThinkingField() async throws {
        let customConfig = AIConfiguration(
            baseURL: "https://api.openai.com/v1",
            model: "gpt-4o-mini",
            apiKey: "dummy"
        )
        XCTAssertFalse(customConfig.isDeepSeekEndpoint)

        let service = DeepSeekService { request in
            let bodyJSON = try XCTUnwrap(
                request.httpBody.flatMap {
                    try JSONSerialization.jsonObject(with: $0) as? [String: Any]
                }
            )
            XCTAssertNil(bodyJSON["thinking"])
            let responseBody: [String: Any] = [
                "choices": [["message": ["content": "{\"ok\": true}"]]],
            ]
            let data = try JSONSerialization.data(withJSONObject: responseBody)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (data, response)
        }
        try await service.testConnection(configuration: customConfig)
    }
}
