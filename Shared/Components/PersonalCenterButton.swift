import SwiftUI

private struct OpenPersonalCenterKey: EnvironmentKey {
    static let defaultValue: @MainActor () -> Void = {}
}

extension EnvironmentValues {
    var openPersonalCenter: @MainActor () -> Void {
        get { self[OpenPersonalCenterKey.self] }
        set { self[OpenPersonalCenterKey.self] = newValue }
    }
}

/// Consistent top-right Personal Center entry button shared across all 4 primary tabs
/// (Home, Library, Playlists, Search). Displays a subtle vermilion/coral progress ring
/// around the badge whenever 4-layer batch AI enrichment is running in the background.
struct PersonalCenterButton: View {
    var compact: Bool = false

    @Environment(AppSettings.self) private var settings
    @Environment(NavidromeSession.self) private var session
    @Environment(AIBatchEnrichmentCoordinator.self) private var batchCoordinator
    @Environment(\.openPersonalCenter) private var openPersonalCenter
    @Environment(\.colorScheme) private var colorScheme

    private var badgeSize: CGFloat { compact ? 30 : 34 }

    var body: some View {
        let accent = NaviTheme.accent(for: colorScheme)
        Button {
            AnalyticsEventStore.shared.trackUI("open_personal_center", screen: "header")
            openPersonalCenter()
        } label: {
            ZStack {
                Circle()
                    .fill(NaviTheme.subtlePillSurface(for: colorScheme))
                    .frame(width: badgeSize, height: badgeSize)

                Image(systemName: "person.fill")
                    .font(.system(size: compact ? 13 : 14, weight: .semibold))
                    .foregroundStyle(NaviTheme.primaryInk(for: colorScheme))

                if batchCoordinator.isActive {
                    Circle()
                        .stroke(accent.opacity(0.24), lineWidth: 2)
                        .frame(width: badgeSize, height: badgeSize)
                    Circle()
                        .trim(from: 0, to: max(0.12, batchCoordinator.progressFraction))
                        .stroke(
                            accent,
                            style: StrokeStyle(lineWidth: 2, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                        .frame(width: badgeSize, height: badgeSize)
                        .animation(.easeInOut(duration: 0.25), value: batchCoordinator.progressFraction)
                } else {
                    Circle()
                        .strokeBorder(NaviTheme.hairlineBorder(for: colorScheme), lineWidth: 0.5)
                        .frame(width: badgeSize, height: badgeSize)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            batchCoordinator.isActive
                ? "个人中心，正在进行一键 AI 补全"
                : "个人中心"
        )
    }
}
