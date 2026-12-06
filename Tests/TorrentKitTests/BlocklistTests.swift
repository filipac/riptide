import Foundation
import Testing
import zlib
@testable import TorrentKit

private func v4(_ s: String) -> UInt32 {
    guard case .v4(let v)? = IPAddress(s) else { Issue.record("not IPv4: \(s)"); return 0 }
    return v
}

private func v6(_ s: String) -> IPv6Number {
    guard case .v6(let v)? = IPAddress(s) else { Issue.record("not IPv6: \(s)"); return IPv6Number(hi: 0, lo: 0) }
    return v
}

private func parse(_ text: String) throws -> BlocklistParser.Result { try BlocklistParser.parse(Data(text.utf8)) }

private func strings(_ set: IPRangeSet) -> [String] { set.filterRanges.map { "\($0.first)-\($0.last)" } }

struct BlocklistFormatTests {
    @Test func peerGuardianP2P() throws {
        let r = try parse("""
        # PeerGuardian list
        Bad Corp:1.2.3.0-1.2.3.255
        Weird: name: with colons, and commas:10.0.0.1-10.0.0.9\r
        Some-Company/Inc:192.168.0.0 - 192.168.0.255

        not a range
        """)
        #expect(r.format == .p2p)
        #expect(strings(r.ranges) == ["1.2.3.0-1.2.3.255", "10.0.0.1-10.0.0.9", "192.168.0.0-192.168.0.255"])
        #expect(r.invalid == 1)
        #expect(r.firstInvalidLine == "not a range")
    }

    @Test func peerGuardianIPv6() throws {
        let r = try parse("Example v6:2001:db8::-2001:db8::ffff\nbad-net:2001:db8:1::1-2001:db8:1::5\n")
        #expect(r.ranges.v6.count == 2)
        #expect(r.ranges.v6.first == IPRange(v6("2001:db8::"), v6("2001:db8::ffff")))
        // The start address is the longest suffix after a colon that parses ("2001:db8:1::1", not "db8:1::1").
        #expect(r.ranges.v6.last == IPRange(v6("2001:db8:1::1"), v6("2001:db8:1::5")))
    }

