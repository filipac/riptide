import Foundation

/// Parses IP blocklists into merged ranges. Formats are recognised per line, so mixed files and
/// comment headers work:
/// - PeerGuardian / P2P text: `description:1.2.3.0-1.2.3.255` (the description may contain colons).
/// - eMule DAT: `001.002.003.000 - 001.002.003.255 , 100 , description`; level ≤ 127 blocks, higher allows.
/// - Plain lists: CIDR (`1.2.3.0/24`, `2001:db8::/32`), single addresses, or `first-last` ranges.
/// - Transmission's compiled `.bin` (see `TransmissionBlocklists`).
/// IPv4 and IPv6 throughout; gzip and zip downloads are unpacked first.
public enum BlocklistParser {
    public enum Format: String, Codable, Sendable, CaseIterable {
        case p2p = "P2P"
        case dat = "eMule DAT"
        case plain = "CIDR"
        case transmission = "Transmission"
    }

    public struct Result: Sendable {
        public var ranges = IPRangeSet()
        /// The format most lines were in.
        public var format: Format?
        /// Lines that produced a range (before merging).
        public var entries = 0
        /// eMule lines with a level above 127 (meaning "allow"), not blocked.
        public var allowed = 0
        /// Non-comment lines that couldn't be read.
        public var invalid = 0
        public var firstInvalidLine: String?
    }

    public enum Failure: Error, LocalizedError, Equatable {
        case noRanges(sample: String?)

        public var errorDescription: String? {
            switch self {
            case .noRanges(let sample?): "No IP ranges found (first unreadable line: “\(sample.prefix(80))”)."
            case .noRanges: "No IP ranges found."
            }
        }
    }

