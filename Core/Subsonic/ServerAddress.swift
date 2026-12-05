import Foundation

/// URL policy shared by login, validation and connection help.
enum ServerAddress {
    static func normalizedURL(from value: String) -> URL? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        let candidate = value.contains("://") ? value : "https://\(value)"
        guard var components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              components.port.map({ (1...65_535).contains($0) }) ?? true,
              components.user == nil, components.password == nil else { return nil }
        components.scheme = scheme
        if !value.contains("://"), let url = components.url, allowsPlainHTTP(url) {
            components.scheme = "http"
        }
        components.query = nil
        components.fragment = nil
        return components.url
    }

    static func allowsPlainHTTP(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return !host.contains(".") || host.hasSuffix(".local")
            || host.contains(":") || isIPv4(host)
    }

    private static func isIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy {
            !$0.isEmpty && $0.allSatisfy(\.isNumber)
                && Int($0).map { (0...255).contains($0) } == true
        }
    }
}
