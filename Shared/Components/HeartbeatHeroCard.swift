import SwiftUI

/// Plan 1A Charcoal Soundwave Hero Card for Heartbeat Radio on `HomeView`.
/// Anchors both Day Sleeve (charcoal deck on warm ivory paper) and Night Afterglow
/// with flowing Vermilion-Coral soundwaves and zero technical jargon.
struct HeartbeatHeroCard: View {
    let isActive: Bool
    let isStarting: Bool
    let isDisabled: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private var accent: Color {
        NaviTheme.accent(for: colorScheme)
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                NaviTheme.heroCardGradient(for: colorScheme)

                soundwaveLayer

                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 6) {
                        if isActive {
                            Image(systemName: "waveform")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(NaviTheme.warmCoral)
                                .symbolEffect(.variableColor.iterative, isActive: !reduceMotion)
                        }
                        Text(isActive ? "已开启" : "私人调频")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color(red: 1.0, green: 0.68, blue: 0.56))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        Capsule(style: .continuous)
                            .fill(NaviTheme.warmCoral.opacity(0.16))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(NaviTheme.warmCoral.opacity(0.32), lineWidth: 0.5)
                    )

                    Spacer(minLength: 14)

                    HStack(alignment: .bottom, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(isStarting ? "调频中…" : "心动模式")
                                .font(.system(size: 22, weight: .bold))
                                .foregroundStyle(NaviTheme.warmWhite)
                            Text(isActive ? "看看接下来听什么" : "从你喜欢的歌开始")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(NaviTheme.warmWhite.opacity(0.68))
                        }

                        Spacer(minLength: 8)

                        ZStack {
                            Circle()
                                .fill(accent)
                                .frame(width: 46, height: 46)
                                .shadow(color: accent.opacity(0.42), radius: 12, y: 5)

                            if isStarting {
                                ProgressView()
                                    .tint(NaviTheme.warmWhite)
                                    .controlSize(.small)
                            } else {
                                Image(systemName: isActive ? "list.bullet" : "play.fill")
                                    .font(.system(size: isActive ? 18 : 17, weight: .bold))
                                    .foregroundStyle(NaviTheme.warmWhite)
                                    .offset(x: isActive ? 0 : 1.5)
                            }
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
            }
            .frame(height: 138)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.11 : 0.14), lineWidth: 0.6)
            )
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.42 : 0.18),
                radius: 18,
                y: 9
            )
            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(HeroCardPressStyle())
        .disabled(isDisabled)
        .opacity(isDisabled && !isStarting ? 0.65 : 1)
        .accessibilityLabel(isActive ? "心动模式已开启，查看播放队列" : "开启心动模式")
        .accessibilityHint(isActive ? "查看当前队列与下一首待播歌曲" : "从你喜欢的歌开始连续推荐")
    }

    private var soundwaveLayer: some View {
        TimelineView(
            .animation(
                minimumInterval: isActive ? (1.0 / 24.0) : (1.0 / 10.0),
                paused: reduceMotion || scenePhase != .active
            )
        ) { timeline in
            let t = reduceMotion
                ? 0.0
                : timeline.date.timeIntervalSinceReferenceDate * (isActive ? 1.15 : 0.35)
            Canvas { context, size in
                let w = size.width
                let h = size.height
                let ribbonCount = 6
                let gradient = Gradient(stops: [
                    .init(color: NaviTheme.vermilion.opacity(0.02), location: 0.0),
                    .init(color: NaviTheme.warmCoral.opacity(0.62), location: 0.48),
                    .init(color: NaviTheme.warmAmber.opacity(0.88), location: 1.0),
                ])
                let shading = GraphicsContext.Shading.linearGradient(
                    gradient,
                    startPoint: CGPoint(x: 0, y: h * 0.6),
                    endPoint: CGPoint(x: w, y: h * 0.2)
                )

                for i in 0..<ribbonCount {
                    let frac = Double(i) / Double(ribbonCount - 1)
                    let baseOffset = (frac - 0.5) * 34.0
                    let phaseShift = frac * 0.62
                    var path = Path()
                    let steps = 28
                    for s in 0...steps {
                        let u = Double(s) / Double(steps)
                        let x = u * w
                        let envelope = pow(u, 1.15)
                        let primary = sin(u * .pi * 2.1 - t + phaseShift) * 14.0 * envelope
                        let secondary = cos(u * .pi * 3.4 - t * 0.7 + phaseShift * 1.4) * 5.0 * envelope
                        let slope = (1.0 - u) * h * 0.84 + u * h * 0.24
                        let y = slope + baseOffset + primary + secondary
                        if s == 0 {
                            path.move(to: CGPoint(x: x, y: y))
                        } else {
                            path.addLine(to: CGPoint(x: x, y: y))
                        }
                    }
                    let opacity = max(0.22, min(0.9, 0.28 + 0.55 * (1.0 - abs(frac - 0.55) * 1.4)))
                    var ribbonContext = context
                    ribbonContext.opacity = opacity
                    ribbonContext.stroke(
                        path,
                        with: shading,
                        style: StrokeStyle(lineWidth: i == 3 ? 1.55 : 1.15, lineCap: .round)
                    )
                }
            }
            .allowsHitTesting(false)
        }
    }
}

private struct HeroCardPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.982 : 1.0)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
    }
}
