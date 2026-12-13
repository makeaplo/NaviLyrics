import Foundation
import Network
import Observation

/// Lightweight `@Observable` network path monitor tracking Wi-Fi vs cellular (5G/LTE)
/// and reachability so playback quality & FLAC prefetch policies adapt automatically.
@MainActor
@Observable
final class NetworkPathMonitor {
    static let shared = NetworkPathMonitor()

    private(set) var isWiFi = false
    private(set) var isCellular = false
    private(set) var isReachable = true

    @ObservationIgnored var onReachabilityRestored: (() -> Void)?
    /// Fired whenever the network becomes reachable OR transitions between Wi-Fi and cellular (5G/LTE),
    /// enabling seamless dual-server route re-probing (LAN ↔ Tailscale) without dropping playback.
    @ObservationIgnored var onNetworkRouteChanged: (() -> Void)?
    @ObservationIgnored private let monitor: NWPathMonitor?
    @ObservationIgnored private let queue = DispatchQueue(label: "com.makeapp.NaviLyrics.networkPath")

    init(startMonitoring: Bool = true) {
        if startMonitoring {
            let monitor = NWPathMonitor()
            self.monitor = monitor
            monitor.pathUpdateHandler = { [weak self] path in
                let cellular = path.usesInterfaceType(.cellular)
                    && !path.usesInterfaceType(.wifi)
                    && !path.usesInterfaceType(.wiredEthernet)
                let wifi = path.usesInterfaceType(.wifi)
                let reachable = path.status == .satisfied
                Task { @MainActor [weak self] in
                    self?.isWiFi = wifi && reachable
                    self?.applyPathState(isCellular: cellular, isReachable: reachable)
                }
            }
            monitor.start(queue: queue)
        } else {
            self.monitor = nil
        }
    }

    func applyPathState(isCellular: Bool, isReachable: Bool) {
        let wasReachable = self.isReachable
        let wasCellular = self.isCellular
        self.isCellular = isCellular
        self.isReachable = isReachable
        if !wasReachable && isReachable {
            onReachabilityRestored?()
            onNetworkRouteChanged?()
        } else if isReachable && wasCellular != isCellular {
            onNetworkRouteChanged?()
        }
    }
}
