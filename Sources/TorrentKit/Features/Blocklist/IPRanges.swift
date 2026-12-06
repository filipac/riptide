import Darwin
import Foundation

/// An IPv6 address as a 128-bit number (Swift's UInt128 needs macOS 15).
public struct IPv6Number: Comparable, Hashable, Sendable, CustomStringConvertible {
    public var hi: UInt64
    public var lo: UInt64

    public init(hi: UInt64, lo: UInt64) {
        self.hi = hi
        self.lo = lo
    }

    /// From 16 bytes in network order.
    init(bytes: UnsafeRawBufferPointer) {
        var h: UInt64 = 0, l: UInt64 = 0
        for i in 0..<8 { h = h << 8 | UInt64(bytes[i]) }
        for i in 8..<16 { l = l << 8 | UInt64(bytes[i]) }
        hi = h
        lo = l
    }

    public static func < (a: IPv6Number, b: IPv6Number) -> Bool { a.hi != b.hi ? a.hi < b.hi : a.lo < b.lo }

    public var description: String {
        var a = in6_addr()
        withUnsafeMutableBytes(of: &a) { raw in
            for i in 0..<8 { raw[i] = UInt8(truncatingIfNeeded: hi >> (56 - 8 * i)) }
            for i in 0..<8 { raw[8 + i] = UInt8(truncatingIfNeeded: lo >> (56 - 8 * i)) }
        }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &a, &buf, socklen_t(buf.count)) != nil else { return "::" }
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

/// The numeric form of an address family, so ranges of both families share one implementation.
public protocol IPNumber: Comparable, Hashable, Sendable {
    /// The next address, or nil at the end of the address space.
    var ipSuccessor: Self? { get }
    /// The first and last address of `self` / `prefix` (CIDR).
    func cidr(_ prefix: Int) -> (first: Self, last: Self)?
    var ipString: String { get }
}

extension UInt32: IPNumber {
    public var ipSuccessor: UInt32? { self == .max ? nil : self + 1 }
    public func cidr(_ prefix: Int) -> (first: UInt32, last: UInt32)? {
        guard (0...32).contains(prefix) else { return nil }
        // Smart shifts: shifting by the full width yields 0, so /0 and /32 need no special case.
        let mask: UInt32 = ~0 << (32 - prefix)
        return (self & mask, self | ~mask)
    }
    public var ipString: String { "\(self >> 24).\(self >> 16 & 0xFF).\(self >> 8 & 0xFF).\(self & 0xFF)" }
}

extension IPv6Number: IPNumber {
    public var ipSuccessor: IPv6Number? {
        if lo != .max { return IPv6Number(hi: hi, lo: lo + 1) }
        return hi == .max ? nil : IPv6Number(hi: hi + 1, lo: 0)
    }
    public func cidr(_ prefix: Int) -> (first: IPv6Number, last: IPv6Number)? {
        guard (0...128).contains(prefix) else { return nil }
        let hiMask: UInt64 = ~0 << (64 - min(prefix, 64))
        let loMask: UInt64 = ~0 << (128 - max(prefix, 64))
        return (IPv6Number(hi: hi & hiMask, lo: lo & loMask), IPv6Number(hi: hi | ~hiMask, lo: lo | ~loMask))
    }
    public var ipString: String { description }
}

/// An inclusive range of addresses of one family.
public struct IPRange<Bound: IPNumber>: Hashable, Sendable {
    public var first: Bound
    public var last: Bound
    public init(_ first: Bound, _ last: Bound) {
        self.first = min(first, last)
        self.last = max(first, last)
    }

    /// Sorts and joins overlapping or touching ranges.
    public static func merge(_ ranges: [IPRange]) -> [IPRange] {
        guard ranges.count > 1 else { return ranges }
        let sorted = ranges.sorted { $0.first < $1.first }
        var out: [IPRange] = []
        out.reserveCapacity(sorted.count)
        var current = sorted[0]
        for r in sorted.dropFirst() {
            // nil successor: current already reaches the end of the address space.
            if current.last.ipSuccessor.map({ r.first <= $0 }) ?? true {
                if r.last > current.last { current.last = r.last }
            } else {
                out.append(current)
                current = r
            }
        }
        out.append(current)
        return out
    }

    /// Binary search in ranges sorted and merged by `merge`.
    public static func contains(_ value: Bound, in ranges: [IPRange]) -> Bool {
        var lo = 0, hi = ranges.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if ranges[mid].first <= value { lo = mid + 1 } else { hi = mid }
        }
        return lo > 0 && value <= ranges[lo - 1].last
    }
}

