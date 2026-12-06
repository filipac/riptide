import Foundation

/// What group rules look at, read before the torrent is added: from a .torrent file (bencode) or a
/// magnet link (`dn`, `tr`, `xl`).
public struct TorrentCandidate: Sendable, Equatable {
    public var name: String
    /// Lowercased tracker hosts, in announce order, without duplicates.
    public var trackerHosts: [String]
    /// File paths inside the torrent (pad files left out). Empty for magnets.
    public var files: [String]
    /// Total size in bytes; nil when unknown (magnets without `xl`).
    public var totalSize: Int64?

    public init(name: String, trackerHosts: [String] = [], files: [String] = [], totalSize: Int64? = nil) {
        self.name = name
        self.trackerHosts = trackerHosts
        self.files = files
        self.totalSize = totalSize
    }

    public static func parse(torrent data: Data) throws -> TorrentCandidate {
        let root = try Bencode.decode(data)
        guard let info = root["info"], info.dict != nil else {
            throw Bencode.DecodeError(description: "no info dictionary")
        }
        let name = info["name.utf-8"]?.string ?? info["name"]?.string ?? ""
        var urls: [String] = []
        if let announce = root["announce"]?.string { urls.append(announce) }
        for tier in root["announce-list"]?.list ?? [] {
            urls += (tier.list ?? []).compactMap(\.string)
        }
        var files: [String] = []
        var total: Int64 = 0
        if let list = info["files"]?.list {
            // v1 / hybrid multi-file. BEP 47 pad files carry attr "p" (older ones live under ".pad/").
            for f in list {
                let parts = (f["path.utf-8"] ?? f["path"])?.list?.compactMap(\.string) ?? []
                if (f["attr"]?.string ?? "").contains("p") || parts.first == ".pad" { continue }
                files.append(parts.joined(separator: "/"))
                total += f["length"]?.int ?? 0
            }
        } else if let length = info["length"]?.int {
            files = [name]
            total = length
        } else if let tree = info["file tree"]?.dict {
            // v2-only: nested dictionaries; a file is a node with an "" entry holding its length.
            walk(tree, path: [], files: &files, total: &total)
        }
        return TorrentCandidate(name: name, trackerHosts: hosts(urls), files: files, totalSize: total)
    }

    public static func parse(magnet link: String) -> TorrentCandidate {
        var name = "", urls: [String] = [], size: Int64?
        guard let q = link.firstIndex(of: "?") else { return TorrentCandidate(name: "") }
        for pair in link[link.index(after: q)...].split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let key = kv[0].lowercased(), raw = String(kv[1])
            switch key {
            case "dn": name = raw.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? raw
            case "xl": size = Int64(raw)
            case _ where key == "tr" || key.hasPrefix("tr."): urls.append(raw.removingPercentEncoding ?? raw)
            default: break
            }
        }
        return TorrentCandidate(name: name, trackerHosts: hosts(urls), totalSize: size)
    }

    private static func walk(_ node: [String: BValue], path: [String], files: inout [String], total: inout Int64) {
        for (key, value) in node.sorted(by: { $0.key < $1.key }) {
            guard let child = value.dict else { continue }
            if key.isEmpty {
                files.append(path.joined(separator: "/"))
                total += child["length"]?.int ?? 0
            } else {
                walk(child, path: path + [key], files: &files, total: &total)
            }
        }
    }

    private static func hosts(_ urls: [String]) -> [String] {
        var seen = Set<String>()
        return urls.compactMap { URL(string: $0)?.host?.lowercased() }.filter { seen.insert($0).inserted }
    }
}

/// Picks a group for a torrent added without one. Each rule belongs to a group; a rule matches when
/// every condition it sets matches (unset conditions are ignored; a rule with none never matches).
public struct GroupRule: Codable, Identifiable, Hashable, Sendable {
    public enum NameMatch: String, Codable, CaseIterable, Sendable { case contains, regex }

    public var id: UUID
    public var groupID: UUID
    public var enabled: Bool
    /// Any of these hosts; "filelist.io" also matches its subdomains (tracker.filelist.io).
    public var trackerHosts: [String]
    public var nameMatch: NameMatch
    /// Case-insensitive substring or regular expression; empty = any name.
    public var namePattern: String
    /// Any file with one of these extensions (without the dot, case-insensitive).
    public var fileExtensions: [String]
    /// Total size range in bytes (inclusive).
    public var minSize: Int64?
    public var maxSize: Int64?

