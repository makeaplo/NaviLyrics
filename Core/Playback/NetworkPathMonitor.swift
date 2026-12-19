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
    @ObservationIgnored private var lastRouteSignature: String?
    var currentRouteSignature: String { lastRouteSignature ?? "" }

    @ObservationIgnored var onReachabilityRestored: (() -> Void)?
    /// Fired whenever the network becomes reachable, transitions between Wi-Fi and cellular
    /// (5G/LTE), OR changes active interfaces/gateways (e.g. home Wi-Fi → office Wi-Fi / Tailscale),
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
                let signature = Self.makeRouteSignature(for: path)
                Task { @MainActor [weak self] in
                    self?.isWiFi = wifi && reachable
                    self?.applyPathState(
                        isCellular: cellular,
                        isReachable: reachable,
                        routeSignature: signature
                    )
                }
            }
            monitor.start(queue: queue)
        } else {
            self.monitor = nil
        }
    }

    func applyPathState(
        isCellular: Bool,
        isReachable: Bool,
        routeSignature: String? = nil
    ) {
        let wasReachable = self.isReachable
        let wasCellular = self.isCellular
        let previousSignature = self.lastRouteSignature
        self.isCellular = isCellular
        self.isReachable = isReachable
        if isReachable {
            if let routeSignature {
                self.lastRouteSignature = routeSignature
            }
        } else {
            self.lastRouteSignature = nil
        }

        if !wasReachable && isReachable {
            onReachabilityRestored?()
            onNetworkRouteChanged?()
        } else if isReachable && wasCellular != isCellular {
            onNetworkRouteChanged?()
        } else if isReachable,
                  let routeSignature,
                  let previousSignature,
                  previousSignature != routeSignature {
            onNetworkRouteChanged?()
        }
    }

    private nonisolated static func makeRouteSignature(for path: NWPath) -> String {
        let interfaces = path.availableInterfaces
            .map { "\($0.name):\($0.type)" }
            .sorted()
            .joined(separator: ",")
        let gateways = path.gateways
            .map(\.debugDescription)
            .sorted()
            .joined(separator: ",")
        return "\(interfaces)|gw:\(gateways)|exp:\(path.isExpensive)|con:\(path.isConstrained)"
    }
}
