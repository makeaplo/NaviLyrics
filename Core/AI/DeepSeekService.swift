import Foundation

nonisolated struct AIConfiguration: Sendable, Equatable {
    static let defaultBaseURL = "https://api.deepseek.com"
    static let defaultModel = "deepseek-flash"
    static let proModel = "deepseek-v4-pro"
    static let legacyModels: Set<String> = ["deepseek-chat", "deepseek-reasoner"]

    let baseURL: String
    let model: String
    let apiKey: String

    var chatCompletionsURL: URL? {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return nil }
        let suffix = trimmed.hasSuffix("/chat/completions") ? "" : "/chat/completions"
        return URL(string: trimmed + suffix)
    }

    var isDeepSeekEndpoint: Bool {
        chatCompletionsURL?.host?.lowercased().contains("deepseek.com") == true
    }

    var isUsable: Bool {
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && chatCompletionsURL != nil
    }
}

nonisolated enum AIMusicInsightKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case artist
    case album
    case song
    case playlist

    var id: String { rawValue }

    var title: String {
        switch self {
        case .artist: "歌手"
        case .album: "专辑"
        case .song: "歌曲"
        case .playlist: "歌单"
        }
    }

    var fullTitle: String {
        switch self {
        case .artist: "艺人档案"
        case .album: "专辑导赏"
        case .song: "歌曲赏析"
        case .playlist: "歌单解读"
        }
    }

    var systemImage: String {
        switch self {
        case .artist: "person.fill"
        case .album: "square.stack"
        case .song: "music.note"
        case .playlist: "music.note.list"
        }
    }

    static func infer(from targetKey: String) -> AIMusicInsightKind {
        if targetKey.hasPrefix("artist-") { return .artist }
        if targetKey.hasPrefix("album-") { return .album }
        if targetKey.hasPrefix("playlist-") { return .playlist }
        return .song
    }
}

nonisolated struct AIMusicInsight: Codable, Sendable, Equatable {
    let objectiveNotes: String
    let subjectiveNotes: String
    let listeningMood: String
    let tags: [String]
    let generatedAt: Date
}

nonisolated enum AIMusicInsightTarget: Sendable, Equatable {
    case song(
        id: String,
        title: String,
        artist: String,
        album: String,
        lyricsExcerpt: String?
    )
    case album(
        id: String,
        title: String,
        artist: String,
        year: Int?,
        trackTitles: [String]
    )
    case playlist(
        id: String,
        name: String,
        songCount: Int,
        sampleTracks: [String]
    )
    case artist(
        id: String,
        name: String,
        albumCount: Int,
        songCount: Int,
        albumSummaries: [String]
    )

    var kind: AIMusicInsightKind {
        switch self {
        case .song: .song
        case .album: .album
        case .playlist: .playlist
        case .artist: .artist
        }
    }

    var cacheKey: String {
        switch self {
        case let .song(id, _, _, _, _): "song-\(id)"
        case let .album(id, _, _, _, _): "album-\(id)"
        case let .playlist(id, _, _, _): "playlist-\(id)"
        case let .artist(id, _, _, _, _): "artist-\(id)"
        }
    }

    var navigationTitle: String {
        switch self {
        case .song: "AI 歌曲赏析"
        case .album: "AI 专辑导赏"
        case .playlist: "AI 歌单解读"
        case .artist: "AI 艺人档案"
        }
    }

    var displayTitle: String {
        switch self {
        case let .song(_, title, _, _, _): title
        case let .album(_, title, _, _, _): title
        case let .playlist(_, name, _, _): name
        case let .artist(_, name, _, _, _): name
        }
    }

    var displaySubtitle: String {
        switch self {
        case let .song(_, _, artist, album, _):
            [artist, album].filter { !$0.isEmpty }.joined(separator: " · ")
        case let .album(_, _, artist, year, tracks):
            [artist, year.map(String.init), "\(tracks.count) 首曲目"]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
        case let .playlist(_, _, songCount, _):
            "\(songCount) 首歌曲"
        case let .artist(_, _, albumCount, songCount, _):
            [
                albumCount > 0 ? "\(albumCount) 张专辑" : nil,
                songCount > 0 ? "\(songCount) 首曲目" : nil,
            ]
            .compactMap { $0 }
            .joined(separator: " · ")
        }
    }
}

