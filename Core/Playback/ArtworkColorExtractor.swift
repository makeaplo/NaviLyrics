import CoreGraphics
import Foundation
import SwiftUI
import UIKit

nonisolated struct ArtworkRGB: Equatable, Hashable, Sendable {
    let red: Double
    let green: Double
    let blue: Double

    func adjusted(forDarkMode isDark: Bool, boost: Double = 1.0) -> Color {
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 1
        UIColor(red: red, green: green, blue: blue, alpha: 1)
            .getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)

        if isDark {
            // Night Afterglow: rich, deep cover-tinted twilight glow anchored toward obsidian
            // so even bright white album covers keep warm-white lyrics effortlessly legible.
            let targetSat = min(max(saturation * 1.15, 0.26), 0.82)
            let targetBright = min(max(brightness * 0.50 * boost, 0.12), 0.44)
            return Color(hue: Double(hue), saturation: Double(targetSat), brightness: Double(targetBright))
        } else {
            // Day Sleeve: warm ivory paper (#F5F1E8) delicately tinted (~12%) by the album cover
            // so light mode feels like fine printed liner notes rather than cold gray/cyan wash.
            let tintStrength = min(max(0.11 * boost, 0.06), 0.16)
            let paper = ArtworkRGB(red: 0.961, green: 0.945, blue: 0.910)
            let tinted = ArtworkRGB.blend(paper, self, ratio: tintStrength)
            return Color(red: tinted.red, green: tinted.green, blue: tinted.blue)
        }
    }

    static func blend(_ a: ArtworkRGB, _ b: ArtworkRGB, ratio: Double = 0.5) -> ArtworkRGB {
        let t = min(max(ratio, 0), 1)
        return ArtworkRGB(
            red: a.red * (1 - t) + b.red * t,
            green: a.green * (1 - t) + b.green * t,
            blue: a.blue * (1 - t) + b.blue * t
        )
    }
}

nonisolated struct ArtworkPalette: Equatable, Hashable, Sendable {
    let topLeading: ArtworkRGB
    let topTrailing: ArtworkRGB
    let bottomLeading: ArtworkRGB
    let bottomTrailing: ArtworkRGB

    /// Produces 9 harmonious control colors for a 3x3 iOS 18 MeshGradient.
    func meshColors(for colorScheme: ColorScheme) -> [Color] {
        let isDark = colorScheme == .dark
        let topMid = ArtworkRGB.blend(topLeading, topTrailing)
        let leftMid = ArtworkRGB.blend(topLeading, bottomLeading)
        let rightMid = ArtworkRGB.blend(topTrailing, bottomTrailing)
        let bottomMid = ArtworkRGB.blend(bottomLeading, bottomTrailing)
        let center = ArtworkRGB.blend(topMid, bottomMid)

        return [
            topLeading.adjusted(forDarkMode: isDark, boost: 1.05),
            topMid.adjusted(forDarkMode: isDark, boost: 0.95),
            topTrailing.adjusted(forDarkMode: isDark, boost: 1.08),
            leftMid.adjusted(forDarkMode: isDark, boost: 0.92),
            center.adjusted(forDarkMode: isDark, boost: 1.15),
            rightMid.adjusted(forDarkMode: isDark, boost: 0.92),
            bottomLeading.adjusted(forDarkMode: isDark, boost: 0.72),
            bottomMid.adjusted(forDarkMode: isDark, boost: 0.65),
            bottomTrailing.adjusted(forDarkMode: isDark, boost: 0.74),
        ]
    }
}

nonisolated enum ArtworkColorExtractor {
    private static let sampleSize = 24

    static func fallback(seed: String) -> ArtworkPalette {
        let baseHue = deterministicHue(seed: seed.isEmpty ? "NaviLyrics" : seed)
        func rgb(hueOffset: Double, sat: Double, bright: Double) -> ArtworkRGB {
            let hue = (baseHue + hueOffset).truncatingRemainder(dividingBy: 1)
            let uiColor = UIColor(hue: hue, saturation: sat, brightness: bright, alpha: 1)
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
            uiColor.getRed(&r, green: &g, blue: &b, alpha: &a)
            return ArtworkRGB(red: Double(r), green: Double(g), blue: Double(b))
        }
        return ArtworkPalette(
            topLeading: rgb(hueOffset: 0.0, sat: 0.68, bright: 0.74),
            topTrailing: rgb(hueOffset: 0.09, sat: 0.62, bright: 0.66),
            bottomLeading: rgb(hueOffset: 0.93, sat: 0.58, bright: 0.52),
            bottomTrailing: rgb(hueOffset: 0.14, sat: 0.54, bright: 0.44)
        )
    }

    private static func deterministicHue(seed: String) -> Double {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return Double(hash % 360) / 360.0
    }

    /// Samples a tiny 24x24 RGBA bitmap off the main thread to extract 4 quadrant tones.
    @concurrent
    static func extract(from image: UIImage) async -> ArtworkPalette? {
        guard let cgImage = image.cgImage else { return nil }
        let width = sampleSize
        let height = sampleSize
        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        context.interpolationQuality = .low
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        let half = width / 2
        func average(xRange: Range<Int>, yRange: Range<Int>) -> ArtworkRGB {
            var rSum = 0.0
            var gSum = 0.0
            var bSum = 0.0
            var weightSum = 0.0

            for y in yRange {
                for x in xRange {
                    let offset = (y * width + x) * bytesPerPixel
                    let r = Double(pixels[offset]) / 255.0
                    let g = Double(pixels[offset + 1]) / 255.0
                    let b = Double(pixels[offset + 2]) / 255.0
                    let maxC = max(r, g, b)
                    let minC = min(r, g, b)
                    let chroma = maxC - minC
                    // Weight saturated mid-tones higher so album borders do not wash out the aura.
                    let weight = 0.25 + chroma * 2.2
                    rSum += r * weight
                    gSum += g * weight
                    bSum += b * weight
                    weightSum += weight
                }
            }
            guard weightSum > 0 else {
                return ArtworkRGB(red: 0.2, green: 0.2, blue: 0.3)
            }
            return ArtworkRGB(
                red: rSum / weightSum,
                green: gSum / weightSum,
                blue: bSum / weightSum
            )
        }

        return ArtworkPalette(
            topLeading: average(xRange: 0..<half, yRange: 0..<half),
            topTrailing: average(xRange: half..<width, yRange: 0..<half),
            bottomLeading: average(xRange: 0..<half, yRange: half..<height),
            bottomTrailing: average(xRange: half..<width, yRange: half..<height)
        )
    }
}

@MainActor
final class ArtworkPaletteCache {
    static let shared = ArtworkPaletteCache()
    private let capacity = 64
    private var entries: [URL: ArtworkPalette] = [:]
    private var order: [URL] = []

    func palette(for url: URL) -> ArtworkPalette? {
        entries[url]
    }

    func store(_ palette: ArtworkPalette, for url: URL) {
        entries[url] = palette
        order.removeAll { $0 == url }
        order.append(url)
        while order.count > capacity {
            let evicted = order.removeFirst()
            entries.removeValue(forKey: evicted)
        }
    }

    func removeAll() {
        entries.removeAll()
        order.removeAll()
    }
}