    @Test func eMuleDAT() throws {
        let r = try parse("""
        // eMule ipfilter.dat
        001.002.003.000 - 001.002.003.255 , 000 , Bad people
        010.000.000.000 - 010.000.000.255 , 127 , Still blocked
        011.000.000.000 - 011.000.000.255 , 128 , Allowed (level above 127)
        012.000.000.000 - 012.000.000.010 , 100
        2001:db8:: - 2001:db8::ff , 0 , IPv6
        """)
        #expect(r.format == .dat)
        #expect(strings(r.ranges) == ["1.2.3.0-1.2.3.255", "10.0.0.0-10.0.0.255", "12.0.0.0-12.0.0.10",
                                      "2001:db8::-2001:db8::ff"])
        #expect(r.allowed == 1)
        #expect(r.invalid == 0)
    }

    @Test func plainCIDRAndAddresses() throws {
        let r = try parse("""
        # plain list
        1.2.3.0/24
        5.6.7.8
        9.9.9.9-9.9.9.1
        2001:db8::/32
        2001:db8:ffff:ffff::1
        """)
        #expect(r.format == .plain)
        // 2001:db8:ffff:ffff::1 lies inside 2001:db8::/32 and is merged away.
        #expect(strings(r.ranges) == ["1.2.3.0-1.2.3.255", "5.6.7.8-5.6.7.8", "9.9.9.1-9.9.9.9",
                                      "2001:db8::-2001:db8:ffff:ffff:ffff:ffff:ffff:ffff"])
    }

    @Test func cidrExpansion() {
        let base = v4("10.20.30.40")
        #expect(base.cidr(24)! == (v4("10.20.30.0"), v4("10.20.30.255")))
        #expect(base.cidr(32)! == (base, base))
        #expect(base.cidr(31)! == (v4("10.20.30.40"), v4("10.20.30.41")))
        #expect(base.cidr(8)! == (v4("10.0.0.0"), v4("10.255.255.255")))
        #expect(base.cidr(0)! == (0, .max))
        #expect(base.cidr(33) == nil)

        let a = v6("2001:db8:1234:5678:9abc:def0:1234:5678")
        #expect(a.cidr(128)! == (a, a))
        #expect(a.cidr(64)! == (v6("2001:db8:1234:5678::"), v6("2001:db8:1234:5678:ffff:ffff:ffff:ffff")))
        #expect(a.cidr(65)! == (v6("2001:db8:1234:5678:8000::"), v6("2001:db8:1234:5678:ffff:ffff:ffff:ffff")))
        #expect(a.cidr(48)! == (v6("2001:db8:1234::"), v6("2001:db8:1234:ffff:ffff:ffff:ffff:ffff")))
        #expect(a.cidr(0)! == (IPv6Number(hi: 0, lo: 0), IPv6Number(hi: .max, lo: .max)))
        #expect(a.cidr(129) == nil)
    }

    @Test func manualEntries() {
        #expect(BlocklistParser.parseEntry("  1.2.3.4 ").map(strings) == ["1.2.3.4-1.2.3.4"])
        #expect(BlocklistParser.parseEntry("1.2.3.0/30").map(strings) == ["1.2.3.0-1.2.3.3"])
        #expect(BlocklistParser.parseEntry("2001:db8::1").map(strings) == ["2001:db8::1-2001:db8::1"])
        #expect(BlocklistParser.parseEntry("1.2.3.4-1.2.3.9").map(strings) == ["1.2.3.4-1.2.3.9"])
        #expect(BlocklistParser.parseEntry("1.2.3.256") == nil)
        #expect(BlocklistParser.parseEntry("1.2.3.4-2001:db8::1") == nil)
        #expect(BlocklistParser.parseEntry("hello") == nil)
    }

    @Test func addressParsing() {
        #expect(IPAddress("001.002.003.004") == .v4(0x0102_0304))
        #expect(IPAddress("255.255.255.255") == .v4(.max))
        #expect(IPAddress("1.2.3") == nil)
        #expect(IPAddress("1.2.3.4.5") == nil)
        #expect(IPAddress("1.2.3.1000") == nil)
        #expect(IPAddress("[2001:db8::1]") == .v6(IPv6Number(hi: 0x2001_0DB8_0000_0000, lo: 1)))
        #expect(IPAddress("::ffff:1.2.3.4") == .v6(IPv6Number(hi: 0, lo: 0xFFFF_0102_0304)))
        #expect(IPAddress("2001:db8::g") == nil)
        #expect(IPAddress("2001:db8::1")?.description == "2001:db8::1")
        #expect(IPAddress("10.0.0.1")?.description == "10.0.0.1")
    }

    @Test func htmlInsteadOfAListIsRejected() {
        #expect(throws: BlocklistParser.Failure.noRanges(sample: "<!DOCTYPE html>")) {
            try parse("<!DOCTYPE html>\n<html><body>Not found</body></html>\n")
        }
        #expect(throws: BlocklistParser.Failure.noRanges(sample: nil)) { try parse("# only comments\n\n") }
    }
}