nonisolated enum AIServiceError: LocalizedError, Sendable {
    case invalidConfiguration
    case invalidResponse
    case serverError(statusCode: Int, message: String)
    case decodingFailed

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            "AI 配置不完整，请先在「设置 → AI 助手」中填写 DeepSeek API Key。"
        case .invalidResponse:
            "AI 服务返回了无效响应。"
        case let .serverError(statusCode, message):
            if statusCode == 401 {
                "API Key 无效或已过期（HTTP 401），请检查设置。"
            } else if statusCode == 402 {
                "DeepSeek 账户余额不足（HTTP 402）。"
            } else if statusCode == 429 {
                "请求过于频繁，请稍后再试（HTTP 429）。"
            } else {
                "AI 服务错误（HTTP \(statusCode)）：\(message)"
            }
        case .decodingFailed:
            "AI 返回内容格式异常，请稍后重试。"
        }
    }
}

nonisolated protocol AIMusicService: Sendable {
    func testConnection(configuration: AIConfiguration) async throws
    func translateLyrics(
        song: NowPlayingSong,
        lines: [LyricLine],
        configuration: AIConfiguration
    ) async throws -> [Int: String]
    func generateInsight(
        for target: AIMusicInsightTarget,
        configuration: AIConfiguration
    ) async throws -> AIMusicInsight
}