/// A single IPv4 or IPv6 address.
public enum IPAddress: Hashable, Sendable, CustomStringConvertible {
    case v4(UInt32)
    case v6(IPv6Number)

    public init?(_ string: some StringProtocol) {
        var s = String(string).trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("["), s.hasSuffix("]") { s = String(s.dropFirst().dropLast()) }
        s.makeContiguousUTF8()
        let parsed: IPAddress? = s.utf8.withContiguousStorageIfAvailable { IPParse.address($0, 0, $0.count) } ?? nil
        guard let parsed else { return nil }
        self = parsed
    }

    public var description: String {
        switch self {
        case .v4(let v): v.ipString
        case .v6(let v): v.ipString
        }
    }
}

/// Blocked ranges of both families, sorted and merged.
public struct IPRangeSet: Sendable, Equatable {
    public private(set) var v4: [IPRange<UInt32>]
    public private(set) var v6: [IPRange<IPv6Number>]

    public init(v4: [IPRange<UInt32>] = [], v6: [IPRange<IPv6Number>] = []) {
        self.v4 = IPRange.merge(v4)
        self.v6 = IPRange.merge(v6)
    }

    public static func union(_ sets: [IPRangeSet]) -> IPRangeSet {
        IPRangeSet(v4: sets.flatMap(\.v4), v6: sets.flatMap(\.v6))
    }

    public var count: Int { v4.count + v6.count }
    public var isEmpty: Bool { v4.isEmpty && v6.isEmpty }

    public func contains(_ address: IPAddress) -> Bool {
        switch address {
        case .v4(let a): IPRange.contains(a, in: v4)
        case .v6(let a): IPRange.contains(a, in: v6)
        }
    }

    /// Address literals for `TorrentSession.setIPFilter`.
    public var filterRanges: [(first: String, last: String)] {
        var out: [(first: String, last: String)] = []
        out.reserveCapacity(count)
        for r in v4 { out.append((r.first.ipString, r.last.ipString)) }
        for r in v6 { out.append((r.first.ipString, r.last.ipString)) }
        return out
    }
}

/// Address parsing straight from bytes: lists have hundreds of thousands of lines.
enum IPParse {
    @inline(__always) static func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 }

    /// Dotted quad in [lo, hi). Accepts zero-padded octets ("001.002.003.004"), which eMule lists use
    /// and inet_pton rejects.
    static func v4(_ b: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int) -> UInt32? {
        var value: UInt32 = 0, octet: UInt32 = 0, digits = 0, dots = 0
        var i = lo
        while i < hi {
            let c = b[i]
            if c >= 0x30 && c <= 0x39 {
                octet = octet * 10 + UInt32(c - 0x30)
                digits += 1
                if digits > 3 || octet > 255 { return nil }
            } else if c == 0x2E {
                guard digits > 0, dots < 3 else { return nil }
                value = value << 8 | octet
                octet = 0; digits = 0; dots += 1
            } else {
                return nil
            }
            i += 1
        }
        guard dots == 3, digits > 0 else { return nil }
        return value << 8 | octet
    }

    static func v6(_ b: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int) -> IPv6Number? {
        let n = hi - lo
        guard n >= 2, n < Int(INET6_ADDRSTRLEN) else { return nil }
        var colon = false
        for i in lo..<hi {
            let c = b[i]
            if c == 0x3A { colon = true; continue }
            let hex = (c >= 0x30 && c <= 0x39) || (c >= 0x61 && c <= 0x66) || (c >= 0x41 && c <= 0x46) || c == 0x2E
            if !hex { return nil }
        }
        guard colon else { return nil }
        return withUnsafeTemporaryAllocation(of: CChar.self, capacity: n + 1) { buf -> IPv6Number? in
            for i in 0..<n { buf[i] = CChar(bitPattern: b[lo + i]) }
            buf[n] = 0
            var a = in6_addr()
            guard inet_pton(AF_INET6, buf.baseAddress, &a) == 1 else { return nil }
            return withUnsafeBytes(of: &a) { IPv6Number(bytes: $0) }
        }
    }

    static func address(_ b: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int) -> IPAddress? {
        var lo = lo, hi = hi
        while lo < hi, isSpace(b[lo]) { lo += 1 }
        while hi > lo, isSpace(b[hi - 1]) { hi -= 1 }
        if let v = v4(b, lo, hi) { return .v4(v) }
        if let v = v6(b, lo, hi) { return .v6(v) }
        return nil
    }
}
