import Foundation

/// Tracks a jump from the full-screen Player to a detail destination (artist/album)
/// so popping back to the pre-jump navigation depth smoothly reopens the Player,
/// while switching tabs or manually reopening the Player cancels the return anchor.
nonisolated struct PlayerReturnTracker<Tab: Equatable & Sendable>: Equatable, Sendable {
    private(set) var anchorTab: Tab?
    private(set) var depthBeforePush: Int = 0
    private(set) var hasObservedPush = false

    var isArmed: Bool { anchorTab != nil }

    mutating func recordJumpFromPlayer(tab: Tab, depthBeforePush: Int) {
        anchorTab = tab
        self.depthBeforePush = max(0, depthBeforePush)
        hasObservedPush = false
    }

    mutating func cancel() {
        anchorTab = nil
        depthBeforePush = 0
        hasObservedPush = false
    }

    mutating func handleTabSwitch(to newTab: Tab) {
        guard let anchorTab, anchorTab != newTab else { return }
        cancel()
    }

    mutating func handlePlayerPresented() {
        cancel()
    }

    /// Call whenever the active navigation path's depth changes for `tab`.
    /// Returns `true` exactly once when the user pops back to or below the pre-jump depth.
    mutating func handleNavigationDepthChange(
        tab: Tab,
        newDepth: Int,
        hasCurrentSong: Bool,
        isPlayerPresented: Bool
    ) -> Bool {
        guard let anchorTab else { return false }
        guard anchorTab == tab else {
            cancel()
            return false
        }
        if newDepth > depthBeforePush {
            hasObservedPush = true
            return false
        }
        guard hasObservedPush else { return false }
        cancel()
        return hasCurrentSong && !isPlayerPresented
    }
}