    public init(id: UUID = UUID(), groupID: UUID, enabled: Bool = true, trackerHosts: [String] = [],
                nameMatch: NameMatch = .contains, namePattern: String = "", fileExtensions: [String] = [],
                minSize: Int64? = nil, maxSize: Int64? = nil) {
        self.id = id
        self.groupID = groupID
        self.enabled = enabled
        self.trackerHosts = trackerHosts
        self.nameMatch = nameMatch
        self.namePattern = namePattern
        self.fileExtensions = fileExtensions
        self.minSize = minSize
        self.maxSize = maxSize
    }

    private enum CodingKeys: String, CodingKey {
        case id, groupID, enabled, trackerHosts, nameMatch, namePattern, fileExtensions, minSize, maxSize
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        groupID = try c.decode(UUID.self, forKey: .groupID)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        trackerHosts = (try? c.decodeIfPresent([String].self, forKey: .trackerHosts)) ?? []
        nameMatch = (try? c.decodeIfPresent(NameMatch.self, forKey: .nameMatch)) ?? .contains
        namePattern = (try? c.decodeIfPresent(String.self, forKey: .namePattern)) ?? ""
        fileExtensions = (try? c.decodeIfPresent([String].self, forKey: .fileExtensions)) ?? []
        minSize = try? c.decodeIfPresent(Int64.self, forKey: .minSize)
        maxSize = try? c.decodeIfPresent(Int64.self, forKey: .maxSize)
    }

    private var hosts: [String] { trackerHosts.map(Self.normalizeHost).filter { !$0.isEmpty } }
    private var extensions: [String] { fileExtensions.map(Self.normalizeExtension).filter { !$0.isEmpty } }
    private var pattern: String { namePattern.trimmingCharacters(in: .whitespaces) }

    public var hasConditions: Bool {
        !hosts.isEmpty || !pattern.isEmpty || !extensions.isEmpty || minSize != nil || maxSize != nil
    }

    /// Why the name pattern can't be used (invalid regular expression), nil when fine.
    public var patternError: String? {
        guard nameMatch == .regex, !pattern.isEmpty else { return nil }
        do { _ = try NSRegularExpression(pattern: pattern) } catch { return "Invalid regular expression" }
        return nil
    }

    public func matches(_ t: TorrentCandidate) -> Bool {
        guard hasConditions else { return false }
        let hosts = hosts
        if !hosts.isEmpty, !t.trackerHosts.contains(where: { h in hosts.contains { h == $0 || h.hasSuffix("." + $0) } }) {
            return false
        }
        if !pattern.isEmpty {
            switch nameMatch {
            case .contains:
                if t.name.range(of: pattern, options: [.caseInsensitive, .diacriticInsensitive]) == nil { return false }
            case .regex:
                guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                      re.firstMatch(in: t.name, range: NSRange(t.name.startIndex..., in: t.name)) != nil else { return false }
            }
        }
        let extensions = extensions
        if !extensions.isEmpty,
           !t.files.contains(where: { extensions.contains(($0 as NSString).pathExtension.lowercased()) }) {
            return false
        }
        if minSize != nil || maxSize != nil {
            guard let size = t.totalSize else { return false }
            if let minSize, size < minSize { return false }
            if let maxSize, size > maxSize { return false }
        }
        return true
    }

    /// "https://tracker.example.org:443/announce", "example.org:6969" or " Example.org " → "example.org".
    public static func normalizeHost(_ s: String) -> String {
        let trimmed = s.trimmingCharacters(in: .whitespaces).lowercased()
        if trimmed.contains("://") { return URL(string: trimmed)?.host ?? "" }
        let hostPort = trimmed.split(separator: "/").first.map(String.init) ?? ""
        return hostPort.split(separator: ":").first.map(String.init) ?? ""
    }

    /// ".MKV" → "mkv".
    public static func normalizeExtension(_ s: String) -> String {
        var e = s.trimmingCharacters(in: .whitespaces).lowercased()
        while e.hasPrefix(".") { e.removeFirst() }
        return e
    }

    /// The first enabled rule, in list order, whose group still exists and which matches.
    public static func firstMatch(_ rules: [GroupRule], for t: TorrentCandidate, groups: Set<UUID>) -> GroupRule? {
        rules.first { $0.enabled && groups.contains($0.groupID) && $0.matches(t) }
    }
}
