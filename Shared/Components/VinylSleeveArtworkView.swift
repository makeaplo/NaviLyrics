import SwiftUI

/// Tactile album sleeve paired with a half-pulled spinning vinyl disc.
/// Slides out smoothly and rotates gently while playing; tucks back into
/// the sleeve on pause. Respects Reduce Motion and pauses off-screen.
struct VinylSleeveArtworkView: View {
    let artworkURL: URL?
    let sleeveSize: CGFloat
    let isPlaying: Bool
    var isSpinEnabled: Bool = true
    let namespace: Namespace.ID
    let artworkMatchID: String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    @State private var accumulatedAngle: Double = 0
    @State private var spinStartDate: Date?

    private var shouldSpin: Bool { isPlaying && isSpinEnabled && !reduceMotion }
    private var discDiameter: CGFloat { sleeveSize * 0.92 }
    private var discOffset: CGFloat { (isPlaying && isSpinEnabled) ? sleeveSize * 0.42 : sleeveSize * 0.13 }
    private var opticalShift: CGFloat { -discOffset * 0.36 }

    var body: some View {
        ZStack(alignment: .center) {
            // Emerging grooved vinyl disc behind the album sleeve
            TimelineView(
                .animation(
                    minimumInterval: 1.0 / 30.0,
                    paused: !shouldSpin || scenePhase != .active
                )
            ) { timeline in
                let angle = currentRotationDegrees(at: timeline.date)
                VinylDiscView(
                    diameter: discDiameter,
                    accentColor: NaviTheme.accent(for: colorScheme),
                    holeColor: colorScheme == .dark ? NaviTheme.obsidianCanvas : NaviTheme.ivoryPaper,
                    isDark: colorScheme == .dark
                )
                .rotationEffect(.degrees(angle))
            }
            .offset(x: discOffset)
            .animation(
                reduceMotion ? .easeInOut(duration: 0.25) : .spring(response: 0.56, dampingFraction: 0.82),
                value: isPlaying
            )

            // Front album sleeve preserving matchedGeometryEffect with Lyrics Mode
            LibraryArtwork(url: artworkURL, size: sleeveSize)
                .matchedGeometryEffect(id: artworkMatchID, in: namespace)
                .overlay {
                    RoundedRectangle(cornerRadius: sleeveSize * 0.13, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(colorScheme == .dark ? 0.22 : 0.50),
                                    Color.white.opacity(0.05),
                                    Color.black.opacity(0.18),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.75
                        )
                }
                .shadow(
                    color: Color.black.opacity(colorScheme == .dark ? 0.52 : 0.24),
                    radius: 22,
                    x: 4,
                    y: 12
                )
        }
        .offset(x: opticalShift)
        .animation(
            reduceMotion ? .easeInOut(duration: 0.25) : .spring(response: 0.56, dampingFraction: 0.82),
            value: isPlaying
        )
        .frame(width: sleeveSize + sleeveSize * 0.52, height: sleeveSize + 8)
        .onAppear {
            if shouldSpin {
                spinStartDate = Date()
            }
        }
        .onChange(of: shouldSpin) { _, active in
            let now = Date()
            if active {
                spinStartDate = now
            } else {
                if let start = spinStartDate {
                    accumulatedAngle = (accumulatedAngle + now.timeIntervalSince(start) * 20.0)
                        .truncatingRemainder(dividingBy: 360)
                    spinStartDate = nil
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            let now = Date()
            if phase != .active {
                if let start = spinStartDate {
                    accumulatedAngle = (accumulatedAngle + now.timeIntervalSince(start) * 20.0)
                        .truncatingRemainder(dividingBy: 360)
                    spinStartDate = nil
                }
            } else if shouldSpin {
                spinStartDate = now
            }
        }
    }

    private func currentRotationDegrees(at date: Date) -> Double {
        guard shouldSpin, let start = spinStartDate else {
            return accumulatedAngle
        }
        let elapsed = max(0, date.timeIntervalSince(start))
        // 18 seconds per revolution (20 deg/sec) — calm, authentic turntable pace
        return (accumulatedAngle + elapsed * 20.0).truncatingRemainder(dividingBy: 360)
    }
}

private struct VinylDiscView: View {
    let diameter: CGFloat
    let accentColor: Color
    let holeColor: Color
    let isDark: Bool

    var body: some View {
        ZStack {
            // Base matte black vinyl body
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 0.14, green: 0.14, blue: 0.16),
                            Color(red: 0.06, green: 0.06, blue: 0.075),
                            Color(red: 0.10, green: 0.10, blue: 0.12),
                            Color(red: 0.05, green: 0.05, blue: 0.065),
                        ],
                        center: .center,
                        startRadius: diameter * 0.16,
                        endRadius: diameter * 0.5
                    )
                )

            // Fine concentric audio grooves
            Canvas { context, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let minR = size.width * 0.21
                let maxR = size.width * 0.48
                var r = minR
                var index = 0
                while r < maxR {
                    let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                    let alpha = (index % 3 == 0) ? 0.11 : 0.045
                    context.stroke(
                        Path(ellipseIn: rect),
                        with: .color(Color.white.opacity(alpha)),
                        lineWidth: 0.55
                    )
                    r += 3.1
                    index += 1
                }
            }

            // Diagonal specular turntable light reflection
            Circle()
                .fill(
                    AngularGradient(
                        stops: [
                            .init(color: .white.opacity(0.16), location: 0.00),
                            .init(color: .clear, location: 0.14),
                            .init(color: .clear, location: 0.42),
                            .init(color: .white.opacity(0.19), location: 0.54),
                            .init(color: .clear, location: 0.68),
                            .init(color: .white.opacity(0.16), location: 1.00),
                        ],
                        center: .center
                    )
                )

            // Outer rim highlight for crisp separation against dark backgrounds
            Circle()
                .strokeBorder(
                    Color.white.opacity(isDark ? 0.20 : 0.12),
                    lineWidth: 0.9
                )

            // Signature vermilion center label (echoes the AppIcon sleeve & label)
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            accentColor,
                            Color(red: 0.68, green: 0.16, blue: 0.06),
                        ],
                        center: .topLeading,
                        startRadius: 2,
                        endRadius: diameter * 0.22
                    )
                )
                .frame(width: diameter * 0.35, height: diameter * 0.35)
                .overlay(
                    Circle()
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.7)
                )

            // Subtle inner label text ring
            Circle()
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.6)
                .frame(width: diameter * 0.25, height: diameter * 0.25)

            // Spindle center hole
            Circle()
                .fill(holeColor)
                .frame(width: diameter * 0.06, height: diameter * 0.06)
                .overlay(
                    Circle()
                        .strokeBorder(Color.black.opacity(0.35), lineWidth: 0.6)
                )
        }
        .frame(width: diameter, height: diameter)
        .shadow(
            color: Color.black.opacity(isDark ? 0.52 : 0.26),
            radius: 16,
            x: 4,
            y: 8
        )
    }
}
