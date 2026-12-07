import Foundation

nonisolated enum LyricParser {
    static func parse(
        yrc: String,
        lrc: String,
        translatedYRC: String = "",
        translatedLRC: String = "",
        romanizedYRC: String = "",
        romanizedLRC: String = ""
    ) -> [LyricLine] {
        let synchronizedLines = parseYRC(yrc)
        let lineSynchronizedLines = parseLRC(lrc)
        let lines = synchronizedLines.isEmpty ? lineSynchronizedLines : synchronizedLines
        guard !lines.isEmpty else { return [] }

        let translatedLines = attachSecondaryLyrics(
            synchronizedSource: translatedYRC,
            lineSynchronizedSource: translatedLRC,
            synchronizedOriginalLines: synchronizedLines,
            lineSynchronizedOriginalLines: lineSynchronizedLines,
            to: lines,
            kind: .translation
        )
        let romanizedLines = attachSecondaryLyrics(
            synchronizedSource: romanizedYRC,
            lineSynchronizedSource: romanizedLRC,
            synchronizedOriginalLines: synchronizedLines,
            lineSynchronizedOriginalLines: lineSynchronizedLines,
            to: translatedLines,
            kind: .romanization
        )
        return attachRomanizationTimings(
            parseYRC(romanizedYRC),
            to: romanizedLines
        )
    }

    static func parseLRC(_ source: String, maxLines: Int = .max) -> [LyricLine] {
        guard maxLines > 0 else { return [] }
        var lines: [LyricLine] = []
        for rawLine in source.split(whereSeparator: \Character.isNewline) {
            let parsed = parseLRCLines(rawLine)
            if !parsed.isEmpty {
                let remaining = maxLines - lines.count
                if parsed.count >= remaining {
                    lines.append(contentsOf: parsed.prefix(remaining))
                    break
                }
                lines.append(contentsOf: parsed)
            }
        }
        lines.sort { $0.time < $1.time }
        return inferringDurations(in: lines)
    }

    static func parseYRC(_ source: String, maxLines: Int = .max) -> [LyricLine] {
        guard maxLines > 0 else { return [] }
        var lines: [LyricLine] = []
        for rawLine in source.split(whereSeparator: \Character.isNewline) {
            if lines.count >= maxLines { break }
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            let parsed: LyricLine? = line.first == "{"
                ? parseYRCCredits(line)
                : parseYRCSyllableLine(line)
            if let parsed {
                lines.append(parsed)
            }
        }
        lines.sort { $0.time < $1.time }
        return lines
    }

    private static func parseLRCLines(_ rawLine: Substring) -> [LyricLine] {
        guard let lrcTimestampExpression else { return [] }
        let line = String(rawLine)
        let storage = line as NSString
        let matches = lrcTimestampExpression.matches(
            in: line,
            range: NSRange(line.startIndex..., in: line)
        )
        guard !matches.isEmpty else { return [] }

        // Only leading contiguous `[mm:ss.xx]` tags are line-start timestamps
        // (supporting repeated-chorus lines like `[00:10.00][00:40.00]副歌`).
        // Any timestamps appearing after lyric text are inline word timestamps
        // (Enhanced LRC, e.g. `[00:35.00]爱[00:35.67]你[00:36.36]`).
        var leadingMatches: [NSTextCheckingResult] = []
        var cursor = 0
        for match in matches {
            let prefix = storage.substring(
                with: NSRange(location: cursor, length: match.range.location - cursor)
            )
            if prefix.trimmingCharacters(in: .whitespaces).isEmpty {
                leadingMatches.append(match)
                cursor = NSMaxRange(match.range)
            } else {
                break
            }
        }
        guard let lastLeading = leadingMatches.last else { return [] }

        let rawContent = storage.substring(from: NSMaxRange(lastLeading.range))
            .trimmingCharacters(in: .whitespaces)
        guard !rawContent.isEmpty else { return [] }

        let lineTimes: [TimeInterval] = leadingMatches.compactMap { match in
            parseTimestamp(match: match, in: storage)
        }
        guard !lineTimes.isEmpty else { return [] }

        if lineTimes.count == 1 {
            let enhanced = parseEnhancedLine(
                startTime: lineTimes[0],
                rawText: rawContent,
                fallbackEndTime: nil
            )
            return enhanced.text.isEmpty ? [] : [enhanced]
        }

        let cleanText = stripInlineTimestamps(from: rawContent)
        guard !cleanText.isEmpty else { return [] }
        return lineTimes.map { LyricLine(time: $0, text: cleanText) }
    }

    /// Parses Enhanced LRC word/syllable timestamps embedded inside a lyric line, supporting
    /// both `[mm:ss.xx]` (e.g. `爱[00:35.67]你[00:36.36]`) and `<mm:ss.xx>` (e.g. `<00:12.00>City <00:12.50>lights`).
    static func parseEnhancedLine(
        startTime: TimeInterval,
        rawText: String,
        fallbackEndTime: TimeInterval?
    ) -> LyricLine {
        guard let inlineTimestampExpression else {
            return LyricLine(
                time: startTime,
                duration: fallbackEndTime.map { max($0 - startTime, 0.05) },
                text: rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let storage = trimmed as NSString
        let matches = inlineTimestampExpression.matches(
            in: trimmed,
            range: NSRange(location: 0, length: storage.length)
        )
        guard !matches.isEmpty else {
            return LyricLine(
                time: startTime,
                duration: fallbackEndTime.map { max($0 - startTime, 0.05) },
                text: trimmed
            )
        }

        struct Segment {
            let text: String
            let startTime: TimeInterval
            let explicitEndTime: TimeInterval?
        }

        var segments: [Segment] = []
        var cursor = 0
        var activeStart = startTime
        var latestTimestamp = startTime

        for match in matches {
            let matchStart = match.range.location
            let timestamp = parseTimestamp(match: match, in: storage) ?? activeStart
            if timestamp > latestTimestamp {
                latestTimestamp = timestamp
            }

            if matchStart > cursor {
                let piece = storage.substring(
                    with: NSRange(location: cursor, length: matchStart - cursor)
                )
                if !piece.isEmpty {
                    // Text before an inline timestamp ends at that timestamp
                    // (e.g. `爱[00:35.67]你[00:36.36]` -> "爱" is startTime...35.67, "你" is 35.67...36.36).
                    segments.append(
                        Segment(
                            text: piece,
                            startTime: activeStart,
                            explicitEndTime: max(timestamp, activeStart)
                        )
                    )
                }
            }

            activeStart = timestamp
            cursor = NSMaxRange(match.range)
        }

        if cursor < storage.length {
            let trailingPiece = storage.substring(from: cursor)
            if !trailingPiece.isEmpty {
                segments.append(
                    Segment(
                        text: trailingPiece,
                        startTime: activeStart,
                        explicitEndTime: fallbackEndTime.map { max($0, activeStart) }
                    )
                )
            }
        }

        let fullText = segments.map(\.text).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fullText.isEmpty else {
            return LyricLine(time: startTime, text: "")
        }

        var syllables: [LyricSyllable] = []
        syllables.reserveCapacity(segments.count)
        for index in segments.indices {
            let segment = segments[index]
            let endTime: TimeInterval
            if let explicit = segment.explicitEndTime, explicit > segment.startTime {
                endTime = explicit
            } else if index + 1 < segments.count {
                endTime = max(segments[index + 1].startTime, segment.startTime + 0.05)
            } else if let fallbackEndTime, fallbackEndTime > segment.startTime {
                endTime = fallbackEndTime
            } else {
                endTime = segment.startTime + max(Double(segment.text.count) * 0.28, 0.25)
            }
            syllables.append(
                LyricSyllable(
                    text: segment.text,
                    startTime: segment.startTime,
                    endTime: max(endTime, segment.startTime + 0.02)
                )
            )
        }

        let resolvedStart = syllables.first?.startTime ?? startTime
        let resolvedEnd = max(
            syllables.last?.endTime ?? latestTimestamp,
            latestTimestamp,
            fallbackEndTime ?? resolvedStart + 0.2
        )
        return LyricLine(
            time: min(startTime, resolvedStart),
            duration: max(resolvedEnd - min(startTime, resolvedStart), 0.05),
            text: fullText,
            syllables: syllables
        )
    }

    private static func stripInlineTimestamps(from raw: String) -> String {
        guard let inlineTimestampExpression else {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let range = NSRange(raw.startIndex..., in: raw)
        return inlineTimestampExpression
            .stringByReplacingMatches(in: raw, options: [], range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseTimestamp(
        match: NSTextCheckingResult,
        in storage: NSString
    ) -> TimeInterval? {
        guard let minutes = integer(in: match.range(at: 1), from: storage) else {
            return nil
        }
        let rawSeconds = storage.substring(with: match.range(at: 2))
            .replacingOccurrences(of: ":", with: ".")
        guard let seconds = Double(rawSeconds) else { return nil }
        let time = Double(minutes) * 60 + seconds
        return time.isFinite ? time : nil
    }

    private static let inlineTimestampExpression: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"[\[<](\d+):(\d+(?:[.:]\d+)?)[\]>]"#
    )

    private static func inferringDurations(in lines: [LyricLine]) -> [LyricLine] {
        lines.enumerated().map { index, line in
            let nextLineTime = index + 1 < lines.count
                ? lines[index + 1].time
                : nil
            let inferredDuration = line.duration ?? nextLineTime.flatMap { nextTime in
                let duration = nextTime - line.time
                return duration > 0 ? duration : nil
            } ?? estimatedLastLineDuration(for: line.text)

            return LyricLine(
                id: line.id,
                time: line.time,
                duration: inferredDuration,
                text: line.text,
                syllables: line.syllables,
                romanization: line.romanization,
                romanizationSyllables: line.romanizationSyllables,
                translation: line.translation
            )
        }
    }

    private static func estimatedLastLineDuration(for text: String) -> TimeInterval {
        let visibleCharacterCount = text.filter { !$0.isWhitespace }.count
        return min(max(Double(visibleCharacterCount) * 0.32, 2), 8)
    }

    private static func parseYRCSyllableLine(_ line: String) -> LyricLine? {
        guard let syllableExpression else { return nil }
        guard line.first == "[",
              let closingBracket = line.firstIndex(of: "]") else { return nil }

        let lineTiming = line[line.index(after: line.startIndex)..<closingBracket]
            .split(separator: ",", omittingEmptySubsequences: false)
        guard lineTiming.count >= 2,
              let lineStartMS = Int(lineTiming[0]),
              let lineDurationMS = Int(lineTiming[1]) else { return nil }

        let content = String(line[line.index(after: closingBracket)...])
        let contentRange = NSRange(content.startIndex..., in: content)
        let matches = syllableExpression.matches(in: content, range: contentRange)
        guard !matches.isEmpty else {
            let text = content.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { return nil }
            return LyricLine(
                time: seconds(fromMilliseconds: lineStartMS),
                duration: seconds(fromMilliseconds: lineDurationMS),
                text: text
            )
        }

        let textStorage = content as NSString
        let syllables = matches.enumerated().compactMap { index, match -> LyricSyllable? in
            guard let startMilliseconds = integer(in: match.range(at: 1), from: textStorage),
                  let durationMilliseconds = integer(in: match.range(at: 2), from: textStorage) else {
                return nil
            }

            let textStart = NSMaxRange(match.range)
            let textEnd = index + 1 < matches.count
                ? matches[index + 1].range.location
                : textStorage.length
            guard textEnd >= textStart else { return nil }

            let text = textStorage.substring(
                with: NSRange(location: textStart, length: textEnd - textStart)
            )
            guard !text.isEmpty else { return nil }

            let startTime = seconds(fromMilliseconds: startMilliseconds)
            return LyricSyllable(
                text: text,
                startTime: startTime,
                endTime: startTime + seconds(fromMilliseconds: durationMilliseconds)
            )
        }

        guard !syllables.isEmpty else { return nil }
        return LyricLine(
            time: seconds(fromMilliseconds: lineStartMS),
            duration: seconds(fromMilliseconds: lineDurationMS),
            text: syllables.map(\.text).joined(),
            syllables: syllables
        )
    }

    private static func attachSecondaryLyrics(
        synchronizedSource: String,
        lineSynchronizedSource: String,
        synchronizedOriginalLines: [LyricLine],
        lineSynchronizedOriginalLines: [LyricLine],
        to lines: [LyricLine],
        kind: SecondaryLyricKind
    ) -> [LyricLine] {
        let synchronizedSecondaryLines = parseYRC(synchronizedSource)
        let synchronizedFallback = synchronizedSecondaryLines.isEmpty
            ? parseLRC(synchronizedSource)
            : synchronizedSecondaryLines
        let lineSynchronizedSecondaryLines = parseLRC(
            lineSynchronizedSource
        )

        let directlyAnnotatedLines = attachSecondaryLines(
            synchronizedFallback,
            to: lines,
            kind: kind
        )
        guard !lineSynchronizedSecondaryLines.isEmpty else {
            return directlyAnnotatedLines
        }

        if synchronizedOriginalLines.isEmpty
            || lineSynchronizedOriginalLines.isEmpty {
            return attachSecondaryLines(
                lineSynchronizedSecondaryLines,
                to: directlyAnnotatedLines,
                kind: kind
            )
        }

        let annotatedOriginalLines = attachSecondaryLines(
            lineSynchronizedSecondaryLines,
            to: lineSynchronizedOriginalLines,
            kind: kind
        )
        let canonicallyAnnotatedLines = transferSecondaryLyrics(
            from: annotatedOriginalLines,
            to: directlyAnnotatedLines,
            kind: kind
        )
        return fillMissingSecondaryLyrics(
            in: canonicallyAnnotatedLines,
            from: directlyAnnotatedLines,
            kind: kind
        )
    }

    private static func attachSecondaryLines(
        _ secondaryLines: [LyricLine],
        to lines: [LyricLine],
        kind: SecondaryLyricKind
    ) -> [LyricLine] {
        guard !secondaryLines.isEmpty else { return lines }

        var lineIndex = 0
        var secondaryTextByLineIndex: [Int: String] = [:]
        for secondaryLine in secondaryLines {
            while lineIndex + 1 < lines.count {
                let currentDistance = abs(
                    lines[lineIndex].time - secondaryLine.time
                )
                let nextDistance = abs(
                    lines[lineIndex + 1].time - secondaryLine.time
                )
                let shouldAdvance = nextDistance < currentDistance
                    || (nextDistance == currentDistance
                        && !lines[lineIndex].isSyllableSynced
                        && lines[lineIndex + 1].isSyllableSynced)
                guard shouldAdvance else { break }
                lineIndex += 1
            }

            let line = lines[lineIndex]
            let normalizedSecondaryText = secondaryLine.text
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard abs(line.time - secondaryLine.time) <= annotationTolerance,
                  !normalizedSecondaryText.isEmpty,
                  normalizedSecondaryText
                    != line.text.trimmingCharacters(
                        in: .whitespacesAndNewlines
                    ),
                  secondaryTextByLineIndex[lineIndex] == nil else {
                continue
            }
            secondaryTextByLineIndex[lineIndex] = normalizedSecondaryText
        }

        return lines.enumerated().map { index, line in
            kind.attaching(
                secondaryTextByLineIndex[index] ?? kind.text(in: line),
                to: line
            )
        }
    }

    private static func attachRomanizationTimings(
        _ romanizedLines: [LyricLine],
        to lines: [LyricLine]
    ) -> [LyricLine] {
        let timedRomanizedLines = romanizedLines.filter {
            !$0.syllables.isEmpty
        }
        guard !timedRomanizedLines.isEmpty else { return lines }

        var lineIndex = 0
        var romanizedLineByIndex: [Int: LyricLine] = [:]
        for romanizedLine in timedRomanizedLines {
            while lineIndex + 1 < lines.count,
                  abs(lines[lineIndex + 1].time - romanizedLine.time)
                    < abs(lines[lineIndex].time - romanizedLine.time) {
                lineIndex += 1
            }

            guard abs(lines[lineIndex].time - romanizedLine.time)
                    <= annotationTolerance,
                  romanizedLineByIndex[lineIndex] == nil else {
                continue
            }
            romanizedLineByIndex[lineIndex] = romanizedLine
        }

        return lines.enumerated().map { index, line in
            guard let romanizedLine = romanizedLineByIndex[index] else {
                return line
            }
            return line.attachingRomanization(
                line.romanization ?? romanizedLine.text,
                romanizationSyllables: romanizedLine.syllables
            )
        }
    }

    /// Standard secondary lyrics (`tlyric` and `romalrc`) share the ordinary
    /// LRC timeline while the displayed lyric may use YRC. Match the annotated
    /// LRC back to YRC by normalized original text first, then use a narrow
    /// timestamp fallback.
    private static func transferSecondaryLyrics(
        from sourceLines: [LyricLine],
        to targetLines: [LyricLine],
        kind: SecondaryLyricKind
    ) -> [LyricLine] {
        guard !sourceLines.isEmpty, !targetLines.isEmpty else { return targetLines }

        var minimumTargetIndex = 0
        var secondaryTextByTargetIndex: [Int: String] = [:]
        for sourceLine in sourceLines {
            guard let secondaryText = kind.text(in: sourceLine),
                  minimumTargetIndex < targetLines.count else { continue }

            let candidateRange = minimumTargetIndex..<targetLines.count
            let normalizedSource = normalizedLyricText(sourceLine.text)
            let textMatchedIndex = candidateRange
                .filter { index in
                    guard !normalizedSource.isEmpty else { return false }
                    let targetLine = targetLines[index]
                    return abs(targetLine.time - sourceLine.time) <= textMatchWindow
                        && normalizedLyricText(targetLine.text) == normalizedSource
                }
                .min { left, right in
                    abs(targetLines[left].time - sourceLine.time)
                        < abs(targetLines[right].time - sourceLine.time)
                }

            let targetIndex = textMatchedIndex ?? candidateRange
                .filter { index in
                    let targetLine = targetLines[index]
                    return targetLine.isSyllableSynced
                        && abs(targetLine.time - sourceLine.time)
                            <= annotationTolerance
                }
                .min { left, right in
                    abs(targetLines[left].time - sourceLine.time)
                        < abs(targetLines[right].time - sourceLine.time)
                }

            guard let targetIndex else { continue }
            secondaryTextByTargetIndex[targetIndex] = secondaryText
            minimumTargetIndex = targetIndex + 1
        }

        return targetLines.enumerated().map { index, line in
            kind.attaching(
                secondaryTextByTargetIndex[index] ?? kind.text(in: line),
                to: line
            )
        }
    }

    private static func fillMissingSecondaryLyrics(
        in primaryLines: [LyricLine],
        from fallbackLines: [LyricLine],
        kind: SecondaryLyricKind
    ) -> [LyricLine] {
        guard primaryLines.count == fallbackLines.count else { return primaryLines }

        return primaryLines.indices.map { index in
            let primaryLine = primaryLines[index]
            let fallbackLine = fallbackLines[index]
            guard kind.text(in: primaryLine) == nil,
                  let fallbackText = kind.text(in: fallbackLine) else {
                return primaryLine
            }

            let normalizedFallback = normalizedLyricText(fallbackText)
            let neighboringRange = max(index - 1, 0)...min(
                index + 1,
                primaryLines.count - 1
            )
            let isDuplicateOfNeighbor = neighboringRange.contains { neighborIndex in
                guard let neighborText = kind.text(
                    in: primaryLines[neighborIndex]
                ) else {
                    return false
                }
                return normalizedLyricText(neighborText)
                    == normalizedFallback
            }
            guard !isDuplicateOfNeighbor else {
                return primaryLine
            }
            return kind.attaching(fallbackText, to: primaryLine)
        }
    }

    private static func normalizedLyricText(_ text: String) -> String {
        text
            .folding(
                options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                locale: .current
            )
            .unicodeScalars
            .filter(CharacterSet.alphanumerics.contains)
            .map(String.init)
            .joined()
    }

    private static func parseYRCCredits(_ line: String) -> LyricLine? {
        guard let data = line.data(using: .utf8),
              let credits = try? JSONDecoder().decode(YRCCredits.self, from: data) else {
            return nil
        }

        let text = credits.items.compactMap(\.text).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return LyricLine(
            time: seconds(fromMilliseconds: credits.timestamp),
            text: text
        )
    }

    private static func integer(in range: NSRange, from string: NSString) -> Int? {
        guard range.location != NSNotFound else { return nil }
        return Int(string.substring(with: range))
    }

    private static func seconds(fromMilliseconds milliseconds: Int) -> TimeInterval {
        TimeInterval(milliseconds) / 1_000
    }

    /// YRC stores each syllable as `(absoluteStartMilliseconds,durationMilliseconds,metadata)`.
    /// The metadata field is intentionally ignored, matching Lyricify Lyrics Helper's parser.
    private static let syllableExpression = try? NSRegularExpression(
        pattern: #"\((\d+),(\d+),[^)]*\)"#
    )

    private static let lrcTimestampExpression = try? NSRegularExpression(
        pattern: #"\[(\d+):(\d+(?:[\.:]\d+)?)\]"#
    )

    /// Secondary lyric tracks occasionally differ from the YRC line header by
    /// a few hundred milliseconds. A narrow tolerance preserves alignment
    /// while avoiding reuse across neighboring lyric lines.
    private static let annotationTolerance: TimeInterval = 0.75
    private static let textMatchWindow: TimeInterval = 5
}

private nonisolated enum SecondaryLyricKind {
    case translation
    case romanization

    func text(in line: LyricLine) -> String? {
        switch self {
        case .translation:
            line.translation
        case .romanization:
            line.romanization
        }
    }

    func attaching(_ text: String?, to line: LyricLine) -> LyricLine {
        switch self {
        case .translation:
            line.attachingTranslation(text)
        case .romanization:
            line.attachingRomanization(text)
        }
    }
}

private nonisolated struct YRCCredits: Decodable, Sendable {
    struct Item: Decodable {
        let text: String?

        private enum CodingKeys: String, CodingKey {
            case text = "tx"
        }
    }

    let timestamp: Int
    let items: [Item]

    private enum CodingKeys: String, CodingKey {
        case timestamp = "t"
        case items = "c"
    }
}
