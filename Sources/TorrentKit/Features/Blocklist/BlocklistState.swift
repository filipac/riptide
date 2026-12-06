import Foundation

/// One blocklist: a URL downloaded periodically or a local file re-read when it changes.
/// The last good copy lives in the app's state folder, so a failed update keeps the old ranges.
public struct BlocklistSource: Codable, Identifiable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case url, file }

    public var id = UUID()
    public var name: String
    public var kind: Kind
    /// The URL (kind .url) or file path (kind .file).
    public var location: String
    public var enabled = true
    public var rangeCount = 0
    public var format: BlocklistParser.Format?
    /// When the current copy was fetched.
    public var lastUpdated: Date?
    /// When a fetch was last tried (successful or not); failures are retried after `BlocklistState.retryDelay`.
    public var lastAttempt: Date?
    public var lastError: String?
    public var fromTransmission = false

    public init(name: String, kind: Kind, location: String) {
        self.name = name
        self.kind = kind
        self.location = location
    }

    /// A short name for a list URL: iblocklist's `list=` parameter, else the file name, else the host.
    public static func name(forURL string: String) -> String {
        guard let c = URLComponents(string: string) else { return string }
        if let list = c.queryItems?.first(where: { $0.name == "list" })?.value, !list.isEmpty { return list }
        let last = (c.path as NSString).lastPathComponent
        if !last.isEmpty, last != "/" { return last }
        return c.host ?? string
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, location, enabled, rangeCount, format, lastUpdated, lastAttempt, lastError, fromTransmission
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decode(Kind.self, forKey: .kind)
        location = try c.decode(String.self, forKey: .location)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        rangeCount = (try? c.decodeIfPresent(Int.self, forKey: .rangeCount)) ?? 0
        format = try? c.decodeIfPresent(BlocklistParser.Format.self, forKey: .format)
        lastUpdated = try? c.decodeIfPresent(Date.self, forKey: .lastUpdated)
        lastAttempt = try? c.decodeIfPresent(Date.self, forKey: .lastAttempt)
        lastError = try? c.decodeIfPresent(String.self, forKey: .lastError)
        fromTransmission = (try? c.decodeIfPresent(Bool.self, forKey: .fromTransmission)) ?? false
    }
}

/// A manually banned address, CIDR block or range (usually one peer's IP, from the Peers tab).
public struct BannedPeer: Codable, Identifiable, Hashable, Sendable {
    public var id: String { address }
    public var address: String
    /// Client and torrent at the time of the ban.
    public var note: String
    public var date: Date

    public init(address: String, note: String = "", date: Date = Date()) {
        self.address = address
        self.note = note
        self.date = date
    }
}

/// Persisted as blocklist.json.
public struct BlocklistState: Codable, Equatable, Sendable {
    public static let retryDelay: TimeInterval = 3600

    public var sources: [BlocklistSource] = []
    public var bans: [BannedPeer] = []
    /// Automatic update interval for URL lists (and re-reading changed files); 0 = only when asked.
    public var updateIntervalDays = 7
    public var countriesEnabled = false
    public var countryUpdated: Date?
    public var countryLastAttempt: Date?
    /// The DB-IP edition ("2026-12").
    public var countryEdition: String?
    public var countryError: String?

    public init() {}

    /// Lists and bans that go into the session's IP filter. Nothing configured = the filter stays empty.
    public var hasRules: Bool { sources.contains(where: \.enabled) || !bans.isEmpty }

    public var banRanges: IPRangeSet { .union(bans.compactMap { BlocklistParser.parseEntry($0.address) }) }

    /// Enabled lists to refresh now: URLs older than the interval, files modified since they were read.
    public func dueSources(at now: Date, fileModified: (String) -> Date?) -> [UUID] {
        guard updateIntervalDays > 0 else { return [] }
        return sources.filter { s in
            guard s.enabled else { return false }
            if let attempt = s.lastAttempt, now.timeIntervalSince(attempt) < Self.retryDelay { return false }
            switch s.kind {
            case .url:
                guard let last = s.lastUpdated else { return true }
                return now.timeIntervalSince(last) >= Double(updateIntervalDays) * 86_400
            case .file:
                guard let modified = fileModified(s.location) else { return false }
                return s.lastUpdated.map { modified > $0 } ?? true
            }
        }.map(\.id)
    }

    /// The country database is refreshed monthly (DB-IP publishes a new edition each month).
    public func countryDatabaseDue(at now: Date) -> Bool {
        guard countriesEnabled else { return false }
        if let attempt = countryLastAttempt, now.timeIntervalSince(attempt) < 6 * Self.retryDelay { return false }
        guard let updated = countryUpdated else { return true }
        return now.timeIntervalSince(updated) >= 30 * 86_400
    }

    private enum CodingKeys: String, CodingKey {
        case sources, bans, updateIntervalDays, countriesEnabled, countryUpdated, countryLastAttempt, countryEdition, countryError
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sources = (try? c.decodeIfPresent([BlocklistSource].self, forKey: .sources)) ?? []
        bans = (try? c.decodeIfPresent([BannedPeer].self, forKey: .bans)) ?? []
        updateIntervalDays = (try? c.decodeIfPresent(Int.self, forKey: .updateIntervalDays)) ?? 7
        countriesEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .countriesEnabled)) ?? false
        countryUpdated = try? c.decodeIfPresent(Date.self, forKey: .countryUpdated)
        countryLastAttempt = try? c.decodeIfPresent(Date.self, forKey: .countryLastAttempt)
        countryEdition = try? c.decodeIfPresent(String.self, forKey: .countryEdition)
        countryError = try? c.decodeIfPresent(String.self, forKey: .countryError)
    }
}