struct BlocklistRangeTests {
    @Test func mergesOverlappingAdjacentAndContainedRanges() {
        let merged = IPRange.merge([
            IPRange(v4("10.0.0.50"), v4("10.0.0.60")),
            IPRange(v4("10.0.0.0"), v4("10.0.0.10")),
            IPRange(v4("10.0.0.11"), v4("10.0.0.20")),    // touches the previous one
            IPRange(v4("10.0.0.5"), v4("10.0.0.7")),      // contained
            IPRange(v4("10.0.0.55"), v4("10.0.0.70")),    // overlaps
            IPRange(v4("10.0.0.72"), v4("10.0.0.80")),    // gap of one address: stays separate
        ])
        #expect(merged.map { "\($0.first.ipString)-\($0.last.ipString)" }
                == ["10.0.0.0-10.0.0.20", "10.0.0.50-10.0.0.70", "10.0.0.72-10.0.0.80"])
    }

    @Test func mergeHandlesTheEndOfTheAddressSpace() {
        let merged = IPRange.merge([IPRange(v4("255.255.255.0"), .max), IPRange(v4("255.255.255.255"), .max),
                                    IPRange(0, 0)])
        #expect(merged == [IPRange(0, 0), IPRange(v4("255.255.255.0"), .max)])
        let top = IPv6Number(hi: .max, lo: .max)
        #expect(IPRange.merge([IPRange(top, top), IPRange(v6("ffff:ffff:ffff:ffff::"), top)])
                == [IPRange(v6("ffff:ffff:ffff:ffff::"), top)])
    }

    @Test func ipv6RangesMergeAcrossTheLow64Bits() {
        let set = IPRangeSet(v6: [
            IPRange(v6("2001:db8::"), v6("2001:db8::ffff:ffff:ffff:ffff")),
            IPRange(v6("2001:db8:0:1::"), v6("2001:db8:0:1::ff")),   // starts right after the first: carry into hi
            IPRange(v6("fe80::"), v6("fe80::1")),
        ])
        #expect(strings(set) == ["2001:db8::-2001:db8:0:1::ff", "fe80::-fe80::1"])
        #expect(set.contains(.v6(v6("2001:db8:0:1::80"))))
        #expect(!set.contains(.v6(v6("2001:db8:0:1::100"))))
        #expect(!set.contains(.v6(v6("::1"))))
    }

    @Test func unionAndLookup() {
        let a = IPRangeSet(v4: [IPRange(v4("1.0.0.0"), v4("1.0.0.255"))])
        let b = IPRangeSet(v4: [IPRange(v4("1.0.0.128"), v4("1.0.1.10")), IPRange(v4("8.8.8.8"), v4("8.8.8.8"))],
                           v6: [IPRange(v6("::1"), v6("::1"))])
        let u = IPRangeSet.union([a, b])
        #expect(strings(u) == ["1.0.0.0-1.0.1.10", "8.8.8.8-8.8.8.8", "::1-::1"])
        #expect(u.count == 3)
        #expect(u.contains(IPAddress("1.0.1.0")!))
        #expect(!u.contains(IPAddress("1.0.1.11")!))
        #expect(u.contains(IPAddress("8.8.8.8")!))
        #expect(!u.contains(IPAddress("8.8.8.7")!))
        #expect(!IPRangeSet().contains(IPAddress("8.8.8.8")!))
    }
}

struct BlocklistArchiveTests {
    // Written by Python's gzip module (header with a file name) and zipfile module (a directory, a deflated
    // eMule list and a stored readme), to check interoperability with real archives.
    static let gzipFixture = "H4sICAAAAAAC/2xldmVsMS50eHQAU1bISS1LzTFUKE7MLchJ5XJKTFFwzi8qsDLUM9Iz1jPQhdBGpqZc/iUZqUVWhgZ6YKgLZYBkAM/OkBZFAAAA"
    static let zipFixture = "UEsDBBQAAAAIAOqahl0AAAAAAgAAAAAAAAAHAAAAZm9sZGVyLwMAUEsDBBQAAAAIAOqahl0aDQtsOQAAAGAAAAAPAAAAZm9sZGVyL2xpc3QuZGF0MzAw1DMwMAJiYyA2UNBVMEASMTI1VdBRAInrKDglpnAZGBqAVMEwSDWSCES1EVi1Y05OfnlqChcAUEsDBBQAAAAAAOqahl3xPYPGDQAAAA0AAAAKAAAAcmVhZG1lLnR4dHNlZSBsaXN0LmRhdApQSwECFAMUAAAACADqmoZdAAAAAAIAAAAAAAAABwAAAAAAAAAAABAA/UEAAAAAZm9sZGVyL1BLAQIUAxQAAAAIAOqahl0aDQtsOQAAAGAAAAAPAAAAAAAAAAAAAACAAScAAABmb2xkZXIvbGlzdC5kYXRQSwECFAMUAAAAAADqmoZd8T2Dxg0AAAANAAAACgAAAAAAAAAAAAAAgAGNAAAAcmVhZG1lLnR4dFBLBQYAAAAAAwADAKoAAADCAAAAAAA="

    @Test func gzipList() throws {
        let r = try BlocklistParser.parse(Data(base64Encoded: Self.gzipFixture)!)
        #expect(r.format == .p2p)
        #expect(strings(r.ranges) == ["1.2.3.0-1.2.3.255", "10.0.0.0-10.0.0.255"])
    }

    @Test func concatenatedGzipMembers() throws {
        let one = Data(base64Encoded: Self.gzipFixture)!
        let second = try gzip(Data("2001:db8::/48\n".utf8))
        let r = try BlocklistParser.parse(one + second)
        #expect(r.ranges.v4.count == 2)
        #expect(r.ranges.v6.count == 1)
    }

    @Test func zipList() throws {
        let r = try BlocklistParser.parse(Data(base64Encoded: Self.zipFixture)!)
        #expect(r.format == .dat)
        #expect(strings(r.ranges) == ["1.2.3.0-1.2.3.255"])
        #expect(r.allowed == 1)
        #expect(r.invalid == 1)  // the readme line
    }

