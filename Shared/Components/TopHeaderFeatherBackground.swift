import SwiftUI

/// Subtle feathered opacity gradient placed behind root-tab top headers (`主页`, `音乐库`, `歌单`).
/// Remains completely invisible while resting at the top (`visibility == 0`) and fades in smoothly
/// only as content scrolls upward behind the header.
struct TopHeaderFeatherBackground: View {
    @Environment(\.colorScheme) private var colorScheme
    var visibility: Double

    private var baseColor: Color {
        colorScheme == .dark ? .black : Color(uiColor: .systemGroupedBackground)
    }

    var body: some View {
        VStack(spacing: 0) {
            baseColor.opacity(0.92)
            LinearGradient(
                stops: [
                    .init(color: baseColor.opacity(0.92), location: 0.0),
                    .init(color: baseColor.opacity(0.62), location: 0.42),
                    .init(color: baseColor.opacity(0.20), location: 0.78),
                    .init(color: baseColor.opacity(0.0), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 24)
        }
        .ignoresSafeArea(edges: .top)
        .padding(.bottom, -24)
        .opacity(visibility)
        .animation(.easeOut(duration: 0.16), value: visibility)
        .allowsHitTesting(false)
    }
}

extension View {
    /// Drives `TopHeaderFeatherBackground.visibility` from scroll distance past the top edge:
    /// stays `0` at rest / overscroll and ramps smoothly to `1` over 24pt of upward scrolling.
    func trackTopHeaderFeather(_ progress: Binding<Double>) -> some View {
        onScrollGeometryChange(for: Double.self) { geometry in
            let scrolled = geometry.contentOffset.y + geometry.contentInsets.top
            let raw = min(max((scrolled - 4) / 24, 0), 1)
            return (raw * 20).rounded() / 20
        } action: { _, newValue in
            if abs(progress.wrappedValue - newValue) >= 0.04 || newValue == 0 || newValue == 1 {
                progress.wrappedValue = newValue
            }
        }
    }
}
