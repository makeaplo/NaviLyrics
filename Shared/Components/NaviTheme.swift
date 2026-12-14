import SwiftUI
import UIKit

nonisolated enum AppAppearancePreference: String, CaseIterable, Identifiable, Sendable {
    case system
    case sleeveLight
    case afterglowDark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "跟随系统"
        case .sleeveLight: "白昼唱片室"
        case .afterglowDark: "暗夜暮光"
        }
    }

    var shortTitle: String {
        switch self {
        case .system: "跟随系统"
        case .sleeveLight: "唱片室"
        case .afterglowDark: "暮光"
        }
    }

    var subtitle: String {
        switch self {
        case .system: "浅色用象牙纸感唱片室，深色用封面流光暮光"
        case .sleeveLight: "象牙纸感与朱橙点缀"
        case .afterglowDark: "黑曜石深底与柔和封面流光"
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .sleeveLight: .light
        case .afterglowDark: .dark
        }
    }
}

enum NaviTheme {
    /// Adaptive Vermilion (#E04A21) in Light Mode -> Warm Coral-Orange (#FF7043) in Dark Mode.
    static let brandAccent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 1.000, green: 0.439, blue: 0.263, alpha: 1.0)
            : UIColor(red: 0.878, green: 0.290, blue: 0.129, alpha: 1.0)
    })

    static let ivoryPaper = Color(red: 0.961, green: 0.945, blue: 0.910)       // #F5F1E8
    static let ivoryPaperCard = Color(red: 0.988, green: 0.976, blue: 0.949)   // #FCF9F2
    static let obsidianCanvas = Color(red: 0.051, green: 0.055, blue: 0.071)   // #0D0E12
    static let obsidianCard = Color(red: 0.094, green: 0.098, blue: 0.125)     // #181920
    static let charcoalInk = Color(red: 0.102, green: 0.098, blue: 0.094)      // #1A1918
    static let warmWhite = Color(red: 1.000, green: 0.973, blue: 0.941)        // #FFF8F0
    static let vermilion = Color(red: 0.878, green: 0.290, blue: 0.129)        // #E04A21
    static let warmCoral = Color(red: 1.000, green: 0.439, blue: 0.263)        // #FF7043
    static let warmAmber = Color(red: 1.000, green: 0.690, blue: 0.420)        // #FFB06B

    static func accent(for scheme: ColorScheme) -> Color {
        scheme == .dark ? warmCoral : vermilion
    }

    static func canvasBackground(for scheme: ColorScheme) -> Color {
        scheme == .dark ? obsidianCanvas : ivoryPaper
    }

    static func cardSurface(for scheme: ColorScheme) -> Color {
        scheme == .dark ? obsidianCard : ivoryPaperCard
    }

    static func subtlePillSurface(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.08)
            : charcoalInk.opacity(0.055)
    }

    static func hairlineBorder(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.10)
            : charcoalInk.opacity(0.085)
    }

    static func primaryInk(for scheme: ColorScheme) -> Color {
        scheme == .dark ? warmWhite : charcoalInk
    }

    static func coverGlassSurface(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.10)
            : ivoryPaperCard.opacity(0.76)
    }

    /// Deep charcoal soundwave card (Plan 1A) anchoring both Day Sleeve and Night Afterglow Home views.
    static func heroCardGradient(for scheme: ColorScheme) -> LinearGradient {
        let colors: [Color] = scheme == .dark
            ? [
                Color(red: 0.090, green: 0.094, blue: 0.129),
                Color(red: 0.125, green: 0.094, blue: 0.114),
                Color(red: 0.082, green: 0.082, blue: 0.106),
            ]
            : [
                Color(red: 0.118, green: 0.114, blue: 0.125),
                Color(red: 0.153, green: 0.133, blue: 0.125),
                Color(red: 0.098, green: 0.094, blue: 0.106),
            ]
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static func greeting(for date: Date = Date(), calendar: Calendar = .current) -> String {
        let hour = calendar.component(.hour, from: date)
        switch hour {
        case 5..<9: return "早上好"
        case 9..<12: return "上午好"
        case 12..<14: return "中午好"
        case 14..<18: return "下午好"
        case 18..<23: return "晚上好"
        default: return "夜深了"
        }
    }
}
