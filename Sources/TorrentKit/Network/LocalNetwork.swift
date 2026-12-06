import Foundation

/// Addresses libtorrent treats as local by default (its "local" peer class, which no global rate limit reaches):
/// RFC 1918, link-local and loopback IPv4; unique-local, link-local and loopback IPv6. Global IPv6 addresses on the
/// same LAN are *not* local to libtorrent.
public enum LocalNetwork {
    public static func isLocal(_ ip: String) -> Bool {
        var text = ip
        if text.hasPrefix("::ffff:") { text = String(text.dropFirst(7)) }  // IPv4-mapped
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            let a = UInt32(bigEndian: v4.s_addr)
            let b0 = a >> 24, b1 = (a >> 16) & 0xff
            return b0 == 10 || (b0 == 172 && (16...31).contains(b1)) || (b0 == 192 && b1 == 168)
                || (b0 == 169 && b1 == 254) || b0 == 127
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, text, &v6) == 1 else { return false }
        let bytes = withUnsafeBytes(of: v6) { Array($0) }
        if bytes[0] & 0xfe == 0xfc { return true }                       // fc00::/7
        if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 { return true }   // fe80::/10
        return bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1    // ::1
    }
}

extension LocalNetwork {
    /// `ip` is local, or on the same subnet as one of `addresses` (e.g. a global IPv6 in our /64).
    public static func isOnLink(_ ip: String, addresses: [InterfaceAddress]) -> Bool {
        let ip = ip.split(separator: "%").first.map(String.init) ?? ip  // fe80::1%en0
        if isLocal(ip) { return true }
        guard let target = bytes(ip) else { return false }
        return addresses.contains { a in
            guard let own = bytes(a.address), own.count == target.count, a.prefixLength > 0 else { return false }
            var bits = min(a.prefixLength, own.count * 8)
            var i = 0
            while bits > 0 {
                let mask: UInt8 = bits >= 8 ? 0xff : ~(0xff >> UInt8(bits))
                if own[i] & mask != target[i] & mask { return false }
                bits -= 8
                i += 1
            }
            return true
        }
    }

    static func bytes(_ ip: String) -> [UInt8]? {
        var v4 = in_addr()
        if inet_pton(AF_INET, ip, &v4) == 1 { return withUnsafeBytes(of: v4) { Array($0) } }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, ip, &v6) == 1 { return withUnsafeBytes(of: v6) { Array($0) } }
        return nil
    }
}

extension LocalNetwork {
    /// The subnets of our own LAN interfaces as address ranges: peers there are on our network even when they
    /// use public addresses (an ISP's IPv6 /64 is shared by every device at home). Skips loopback, tunnels
    /// (VPNs are point-to-point) and implausibly wide prefixes.
    public static func subnetRanges(_ addresses: [InterfaceAddress]) -> [(first: String, last: String)] {
        var seen = Set<String>()
        var ranges: [(first: String, last: String)] = []
        for a in addresses where a.isUsable && !a.isLoopback && !a.isPointToPoint {
            let minimum = a.family == .v4 ? 16 : 48
            guard a.prefixLength >= minimum, var bytes = bytes(a.address) else { continue }
            if a.family == .v6 && !a.isGlobalIPv6 { continue }  // link-local / unique-local are already local
            if a.family == .v4 && isLocal(a.address) { continue }  // already local
            var last = bytes
            for i in 0..<bytes.count {
                let bitsHere = max(0, min(8, a.prefixLength - i * 8))
                let keep: UInt8 = bitsHere == 0 ? 0 : ~(0xff >> UInt8(bitsHere))
                bytes[i] &= keep
                last[i] = bytes[i] | ~keep
            }
            guard let first = text(bytes), let end = text(last), seen.insert(first + "-" + end).inserted else { continue }
            ranges.append((first, end))
        }
        return ranges
    }

    static func text(_ bytes: [UInt8]) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let family = bytes.count == 4 ? AF_INET : AF_INET6
        return bytes.withUnsafeBytes { raw in
            inet_ntop(family, raw.baseAddress, &buffer, socklen_t(buffer.count)) == nil ? nil : String(cString: buffer)
        }
    }
}