    /// Any supported list, compressed or not. Throws when nothing usable is in it.
    public static func parse(_ data: Data) throws -> Result {
        var data = try Archive.unpack(data)
        // A UTF-16 text export (BOM first); everything else is read as ASCII/UTF-8.
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]),
           let text = String(data: data, encoding: .utf16) {
            data = Data(text.utf8)
        }
        let result = TransmissionBlocklists.isCompiled(data)
            ? TransmissionBlocklists.parseCompiled(data)
            : parseText(data)
        guard !result.ranges.isEmpty else { throw Failure.noRanges(sample: result.firstInvalidLine) }
        return result
    }

    public static func parseText(_ data: Data) -> Result {
        var v4: [IPRange<UInt32>] = []
        var v6: [IPRange<IPv6Number>] = []
        var result = Result()
        var formats: [Format: Int] = [:]
        data.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self)
            forEachLine(b) { lo, hi in
                switch parseLine(b, lo, hi) {
                case .v4(let r, let f):
                    v4.append(r)
                    formats[f, default: 0] += 1
                case .v6(let r, let f):
                    v6.append(r)
                    formats[f, default: 0] += 1
                case .allowed:
                    result.allowed += 1
                case .skip:
                    break
                case .invalid:
                    result.invalid += 1
                    if result.firstInvalidLine == nil {
                        result.firstInvalidLine = String(decoding: UnsafeBufferPointer(rebasing: b[lo..<hi]), as: UTF8.self)
                    }
                }
            }
        }
        result.entries = v4.count + v6.count
        result.format = formats.max { $0.value < $1.value }?.key
        result.ranges = IPRangeSet(v4: v4, v6: v6)
        return result
    }

    /// One manually entered address, CIDR block or range (e.g. a ban typed in Settings).
    public static func parseEntry(_ text: String) -> IPRangeSet? {
        var s = text.trimmingCharacters(in: .whitespaces)
        s.makeContiguousUTF8()
        let parsed: Line? = s.utf8.withContiguousStorageIfAvailable { plain($0, 0, $0.count) } ?? nil
        switch parsed {
        case .v4(let r, _): return IPRangeSet(v4: [r])
        case .v6(let r, _): return IPRangeSet(v6: [r])
        default: return nil
        }
    }

    // MARK: Lines

    enum Line {
        case v4(IPRange<UInt32>, Format)
        case v6(IPRange<IPv6Number>, Format)
        case allowed, skip, invalid
    }

    /// Calls `body` with each line's trimmed [lo, hi) (CR, LF or CRLF endings; a UTF-8 BOM is skipped).
    static func forEachLine(_ b: UnsafeBufferPointer<UInt8>, _ body: (Int, Int) -> Void) {
        var i = b.count >= 3 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF ? 3 : 0
        while i < b.count {
            var end = i
            while end < b.count, b[end] != 0x0A, b[end] != 0x0D { end += 1 }
            var lo = i, hi = end
            while lo < hi, IPParse.isSpace(b[lo]) { lo += 1 }
            while hi > lo, IPParse.isSpace(b[hi - 1]) { hi -= 1 }
            if lo < hi { body(lo, hi) }
            i = end + 1
        }
    }

    static func parseLine(_ b: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int) -> Line {
        let c = b[lo]
        if c == 0x23 || c == 0x3B || (c == 0x2F && lo + 1 < hi && b[lo + 1] == 0x2F) { return .skip }  // # ; //

        // eMule DAT: the first comma-separated field is the range, the second the access level.
        if let comma = find(0x2C, b, lo, hi), let r = range(b, lo, comma, format: .dat) {
            let levelEnd = find(0x2C, b, comma + 1, hi) ?? hi
            if let level = integer(b, comma + 1, levelEnd), level > 127 { return .allowed }
            return r
        }
        if let r = plain(b, lo, hi) { return r }
        if let r = peerGuardian(b, lo, hi) { return r }
        return .invalid
    }

    /// A whole line that is a CIDR block, a single address or a `first-last` range.
    static func plain(_ b: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int) -> Line? {
        if let slash = find(0x2F, b, lo, hi) {
            guard let prefix = integer(b, slash + 1, hi), let address = IPParse.address(b, lo, slash) else { return nil }
            switch address {
            case .v4(let a): return a.cidr(prefix).map { .v4(IPRange($0.first, $0.last), .plain) }
            case .v6(let a): return a.cidr(prefix).map { .v6(IPRange($0.first, $0.last), .plain) }
            }
        }
        if find(0x2D, b, lo, hi) != nil { return range(b, lo, hi, format: .plain) }
        switch IPParse.address(b, lo, hi) {
        case .v4(let a): return .v4(IPRange(a, a), .plain)
        case .v6(let a): return .v6(IPRange(a, a), .plain)
        case nil: return nil
        }
    }

    /// `description:first-last`. IPv4: the address part follows the last colon. IPv6 addresses contain colons
    /// themselves, so the start address is the longest suffix of the text before the dash that parses. (A
    /// description made of hex digits, like "cafe:2001:db8::1-…", is ambiguous; it reads as a plain range.)
    static func peerGuardian(_ b: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int) -> Line? {
        guard let colon = findLast(0x3A, b, lo, hi) else { return nil }
        if case .v4(let r, _)? = range(b, colon + 1, hi, format: .p2p) { return .v4(r, .p2p) }
        guard let dash = findLast(0x2D, b, lo, hi), case .v6(let last)? = IPParse.address(b, dash + 1, hi) else { return nil }
        var i = lo
        while i < dash {
            if b[i] == 0x3A, case .v6(let first)? = IPParse.address(b, i + 1, dash) {
                return .v6(IPRange(first, last), .p2p)
            }
            i += 1
        }
        return nil
    }

    /// `first-last` or `first - last`, both of one family.
    static func range(_ b: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int, format: Format) -> Line? {
        guard let dash = find(0x2D, b, lo, hi),
              let first = IPParse.address(b, lo, dash), let last = IPParse.address(b, dash + 1, hi) else { return nil }
        switch (first, last) {
        case (.v4(let a), .v4(let z)): return .v4(IPRange(a, z), format)
        case (.v6(let a), .v6(let z)): return .v6(IPRange(a, z), format)
        default: return nil
        }
    }

    static func integer(_ b: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int) -> Int? {
        var lo = lo, hi = hi
        while lo < hi, IPParse.isSpace(b[lo]) { lo += 1 }
        while hi > lo, IPParse.isSpace(b[hi - 1]) { hi -= 1 }
        guard lo < hi, hi - lo <= 9 else { return nil }
        var v = 0
        for i in lo..<hi {
            guard b[i] >= 0x30, b[i] <= 0x39 else { return nil }
            v = v * 10 + Int(b[i] - 0x30)
        }
        return v
    }

    static func find(_ c: UInt8, _ b: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int) -> Int? {
        var i = lo
        while i < hi { if b[i] == c { return i }; i += 1 }
        return nil
    }

    static func findLast(_ c: UInt8, _ b: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int) -> Int? {
        var i = hi - 1
        while i >= lo { if b[i] == c { return i }; i -= 1 }
        return nil
    }
}
