import SwiftUI

/// Apple Music-inspired flowing ambient backdrop driven by iOS 18 `MeshGradient`
/// using colors extracted from the current album artwork.
struct DynamicArtworkBackground: View {
    let artworkURL: URL?
    let seed: String
    let isAnimating: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var palette: ArtworkPalette?

    private var activePalette: ArtworkPalette {
        palette ?? ArtworkColorExtractor.fallback(seed: seed)
    }

    var body: some View {
        TimelineView(
            .animation(
                minimumInterval: 1.0 / 10.0,
                paused: reduceMotion || !isAnimating || scenePhase != .active
            )
        ) { timeline in
            let phase = reduceMotion
                ? 0
                : timeline.date.timeIntervalSinceReferenceDate * 0.24
            MeshGradient(
                width: 3,
                height: 3,
                points: meshPoints(at: phase),
                colors: activePalette.meshColors(for: colorScheme),
                smoothsColors: true
            )
            .overlay {
                LinearGradient(
                    colors: readabilityScrimColors,
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.9), value: activePalette)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityHidden(true)
        .task(id: artworkURL) {
            await loadPalette()
        }
    }

    private func meshPoints(at phase: Double) -> [SIMD2<Float>] {
        let cx = Float(0.5 + 0.16 * sin(phase))
        let cy = Float(0.46 + 0.14 * cos(phase * 0.83))
        let topMidX = Float(0.5 + 0.14 * cos(phase * 0.67))
        let leftMidY = Float(0.48 + 0.14 * sin(phase * 0.72 + 1.1))
        let rightMidY = Float(0.52 + 0.14 * cos(phase * 0.64 + 0.6))
        let bottomMidX = Float(0.5 + 0.12 * sin(phase * 0.58 + 2.0))

        return [
            SIMD2(0.0, 0.0), SIMD2(topMidX, 0.0), SIMD2(1.0, 0.0),
            SIMD2(0.0, leftMidY), SIMD2(cx, cy), SIMD2(1.0, rightMidY),
            SIMD2(0.0, 1.0), SIMD2(bottomMidX, 1.0), SIMD2(1.0, 1.0),
        ]
    }

    private var readabilityScrimColors: [Color] {
        if colorScheme == .dark {
            return [
                NaviTheme.obsidianCanvas.opacity(0.16),
                NaviTheme.obsidianCanvas.opacity(0.32),
                NaviTheme.obsidianCanvas.opacity(0.68),
            ]
        }
        return [
            NaviTheme.ivoryPaper.opacity(0.16),
            NaviTheme.ivoryPaper.opacity(0.28),
            NaviTheme.ivoryPaper.opacity(0.54),
        ]
    }

    private func loadPalette() async {
        guard let artworkURL, artworkURL.scheme != "navi-demo" else {
            palette = nil
            return
        }
        if let cached = ArtworkPaletteCache.shared.palette(for: artworkURL) {
            palette = cached
            return
        }
        guard let image = await ArtworkImageRepository.shared.image(for: artworkURL),
              !Task.isCancelled else {
            return
        }
        guard let extracted = await ArtworkColorExtractor.extract(from: image),
              !Task.isCancelled else {
            return
        }
        ArtworkPaletteCache.shared.store(extracted, for: artworkURL)
        palette = extracted
    }
}
