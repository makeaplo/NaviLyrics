import Foundation

nonisolated struct ArtistAlphabetSection: Identifiable, Equatable, Sendable {
    let letter: String
    let artists: [SubsonicArtist]

    var id: String { letter }
}

/// Groups artists alphabetically under `A`–`Z` and `#`, converting Chinese/CJK
/// names to Latin Pinyin initials so the quick-scroll rail matches iPhone Contacts.
nonisolated enum ArtistSectionIndex {
    static let allIndexLetters: [String] =
        (UnicodeScalar("A").value...UnicodeScalar("Z").value)
            .compactMap { UnicodeScalar($0).map { String($0) } } + ["#"]

    static func indexLetter(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "#" }

        let latin = trimmed.applyingTransform(.toLatin, reverse: false) ?? trimmed
        let ascii = latin.applyingTransform(.stripDiacritics, reverse: false) ?? latin
        for scalar in ascii.uppercased().unicodeScalars {
            if scalar.value >= 65 && scalar.value <= 90 {
                return String(scalar)
            }
        }
        return "#"
    }

    static func group(_ artists: [SubsonicArtist]) -> [ArtistAlphabetSection] {
        var buckets: [String: [SubsonicArtist]] = [:]
        for artist in artists {
            let letter = indexLetter(for: artist.name)
            buckets[letter, default: []].append(artist)
        }

        let orderedLetters = allIndexLetters.filter { buckets[$0] != nil }
        return orderedLetters.map { letter in
            let sortedArtists = (buckets[letter] ?? []).sorted { lhs, rhs in
                lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            return ArtistAlphabetSection(letter: letter, artists: sortedArtists)
        }
    }
}