    @Test func damagedArchivesThrow() {
        let gz = Data(base64Encoded: Self.gzipFixture)!
        #expect(throws: Archive.Failure.self) { try Archive.unpack(gz.prefix(gz.count - 20)) }
        let zip = Data(base64Encoded: Self.zipFixture)!
        #expect(throws: Archive.Failure.self) { try Archive.unpack(zip.prefix(60)) }
    }

    /// gzip via zlib (windowBits 31 = gzip wrapper).
    func gzip(_ data: Data) throws -> Data {
        var stream = z_stream()
        #expect(deflateInit2_(&stream, Z_BEST_COMPRESSION, Z_DEFLATED, 31, 8, Z_DEFAULT_STRATEGY, zlibVersion(),
                              Int32(MemoryLayout<z_stream>.size)) == Z_OK)
        defer { deflateEnd(&stream) }
        var input = [UInt8](data)
        var output = [UInt8](repeating: 0, count: data.count + 1024)
        let produced = input.withUnsafeMutableBufferPointer { inBuf in
            output.withUnsafeMutableBufferPointer { outBuf in
                stream.next_in = inBuf.baseAddress
                stream.avail_in = uInt(inBuf.count)
                stream.next_out = outBuf.baseAddress
                stream.avail_out = uInt(outBuf.count)
                _ = deflate(&stream, Z_FINISH)
                return outBuf.count - Int(stream.avail_out)
            }
        }
        return Data(output.prefix(produced))
    }
}

struct TransmissionBlocklistTests {
    /// One `tr_address` as Transmission 4.x dumps it: type byte, 3 bytes padding (garbage here, as in memory),
    /// then the 16-byte address union in network order.
    func trAddress(_ address: IPAddress) -> [UInt8] {
        var out: [UInt8] = []
        switch address {
        case .v4(let v):
            out = [0, 0xAA, 0xBB, 0xCC, UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]
            out += [UInt8](repeating: 0x55, count: 12)  // unused part of the union
        case .v6(let v):
            out = [1, 0xAA, 0xBB, 0xCC]
            for i in 0..<8 { out.append(UInt8(truncatingIfNeeded: v.hi >> (56 - 8 * i))) }
            for i in 0..<8 { out.append(UInt8(truncatingIfNeeded: v.lo >> (56 - 8 * i))) }
        }
        return out
    }

    func v3Bin() -> Data {
        var d = Data("-tr-blocklist-file-format-v3-".utf8)
        d += trAddress(.v4(v4("1.2.3.0"))) + trAddress(.v4(v4("1.2.3.255")))
        d += trAddress(.v4(v4("5.0.0.0"))) + trAddress(.v4(v4("5.0.0.9")))
        d += trAddress(.v6(v6("2001:db8::"))) + trAddress(.v6(v6("2001:db8::ff")))
        return d
    }

    /// Transmission 2.x/3.x: headerless `uint32 begin, end` pairs, little-endian host order.
    func legacyBin(_ ranges: [(UInt32, UInt32)]) -> Data {
        var d = Data()
        for (a, z) in ranges {
            withUnsafeBytes(of: a.littleEndian) { d.append(contentsOf: $0) }
            withUnsafeBytes(of: z.littleEndian) { d.append(contentsOf: $0) }
        }
        return d
    }

    @Test func readsTransmission4Bin() throws {
        let r = try BlocklistParser.parse(v3Bin())
        #expect(r.format == .transmission)
        #expect(strings(r.ranges) == ["1.2.3.0-1.2.3.255", "5.0.0.0-5.0.0.9", "2001:db8::-2001:db8::ff"])
        #expect(r.invalid == 0)
        // The fixture writer used elsewhere produces the same layout.
        #expect(try BlocklistParser.parse(TransmissionBlocklists.compiledData(r.ranges)).ranges == r.ranges)
    }

    @Test func readsLegacyBin() throws {
        let r = try BlocklistParser.parse(legacyBin([(v4("1.2.3.0"), v4("1.2.3.255")), (v4("9.0.0.0"), v4("9.0.0.1"))]))
        #expect(r.format == .transmission)
        #expect(strings(r.ranges) == ["1.2.3.0-1.2.3.255", "9.0.0.0-9.0.0.1"])
    }

