import Foundation

/// IP-to-country lookup over DB-IP's free "IP to Country Lite" database (CC BY 4.0, attribution required).
/// The CSV has one `first,last,CC` row per range, IPv4 and IPv6 mixed; ranges are kept sorted per family
/// and looked up by binary search.
public struct CountryDatabase: Sendable {
    public static let attribution = "IP geolocation by DB-IP"
    public static let attributionURL = URL(string: "https://db-ip.com")!
    public static let license = "Creative Commons Attribution 4.0"
    public static let licenseURL = URL(string: "https://creativecommons.org/licenses/by/4.0/")!

    /// DB-IP publishes one file per month; the current month's appears in its first days.
    public static func downloadURL(for date: Date) -> URL {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let c = calendar.dateComponents([.year, .month], from: date)
        let month = String(format: "%04d-%02d", c.year ?? 2026, c.month ?? 1)
        return URL(string: "https://download.db-ip.com/free/dbip-country-lite-\(month).csv.gz")!
    }

    private var v4First: [UInt32] = [], v4Last: [UInt32] = [], v4Code: [UInt16] = []
    private var v6First: [IPv6Number] = [], v6Last: [IPv6Number] = [], v6Code: [UInt16] = []

    public var rangeCount: Int { v4First.count + v6First.count }

    public enum Failure: Error, LocalizedError {
        case empty
        public var errorDescription: String? { "The file has no IP-to-country rows." }
    }

    /// Parses the CSV (gzip-compressed or not).
    public init(csv data: Data) throws {
        let data = try Archive.unpack(data)
        var v4: [(UInt32, UInt32, UInt16)] = []
        var v6: [(IPv6Number, IPv6Number, UInt16)] = []
        data.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self)
            BlocklistParser.forEachLine(b) { lo, hi in
                // Tolerate quoted fields: "1.0.0.0","1.0.0.255","AU"
                func unquote(_ l: inout Int, _ h: inout Int) {
                    if h - l >= 2, b[l] == 0x22, b[h - 1] == 0x22 { l += 1; h -= 1 }
                }
                guard let c1 = BlocklistParser.find(0x2C, b, lo, hi),
                      let c2 = BlocklistParser.find(0x2C, b, c1 + 1, hi) else { return }
                let c3 = BlocklistParser.find(0x2C, b, c2 + 1, hi) ?? hi
                var f1 = lo, e1 = c1, f2 = c1 + 1, e2 = c2, f3 = c2 + 1, e3 = c3
                unquote(&f1, &e1); unquote(&f2, &e2)
                while f3 < e3, IPParse.isSpace(b[f3]) { f3 += 1 }
                while e3 > f3, IPParse.isSpace(b[e3 - 1]) { e3 -= 1 }
                unquote(&f3, &e3)
                guard e3 - f3 == 2, let code = Self.pack(b[f3], b[f3 + 1]) else { return }
                switch (IPParse.address(b, f1, e1), IPParse.address(b, f2, e2)) {
                case (.v4(let a)?, .v4(let z)?): v4.append((min(a, z), max(a, z), code))
                case (.v6(let a)?, .v6(let z)?): v6.append((min(a, z), max(a, z), code))
                default: break
                }
            }
        }
        guard !v4.isEmpty || !v6.isEmpty else { throw Failure.empty }
        // DB-IP's file is already sorted; sort anyway so another source can't break the binary search.
        if !v4.isSorted(by: { $0.0 <= $1.0 }) { v4.sort { $0.0 < $1.0 } }
        if !v6.isSorted(by: { $0.0 <= $1.0 }) { v6.sort { $0.0 < $1.0 } }
        v4First = v4.map(\.0); v4Last = v4.map(\.1); v4Code = v4.map(\.2)
        v6First = v6.map(\.0); v6Last = v6.map(\.1); v6Code = v6.map(\.2)
    }

    /// ISO 3166 alpha-2 code ("RO"), or nil when the address isn't covered.
    public func country(for address: IPAddress) -> String? {
        let code: UInt16?
        switch address {
        case .v4(let a): code = Self.search(a, v4First, v4Last).map { v4Code[$0] }
        case .v6(let a):
            // IPv4-mapped (::ffff:a.b.c.d) peers are IPv4 peers.
            if a.hi == 0, a.lo >> 32 == 0xFFFF {
                return country(for: .v4(UInt32(truncatingIfNeeded: a.lo)))
            }
            code = Self.search(a, v6First, v6Last).map { v6Code[$0] }
        }
        guard let code else { return nil }
        let s = String(decoding: [UInt8(code >> 8), UInt8(code & 0xFF)], as: UTF8.self)
        return s == "ZZ" ? nil : s  // DB-IP's "unknown"
    }

    public func country(for ip: String) -> String? { IPAddress(ip).flatMap { country(for: $0) } }

    /// Regional-indicator flag for a two-letter code ("RO" → 🇷🇴).
    public static func flag(_ code: String) -> String {
        let scalars = code.uppercased().unicodeScalars
        guard scalars.count == 2, scalars.allSatisfy({ $0.value >= 65 && $0.value <= 90 }) else { return "" }
        var s = ""
        for u in scalars { s.unicodeScalars.append(Unicode.Scalar(0x1F1E6 + u.value - 65)!) }
        return s
    }

    private static func pack(_ a: UInt8, _ b: UInt8) -> UInt16? {
        func up(_ c: UInt8) -> UInt8? {
            if c >= 0x41 && c <= 0x5A { return c }
            if c >= 0x61 && c <= 0x7A { return c - 32 }
            return nil
        }
        guard let a = up(a), let b = up(b) else { return nil }
        return UInt16(a) << 8 | UInt16(b)
    }

    /// Index of the range containing `value`: the last range starting at or before it, if it reaches it.
    private static func search<T: Comparable>(_ value: T, _ firsts: [T], _ lasts: [T]) -> Int? {
        var lo = 0, hi = firsts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if firsts[mid] <= value { lo = mid + 1 } else { hi = mid }
        }
        guard lo > 0, value <= lasts[lo - 1] else { return nil }
        return lo - 1
    }
}

private extension Array {
    func isSorted(by ordered: (Element, Element) -> Bool) -> Bool {
        var i = 1
        while i < count { if !ordered(self[i - 1], self[i]) { return false }; i += 1 }
        return true
    }
}
