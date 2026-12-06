import Foundation

/// Transmission's blocklists, read-only.
///
/// Transmission keeps them in `~/Library/Application Support/Transmission/blocklists`:
/// - `blocklist.bin`: the list the Mac app downloads from its blocklist URL (it stores only the compiled form).
/// - Any other file is a text list the user dropped in (P2P, DAT or CIDR, the formats `BlocklistParser` reads);
///   Transmission compiles it to `<name>.bin` next to it and rebuilds that whenever the text is newer.
///
/// Compiled `.bin` formats:
/// - Transmission 4.x: the ASCII prefix `-tr-blocklist-file-format-v3-` followed by sorted, merged
///   `std::pair<tr_address, tr_address>` records dumped from memory: 40 bytes each, two 20-byte `tr_address`es of
///   `{ uint8 type (0 = IPv4, 1 = IPv6, older builds: a 4-byte enum), 3 bytes padding, 16-byte union of in6_addr /
///   in_addr }`, addresses in network byte order (IPv4 in the first 4 bytes of the union).
/// - Transmission 2.x–3.x: no header, IPv4 only, `struct { uint32 begin, end }` in host (little-endian) order.
public enum TransmissionBlocklists {
    public static let compiledPrefix = Data("-tr-blocklist-file-format-v3-".utf8)

    public static var defaultDirectory: URL {
        TransmissionImporter.defaultDirectory.appendingPathComponent("blocklists", isDirectory: true)
    }

    /// A list Transmission has, ready to import.
    public struct Found: Sendable, Hashable, Identifiable {
        public var id: URL { file }
        /// "blocklist", "level1", …
        public let name: String
        /// The file to read: a text source is preferred over its compiled `.bin`.
        public let file: URL
        public let isCompiled: Bool
        public let rangeCount: Int
        public let modified: Date?
    }

    /// The Mac app's blocklist preferences (`org.m0k.transmission`).
    public struct Preferences: Sendable, Equatable {
        public var url: String?
        public var enabled = false
        public var autoUpdate = false

        public init(_ d: [String: Any]) {
            url = (d["BlocklistURL"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            enabled = (d["BlocklistNew"] as? NSNumber)?.boolValue ?? false
            autoUpdate = (d["BlocklistAutoUpdate"] as? NSNumber)?.boolValue ?? false
        }
    }

    /// Lists in `directory` that contain at least one range.
    public static func scan(_ directory: URL = defaultDirectory) -> [Found] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return [] }
        let visible = Set(names.filter { !$0.hasPrefix(".") })
        var found: [Found] = []
        for name in visible.sorted() {
            let isBin = name.hasSuffix(".bin")
            // Transmission rebuilds `x.bin` from `x`; the text has the same ranges, so read that.
            if isBin, visible.contains(String(name.dropLast(4))) { continue }
            let url = directory.appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue,
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let parsed = try? BlocklistParser.parse(data) else { continue }
            let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            found.append(Found(name: isBin ? String(name.dropLast(4)) : name, file: url,
                               isCompiled: parsed.format == .transmission, rangeCount: parsed.ranges.count,
                               modified: modified))
        }
        return found
    }

    // MARK: Compiled files

    /// True for both `.bin` generations. Text lists never contain NUL bytes, old headerless files always do
    /// (the high bytes of little-endian addresses), so those are told apart by content, not by file name.
    static func isCompiled(_ data: Data) -> Bool {
        if data.starts(with: compiledPrefix) { return true }
        guard !data.isEmpty, data.count % 8 == 0, !data.starts(with: [0xFF, 0xFE]), !data.starts(with: [0xFE, 0xFF])
        else { return false }
        return data.prefix(4096).contains(0)
    }

    static func parseCompiled(_ data: Data) -> BlocklistParser.Result {
        var v4: [IPRange<UInt32>] = []
        var v6: [IPRange<IPv6Number>] = []
        var result = BlocklistParser.Result()
        result.format = .transmission
        data.withUnsafeBytes { raw in
            if data.starts(with: compiledPrefix) {
                let recordSize = 40
                var o = compiledPrefix.count
                while o + recordSize <= raw.count {
                    let first = address(raw, o), last = address(raw, o + 20)
                    switch (first, last) {
                    case (.v4(let a)?, .v4(let z)?): v4.append(IPRange(a, z))
                    case (.v6(let a)?, .v6(let z)?): v6.append(IPRange(a, z))
                    default: result.invalid += 1
                    }
                    o += recordSize
                }
                if o != raw.count { result.invalid += 1 }
            } else {
                var o = 0
                while o + 8 <= raw.count {
                    let a = raw.loadUnaligned(fromByteOffset: o, as: UInt32.self).littleEndian
                    let z = raw.loadUnaligned(fromByteOffset: o + 4, as: UInt32.self).littleEndian
                    v4.append(IPRange(a, z))
                    o += 8
                }
            }
        }
        result.entries = v4.count + v6.count
        result.ranges = IPRangeSet(v4: v4, v6: v6)
        return result
    }

    /// One 20-byte `tr_address`.
    private static func address(_ raw: UnsafeRawBufferPointer, _ o: Int) -> IPAddress? {
        switch raw[o] {
        case 0: return .v4(UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: o + 4, as: UInt32.self)))
        case 1: return .v6(IPv6Number(bytes: UnsafeRawBufferPointer(rebasing: raw[(o + 4)..<(o + 20)])))
        default: return nil
        }
    }

    /// Writes a 4.x `.bin` in the layout Transmission produces (test fixtures).
    static func compiledData(_ ranges: IPRangeSet) -> Data {
        var out = compiledPrefix
        func append(_ address: IPAddress) {
            var record = [UInt8](repeating: 0, count: 20)
            switch address {
            case .v4(let v):
                record[0] = 0
                withUnsafeBytes(of: v.bigEndian) { for i in 0..<4 { record[4 + i] = $0[i] } }
            case .v6(let v):
                record[0] = 1
                withUnsafeBytes(of: v.hi.bigEndian) { for i in 0..<8 { record[4 + i] = $0[i] } }
                withUnsafeBytes(of: v.lo.bigEndian) { for i in 0..<8 { record[12 + i] = $0[i] } }
            }
            out.append(contentsOf: record)
        }
        for r in ranges.v4 { append(.v4(r.first)); append(.v4(r.last)) }
        for r in ranges.v6 { append(.v6(r.first)); append(.v6(r.last)) }
        return out
    }
}