/// OpenAI-compatible client configured by default for DeepSeek V4 (`deepseek-flash` / `deepseek-v4-pro`).
nonisolated struct DeepSeekService: AIMusicService {
    typealias DataFetcher = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static let requestTimeout: TimeInterval = 45.0
    private static let maxTranslatableLines = 180

    private let fetcher: DataFetcher

    init(fetcher: @escaping DataFetcher = DeepSeekService.defaultFetcher) {
        self.fetcher = fetcher
    }

    private static let defaultFetcher: DataFetcher = { request in
        try await URLSession.shared.data(for: request)
    }

    /// Returns true when the lyrics have no translation yet and are predominantly non-Chinese.
    static func needsChineseTranslation(lines: [LyricLine]) -> Bool {
        guard !lines.isEmpty, !lines.contains(where: \.hasTranslation) else {
            return false
        }
        var hanCount = 0
        var foreignLetterCount = 0

        for line in lines {
            for scalar in line.text.unicodeScalars {
                if (scalar.value >= 0x4E00 && scalar.value <= 0x9FFF)
                    || (scalar.value >= 0x3400 && scalar.value <= 0x4DBF) {
                    hanCount += 1
                } else if (scalar.value >= 0x0041 && scalar.value <= 0x005A)
                    || (scalar.value >= 0x0061 && scalar.value <= 0x007A)
                    || (scalar.value >= 0x00C0 && scalar.value <= 0x024F)
                    || (scalar.value >= 0x3040 && scalar.value <= 0x30FF)
                    || (scalar.value >= 0xAC00 && scalar.value <= 0xD7AF) {
                    foreignLetterCount += 1
                }
            }
        }
        let total = hanCount + foreignLetterCount
        guard foreignLetterCount >= 20, total > 0 else { return false }
        return Double(hanCount) / Double(total) < 0.25
    }

    func testConnection(configuration: AIConfiguration) async throws {
        let _ = try await sendChatCompletion(
            configuration: configuration,
            systemPrompt: "You are a concise assistant. Reply with JSON {\"ok\": true}.",
            userPrompt: "ping",
            temperature: 0.0,
            maxTokens: 64,
            requireJSON: true
        )
    }

    func translateLyrics(
        song: NowPlayingSong,
        lines: [LyricLine],
        configuration: AIConfiguration
    ) async throws -> [Int: String] {
        let indexedLines: [(Int, String)] = lines.enumerated().compactMap { index, line in
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : (index, text)
        }
        guard !indexedLines.isEmpty else { return [:] }

        let targetLines = Array(indexedLines.prefix(Self.maxTranslatableLines))
        let formattedLyrics = targetLines
            .map { "\($0.0): \($0.1)" }
            .joined(separator: "\n")

        let systemPrompt = """
        你是一位资深音乐歌词翻译家。请先通读整首歌的歌词，准确把握歌曲的主题、情感基调、意象与前后呼应，再将每一行逐行翻译为自然流畅、富有乐感与意境的简体中文。
        规则：
        1. 严格按输入行号逐行对应翻译，不要合并行、不要漏行、不要编造未出现的行号。
        2. 若某一行本身已经是简体中文、纯象声词/感叹词（如 Oh, Yeah, La la）或无需翻译的制作人信息，可保留原意或给极简自然表达，若无需译文则返回空字符串 ""。
        3. 译文简洁凝练，贴合演唱节奏与全曲意境，避免生硬机翻。
        4. 仅输出合法 JSON 对象，格式严格为：
        {"translations":[{"index":0,"zh":"简体中文译文"}]}
        """

        let userPrompt = """
        歌曲：\(song.title)
        歌手：\(song.artist.isEmpty ? "未知" : song.artist)
        专辑：\(song.album.isEmpty ? "未知" : song.album)

        逐行歌词：
        \(formattedLyrics)
        """

        let content = try await sendChatCompletion(
            configuration: configuration,
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            temperature: 0.35,
            maxTokens: 4096,
            requireJSON: true
        )
        return try Self.parseTranslationPayload(content)
    }

    func generateInsight(
        for target: AIMusicInsightTarget,
        configuration: AIConfiguration
    ) async throws -> AIMusicInsight {
        let systemPrompt = """
        你是一位博学且有温度的音乐评论人，擅长用克制、精准、富有画面感的简体中文撰写 Apple Music 风格的导赏文字。
        请严格输出一个合法 JSON 对象，字段如下：
        {
          "objective": "客观内容（120~200字）：背景信息、发行脉络、音乐风格、编曲/配器或曲目结构特征；不确定的事实请谨慎措辞，不胡编具体年份或奖项。",
          "subjective": "主观赏析（120~200字）：情绪氛围、听觉层次、动人细节与意境共鸣。",
          "mood": "适合聆听的场景与心境（1~2句，40字以内）",
          "tags": ["风格或情绪标签1", "标签2", "标签3", "标签4"]
        }
        """

        let userPrompt: String
        switch target {
        case let .song(_, title, artist, album, lyricsExcerpt):
            var prompt = """
            请为这首歌曲撰写客观档案与主观赏析：
            歌名：\(title)
            歌手：\(artist.isEmpty ? "未知" : artist)
            专辑：\(album.isEmpty ? "未知" : album)
            """
            if let lyricsExcerpt, !lyricsExcerpt.isEmpty {
                prompt += "\n部分歌词参考：\n\(lyricsExcerpt)"
            }
            userPrompt = prompt

        case let .album(_, title, artist, year, trackTitles):
            let sample = trackTitles.prefix(20).enumerated()
                .map { "\($0.offset + 1). \($0.element)" }
                .joined(separator: "\n")
            userPrompt = """
            请为这张专辑撰写客观档案与主观赏析：
            专辑：\(title)
            艺术家：\(artist.isEmpty ? "未知" : artist)
            年份：\(year.map(String.init) ?? "未知")
            曲目列表（共 \(trackTitles.count) 首）：
            \(sample)
            要求：主观赏析请避开百科式套话开头（不要写“《XX》是某歌手于某年发行的第几张专辑”），直接从整张唱片的听感气质、开篇曲目氛围或相邻曲目的情绪衔接切入。
            """

        case let .playlist(_, name, songCount, sampleTracks):
            let sample = sampleTracks.prefix(24).enumerated()
                .map { "\($0.offset + 1). \($0.element)" }
                .joined(separator: "\n")
            userPrompt = """
            请为这个歌单撰写客观构成分析与主观赏析：
            歌单名：\(name)
            总曲目数：\(songCount) 首
            代表曲目：
            \(sample)
            """

        case let .artist(_, name, albumCount, songCount, albumSummaries):
            let sample = albumSummaries.prefix(20).enumerated()
                .map { "\($0.offset + 1). \($0.element)" }
                .joined(separator: "\n")
            var prompt = """
            请为这位音乐人/歌手撰写客观档案与主观赏析：
            音乐人：\(name)
            当前曲库收录：\(albumCount) 张专辑\(songCount > 0 ? "，共 \(songCount) 首曲目" : "")
            """
            if !sample.isEmpty {
                prompt += "\n曲库收录专辑参考：\n\(sample)"
            }
            userPrompt = prompt
        }

        let content = try await sendChatCompletion(
            configuration: configuration,
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            temperature: 0.65,
            maxTokens: 1200,
            requireJSON: true
        )
        return try Self.parseInsightPayload(content)
    }

    private func sendChatCompletion(
        configuration: AIConfiguration,
        systemPrompt: String,
        userPrompt: String,
        temperature: Double,
        maxTokens: Int,
        requireJSON: Bool
    ) async throws -> String {
        guard configuration.isUsable,
              let url = configuration.chatCompletionsURL else {
            throw AIServiceError.invalidConfiguration
        }

        let body = ChatCompletionRequest(
            model: configuration.model.trimmingCharacters(in: .whitespacesAndNewlines),
            messages: [
                .init(role: "system", content: systemPrompt),
                .init(role: "user", content: userPrompt),
            ],
            temperature: temperature,
            max_tokens: maxTokens,
            response_format: requireJSON ? .init(type: "json_object") : nil,
            thinking: configuration.isDeepSeekEndpoint ? .init(type: "disabled") : nil
        )

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(
            "Bearer \(configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))",
            forHTTPHeaderField: "Authorization"
        )
        request.httpBody = try JSONEncoder().encode(body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await fetcher(request)
        } catch {
            if error.isRequestCancellation {
                throw CancellationError()
            }
            throw error
        }
        try Task.checkCancellation()

        guard let http = response as? HTTPURLResponse else {
            throw AIServiceError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let serverMessage = Self.extractErrorMessage(from: data)
                ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw AIServiceError.serverError(
                statusCode: http.statusCode,
                message: serverMessage
            )
        }

        let decoded = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
        guard let content = decoded.choices.first?.message.content,
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AIServiceError.decodingFailed
        }
        return content
    }

    static func parseTranslationPayload(_ rawContent: String) throws -> [Int: String] {
        let jsonString = stripMarkdownCodeFences(from: rawContent)
        guard let data = jsonString.data(using: .utf8) else {
            throw AIServiceError.decodingFailed
        }
        struct Payload: Decodable {
            struct Item: Decodable {
                let index: Int
                let zh: String
            }
            let translations: [Item]
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            throw AIServiceError.decodingFailed
        }
        var result: [Int: String] = [:]
        for item in payload.translations {
            let trimmed = item.zh.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                result[item.index] = trimmed
            }
        }
        return result
    }

    static func parseInsightPayload(_ rawContent: String) throws -> AIMusicInsight {
        let jsonString = stripMarkdownCodeFences(from: rawContent)
        guard let data = jsonString.data(using: .utf8) else {
            throw AIServiceError.decodingFailed
        }
        struct Payload: Decodable {
            let objective: String
            let subjective: String
            let mood: String?
            let tags: [String]?
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            throw AIServiceError.decodingFailed
        }
        let objective = payload.objective.trimmingCharacters(in: .whitespacesAndNewlines)
        let subjective = payload.subjective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !objective.isEmpty || !subjective.isEmpty else {
            throw AIServiceError.decodingFailed
        }
        let tags = (payload.tags ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return AIMusicInsight(
            objectiveNotes: objective,
            subjectiveNotes: subjective,
            listeningMood: (payload.mood ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            tags: Array(tags.prefix(6)),
            generatedAt: Date()
        )
    }

    private static func stripMarkdownCodeFences(from text: String) -> String {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("```") {
            if let firstNewline = trimmed.firstIndex(of: "\n") {
                trimmed = String(trimmed[trimmed.index(after: firstNewline)...])
            }
            if trimmed.hasSuffix("```") {
                trimmed = String(trimmed.dropLast(3))
            }
            trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        struct ErrorEnvelope: Decodable {
            struct Detail: Decodable { let message: String? }
            let error: Detail?
        }
        return (try? JSONDecoder().decode(ErrorEnvelope.self, from: data))?.error?.message
    }
}

private nonisolated struct ChatCompletionRequest: Encodable {
    struct Message: Encodable {
        let role: String
        let content: String
    }
    struct ResponseFormat: Encodable {
        let type: String
    }
    struct ThinkingConfig: Encodable {
        let type: String
    }
    let model: String
    let messages: [Message]
    let temperature: Double
    let max_tokens: Int
    let response_format: ResponseFormat?
    let thinking: ThinkingConfig?
}

private nonisolated struct ChatCompletionResponse: Decodable {
    struct Choice: Decodable {
        struct Message: Decodable {
            let content: String?
        }
        let message: Message
    }
    let choices: [Choice]
}
