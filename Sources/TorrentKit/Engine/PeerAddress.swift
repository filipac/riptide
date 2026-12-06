import Foundation

/// A peer typed by hand ("Add Peer…"): `192.168.1.20:15927`, `[2a02::1]:15927`, `2a02::1`, `macbook.local:15927`
/// or any of these without a port (then `defaultPort`, normally our own peer port, which another Riptide likely
/// uses too). Host names are resolved before connecting, since libtorrent connects to addresses.
public struct PeerAddress: Equatable, Sendable {
    public let host: String
    public let port: Int

    public init?(_ text: String, defaultPort: Int) {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var host = s
        var port = defaultPort
        if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
            host = String(s[s.index(after: s.startIndex)..<close])
            let rest = s[s.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":"), let p = Int(rest.dropFirst()) else { return nil }
                port = p
            }
        } else if s.filter({ $0 == ":" }).count == 1, let colon = s.firstIndex(of: ":") {  // IPv4 or name, then port
            host = String(s[..<colon])
            guard let p = Int(s[s.index(after: colon)...]) else { return nil }
            port = p
        }
        guard (1...65535).contains(port), Self.isIP(host) || Self.isHostName(host) else { return nil }
        self.host = host
        self.port = port
    }

    public var isIP: Bool { Self.isIP(host) }

    /// "ip:port", with brackets for IPv6.
    public static func format(ip: String, port: Int) -> String {
        (ip.contains(":") ? "[\(ip)]" : ip) + ":" + String(port)
    }

    /// The host's addresses (IPv4 first: LAN peers are most likely reachable there); the host itself if it's an IP.
    public func resolve() async -> [String] {
        if isIP { return [host] }
        let host = host
        return await Task.detached {
            var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                                 ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
            var list: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, nil, &hints, &list) == 0 else { return [] }
            defer { freeaddrinfo(list) }
            var v4: [String] = [], v6: [String] = []
            var node = list
            while let info = node?.pointee {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if let addr = info.ai_addr,
                   getnameinfo(addr, info.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let text = String(cString: buffer)
                    if info.ai_family == AF_INET { if !v4.contains(text) { v4.append(text) } }
                    else if !v6.contains(text) { v6.append(text) }
                }
                node = info.ai_next
            }
            return v4 + v6
        }.value
    }

    private static func isIP(_ s: String) -> Bool {
        var v4 = in_addr(), v6 = in6_addr()
        return inet_pton(AF_INET, s, &v4) == 1 || inet_pton(AF_INET6, s, &v6) == 1
    }

    private static func isHostName(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 253 && s.first != "-" && s.first != "."
            && s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." }
    }
}