    @Test func scanPrefersTextSourcesOverTheirCompiledCopy() throws {
        let dir = try makeTempDir("tr-blocklists")
        defer { try? FileManager.default.removeItem(at: dir) }
        try v3Bin().write(to: dir.appendingPathComponent("blocklist.bin"))
        try Data("Bad:1.2.3.0-1.2.3.255\nWorse:6.6.6.0-6.6.6.255\n".utf8).write(to: dir.appendingPathComponent("level1"))
        try Data("-tr-blocklist-file-format-v3-".utf8).write(to: dir.appendingPathComponent("level1.bin"))  // stale, ignored
        try legacyBin([(v4("7.0.0.0"), v4("7.0.0.255"))]).write(to: dir.appendingPathComponent("old.bin"))
        try Data("junk".utf8).write(to: dir.appendingPathComponent(".DS_Store"))
        try Data("nothing useful\n".utf8).write(to: dir.appendingPathComponent("notes.txt"))

        let found = TransmissionBlocklists.scan(dir)
        #expect(found.map(\.name) == ["blocklist", "level1", "old"])
        #expect(found.map(\.isCompiled) == [true, false, true])
        #expect(found.map(\.rangeCount) == [3, 2, 1])
        #expect(found[1].file.lastPathComponent == "level1")
        #expect(TransmissionBlocklists.scan(dir.appendingPathComponent("missing")).isEmpty)
    }

    @Test func readsBlocklistPreferences() {
        let p = TransmissionBlocklists.Preferences(["BlocklistURL": "https://example.org/list.gz", "BlocklistNew": true,
                                                    "BlocklistAutoUpdate": false])
        #expect(p.url == "https://example.org/list.gz")
        #expect(p.enabled)
        #expect(!p.autoUpdate)
        #expect(TransmissionBlocklists.Preferences([:]).url == nil)
    }
}

struct CountryDatabaseTests {
    static let csv = """
    1.0.0.0,1.0.0.255,AU
    1.0.1.0,1.0.3.255,CN
    "5.2.64.0","5.2.127.255","RO"
    10.0.0.0,10.255.255.255,ZZ
    2001:200::,2001:200:ffff:ffff:ffff:ffff:ffff:ffff,JP
    2a02:2f00::,2a02:2fff:ffff:ffff:ffff:ffff:ffff:ffff,ro
    not,a,row
    """

    @Test func looksUpIPv4AndIPv6() throws {
        let db = try CountryDatabase(csv: Data(Self.csv.utf8))
        #expect(db.rangeCount == 6)
        #expect(db.country(for: "1.0.0.0") == "AU")
        #expect(db.country(for: "1.0.0.255") == "AU")
        #expect(db.country(for: "1.0.2.7") == "CN")
        #expect(db.country(for: "1.0.4.0") == nil)        // gap
        #expect(db.country(for: "0.255.255.255") == nil)  // before the first range
        #expect(db.country(for: "5.2.100.1") == "RO")
        #expect(db.country(for: "10.1.2.3") == nil)       // ZZ = unknown
        #expect(db.country(for: "2001:200:1::1") == "JP")
        #expect(db.country(for: "2a02:2f0e::5") == "RO")
        #expect(db.country(for: "2a03::1") == nil)
        #expect(db.country(for: "::ffff:5.2.64.9") == "RO")  // IPv4-mapped
        #expect(db.country(for: "garbage") == nil)
    }

    @Test func readsGzipAndUnsortedRows() throws {
        let unsorted = "8.8.8.0,8.8.8.255,US\n1.0.0.0,1.0.0.255,AU\n"
        let gz = try BlocklistArchiveTests().gzip(Data(unsorted.utf8))
        let db = try CountryDatabase(csv: gz)
        #expect(db.country(for: "8.8.8.8") == "US")
        #expect(db.country(for: "1.0.0.1") == "AU")
        #expect(throws: CountryDatabase.Failure.self) { try CountryDatabase(csv: Data("a,b,c\n".utf8)) }
    }

    @Test func flagsAndDownloadURL() {
        #expect(CountryDatabase.flag("RO") == "🇷🇴")
        #expect(CountryDatabase.flag("us") == "🇺🇸")
        #expect(CountryDatabase.flag("R") == "")
        #expect(CountryDatabase.flag("1A") == "")
        let date = ISO8601DateFormatter().date(from: "2026-12-06T10:00:00Z")!
        #expect(CountryDatabase.downloadURL(for: date).absoluteString
                == "https://download.db-ip.com/free/dbip-country-lite-2026-12.csv.gz")
    }
}

