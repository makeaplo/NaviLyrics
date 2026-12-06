import Foundation

nonisolated enum LyricsLiftMode: String, CaseIterable, Identifiable, Sendable {
    case word
    case character

    var id: String { rawValue }

    var title: String {
        switch self {
        case .word:
            "按词抬升"
        case .character:
            "按字抬升"
        }
    }
}
