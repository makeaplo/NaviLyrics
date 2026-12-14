import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import NaviLyrics

@MainActor
final class NaviThemeV08Tests: XCTestCase {
    private final class InMemoryCredentialStore: PasswordCredentialStore {
        var stored: String?
        func load() -> String? { stored }
        func save(_ password: String) -> Bool { stored = password; return true }
        func delete() { stored = nil }
    }

    func testAppearancePreferenceMapsColorSchemeAndPersistsInSettings() {
        XCTAssertNil(AppAppearancePreference.system.preferredColorScheme)
        XCTAssertEqual(AppAppearancePreference.sleeveLight.preferredColorScheme, .light)
        XCTAssertEqual(AppAppearancePreference.afterglowDark.preferredColorScheme, .dark)

        let suiteName = "NaviThemeV08Tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let first = AppSettings(
            defaults: defaults,
            credentialStore: InMemoryCredentialStore(),
            aiKeyStore: InMemoryCredentialStore()
        )
        XCTAssertEqual(first.appearancePreference, .system)

        first.appearancePreference = .afterglowDark
        let reloaded = AppSettings(
            defaults: defaults,
            credentialStore: InMemoryCredentialStore(),
            aiKeyStore: InMemoryCredentialStore()
        )
        XCTAssertEqual(reloaded.appearancePreference, .afterglowDark)

        reloaded.appearancePreference = .sleeveLight
        let reloadedAgain = AppSettings(
            defaults: defaults,
            credentialStore: InMemoryCredentialStore(),
            aiKeyStore: InMemoryCredentialStore()
        )
        XCTAssertEqual(reloadedAgain.appearancePreference, .sleeveLight)
    }

    func testTimeOfDayGreetingCoversAllDailyBuckets() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!

        func date(hour: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: hour, minute: 15))!
        }

        XCTAssertEqual(NaviTheme.greeting(for: date(hour: 7), calendar: calendar), "早上好")
        XCTAssertEqual(NaviTheme.greeting(for: date(hour: 10), calendar: calendar), "上午好")
        XCTAssertEqual(NaviTheme.greeting(for: date(hour: 12), calendar: calendar), "中午好")
        XCTAssertEqual(NaviTheme.greeting(for: date(hour: 16), calendar: calendar), "下午好")
        XCTAssertEqual(NaviTheme.greeting(for: date(hour: 20), calendar: calendar), "晚上好")
        XCTAssertEqual(NaviTheme.greeting(for: date(hour: 23), calendar: calendar), "夜深了")
        XCTAssertEqual(NaviTheme.greeting(for: date(hour: 2), calendar: calendar), "夜深了")
    }

    func testArtworkPaletteRespectsLegibilityBoundsForExtremeCovers() {
        // Pure white album cover must stay deep and legible in Dark Afterglow mode
        let pureWhite = ArtworkRGB(red: 1.0, green: 1.0, blue: 1.0)
        let darkAdjusted = UIColor(pureWhite.adjusted(forDarkMode: true, boost: 1.15))
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        XCTAssertTrue(darkAdjusted.getHue(&h, saturation: &s, brightness: &b, alpha: &a))
        XCTAssertLessThanOrEqual(b, 0.45)

        // Pure black album cover must stay warm bright ivory paper in Light Sleeve mode
        let pureBlack = ArtworkRGB(red: 0.0, green: 0.0, blue: 0.0)
        let lightAdjusted = UIColor(pureBlack.adjusted(forDarkMode: false, boost: 1.15))
        XCTAssertTrue(lightAdjusted.getHue(&h, saturation: &s, brightness: &b, alpha: &a))
        XCTAssertGreaterThanOrEqual(b, 0.80)

        let palette = ArtworkPalette(
            topLeading: pureWhite,
            topTrailing: pureBlack,
            bottomLeading: ArtworkRGB(red: 0.9, green: 0.3, blue: 0.15),
            bottomTrailing: ArtworkRGB(red: 0.1, green: 0.4, blue: 0.8)
        )
        XCTAssertEqual(palette.meshColors(for: .light).count, 9)
        XCTAssertEqual(palette.meshColors(for: .dark).count, 9)
    }
}