struct BlocklistStateTests {
    @Test func emptyStateHasNoRules() {
        var s = BlocklistState()
        #expect(!s.hasRules)
        s.sources.append(BlocklistSource(name: "x", kind: .url, location: "https://example.org/x"))
        s.sources[0].enabled = false
        #expect(!s.hasRules)
        s.bans.append(BannedPeer(address: "1.2.3.4"))
        #expect(s.hasRules)
        #expect(strings(s.banRanges) == ["1.2.3.4-1.2.3.4"])
    }

    @Test func dueSourcesFollowTheIntervalAndBackOffAfterFailures() {
        let now = Date()
        var s = BlocklistState()
        var fresh = BlocklistSource(name: "fresh", kind: .url, location: "https://a")
        fresh.lastUpdated = now.addingTimeInterval(-86_400)
        var stale = BlocklistSource(name: "stale", kind: .url, location: "https://b")
        stale.lastUpdated = now.addingTimeInterval(-8 * 86_400)
        var failing = BlocklistSource(name: "failing", kind: .url, location: "https://c")
        failing.lastAttempt = now.addingTimeInterval(-60)
        var changedFile = BlocklistSource(name: "file", kind: .file, location: "/lists/changed")
        changedFile.lastUpdated = now.addingTimeInterval(-3600)
        var sameFile = BlocklistSource(name: "file2", kind: .file, location: "/lists/same")
        sameFile.lastUpdated = now
        var disabled = stale
        disabled.id = UUID()
        disabled.enabled = false
        s.sources = [fresh, stale, failing, changedFile, sameFile, disabled]
        let modified = { (path: String) -> Date? in path == "/lists/changed" ? now : now.addingTimeInterval(-7200) }

        #expect(s.dueSources(at: now, fileModified: modified) == [stale.id, changedFile.id])
        s.updateIntervalDays = 0
        #expect(s.dueSources(at: now, fileModified: modified).isEmpty)
    }

    @Test func countryDatabaseRefreshesMonthly() {
        let now = Date()
        var s = BlocklistState()
        #expect(!s.countryDatabaseDue(at: now))
        s.countriesEnabled = true
        #expect(s.countryDatabaseDue(at: now))
        s.countryUpdated = now.addingTimeInterval(-10 * 86_400)
        #expect(!s.countryDatabaseDue(at: now))
        s.countryUpdated = now.addingTimeInterval(-31 * 86_400)
        #expect(s.countryDatabaseDue(at: now))
        s.countryLastAttempt = now.addingTimeInterval(-600)
        #expect(!s.countryDatabaseDue(at: now))
    }

    @Test func decodingToleratesMissingKeys() throws {
        let s = try JSONDecoder().decode(BlocklistState.self, from: Data("""
        {"sources":[{"id":"6F1B2A55-0000-4000-8000-000000000001","name":"level1","kind":"url","location":"https://x"}]}
        """.utf8))
        #expect(s.sources.first?.enabled == true)
        #expect(s.updateIntervalDays == 7)
        #expect(!s.countriesEnabled)
        #expect(BlocklistSource.name(forURL: "https://list.iblocklist.com/?list=ydxerpxkpcfqjaybcssw&fileformat=p2p")
                == "ydxerpxkpcfqjaybcssw")
        #expect(BlocklistSource.name(forURL: "https://example.org/lists/level1.gz") == "level1.gz")
        #expect(BlocklistSource.name(forURL: "https://example.org/") == "example.org")
    }
}

struct BlocklistSessionTests {
    /// The literals IPRangeSet hands to the bridge are all accepted by libtorrent (including the extremes).
    @Test func parsedRangesReachLibtorrent() throws {
        let root = try makeTempDir("blocklist-session")
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try parse("""
        Zero:0.0.0.0-0.255.255.255
        Top:255.255.255.0-255.255.255.255
        1.2.3.0/24
        2001:db8::/32
        ::ffff:0:0/96
        ffff:ffff:ffff:ffff::/64
        """)
        #expect(list.ranges.count == 6)
        let session = try TorrentSession(stateDirectory: root.appendingPathComponent("state"), settings: loopbackSettings())
        defer { session.close() }
        #expect(session.setIPFilter(list.ranges.filterRanges) == list.ranges.count)
    }
}
