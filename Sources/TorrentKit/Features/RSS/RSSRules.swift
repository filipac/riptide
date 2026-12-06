import Foundation

// MARK: - Text filters

/// "Must contain" / "must not contain", qBittorrent style. Wildcard mode: `*` any run, `?` one character,
/// whitespace = AND (all words, any order), `|` = OR. Regex mode: one case-insensitive regular expression.
public struct RSSTextFilter {
    private enum Kind {
        case empty
        case regex(NSRegularExpression)
        /// OR of alternatives; each alternative is an AND of word patterns.
        case wildcard([[NSRegularExpression]])
    }
    private let kind: Kind

    public struct InvalidExpression: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    public init(_ expression: String, regex: Bool) throws {
        let e = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        if e.isEmpty {
            kind = .empty
        } else if regex {
            do { kind = .regex(try NSRegularExpression(pattern: e, options: [.caseInsensitive])) }
            catch { throw InvalidExpression(message: "Invalid regular expression: \(e)") }
        } else {
            let alternatives = e.split(separator: "|").map { alt in
                alt.split(whereSeparator: \.isWhitespace).compactMap { word in
                    try? NSRegularExpression(pattern: Self.wildcardPattern(String(word)),
                                             options: [.caseInsensitive])
                }
            }.filter { !$0.isEmpty }
            kind = alternatives.isEmpty ? .empty : .wildcard(alternatives)
        }
    }

    public var isEmpty: Bool { if case .empty = kind { true } else { false } }

    /// False when empty.
    public func matches(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        switch kind {
        case .empty: return false
        case .regex(let r): return r.firstMatch(in: text, range: range) != nil
        case .wildcard(let alternatives):
            return alternatives.contains { words in words.allSatisfy { $0.firstMatch(in: text, range: range) != nil } }
        }
    }

    static func wildcardPattern(_ word: String) -> String {
        word.map { ch -> String in
            switch ch {
            case "*": ".*"
            case "?": "."
            default: NSRegularExpression.escapedPattern(for: String(ch))
            }
        }.joined()
    }
}

// MARK: - Episodes

/// The episode a release title names: `S01E05`, `S01E05E06`/`S01E05-06`, `1x05`, a season pack (`S01`,
/// `Season 1`) or a daily show's date (`2024.01.15`).
public struct RSSEpisode: Hashable, Sendable {
    public var season: Int?
    /// Empty for season packs and dated episodes.
    public var episodes: [Int]
    /// "2024-01-15" for daily shows.
    public var date: String?

    public init(season: Int?, episodes: [Int], date: String? = nil) {
        self.season = season
        self.episodes = episodes
        self.date = date
    }

    /// Smart-filter keys: one per episode ("S01E05"), the season for packs ("S01"), or the date.
    public var keys: [String] {
        if let date { return [date] }
        guard let season else { return [] }
        let s = String(format: "S%02d", season)
        return episodes.isEmpty ? [s] : episodes.map { s + String(format: "E%02d", $0) }
    }

    public var label: String {
        guard let first = keys.first else { return "" }
        return keys.count > 1 ? first + "–" + (keys.last.map { String($0.suffix(3)) } ?? "") : first
    }

    private static let sxe = try! NSRegularExpression(pattern:
        #"(?i)(?<![a-z0-9])s(\d{1,4})[ ._]?e(\d{1,4})(?:(?:[ ._]?-?[ ._]?e|-)(\d{1,4})(?![a-z0-9]))?(?![0-9])"#)
    private static let nxn = try! NSRegularExpression(pattern:
        #"(?i)(?<![a-z0-9])(\d{1,2})x(\d{1,3})(?:-(?:\d{1,2}x)?(\d{1,3})(?![a-z0-9]))?(?![0-9])"#)
    private static let daily = try! NSRegularExpression(pattern:
        #"(?<![0-9])((?:19|20)\d{2})[._ -](\d{2})[._ -](\d{2})(?![0-9])"#)
    private static let pack = try! NSRegularExpression(pattern:
        #"(?i)(?<![a-z0-9])(?:s(\d{1,2})(?![0-9])(?!e\d)|season[ ._-]?(\d{1,2})(?![0-9]))"#)

    public static func parse(_ title: String) -> RSSEpisode? {
        let range = NSRange(title.startIndex..., in: title)
        func int(_ m: NSTextCheckingResult, _ i: Int) -> Int? {
            Range(m.range(at: i), in: title).flatMap { Int(title[$0]) }
        }
        for regex in [sxe, nxn] {
            if let m = regex.firstMatch(in: title, range: range), let s = int(m, 1), let e = int(m, 2) {
                var episodes = [e]
                if let last = int(m, 3), last > e, last - e < 50 { episodes = Array(e...last) }
                return RSSEpisode(season: s, episodes: episodes)
            }
        }
        if let m = daily.firstMatch(in: title, range: range), let y = int(m, 1), let mo = int(m, 2), let d = int(m, 3),
           (1...12).contains(mo), (1...31).contains(d) {
            return RSSEpisode(season: nil, episodes: [], date: String(format: "%04d-%02d-%02d", y, mo, d))
        }
        if let m = pack.firstMatch(in: title, range: range), let s = int(m, 1) ?? int(m, 2) {
            return RSSEpisode(season: s, episodes: [])
        }
        return nil
    }

    private static let repackPattern = try! NSRegularExpression(pattern: #"(?i)(?<![a-z])(?:repack\d?|proper|rerip)(?![a-z])"#)

    /// REPACK / PROPER / RERIP releases fix a broken one and may replace an episode already grabbed.
    public static func isRepack(_ title: String) -> Bool {
        repackPattern.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) != nil
    }
}

/// Which episodes a rule accepts. `;`-separated terms (spaces ignored, case-insensitive):
/// `S01E05` / `1x05` one episode · `S01E05-S01E10`, `1x05-1x10`, `1x05-10` a range (may cross seasons) ·
/// `S01E05-` / `1x05-` that episode and everything after · `S02` / `2x` a whole season · `S02-` / `2x-` that
/// season onwards · qBittorrent's `1x2;8-15;30-;` where bare numbers continue the previous term's season.
public struct RSSEpisodeFilter: Hashable, Sendable {
    public struct Point: Hashable, Comparable, Sendable {
        public var season: Int
        public var episode: Int
        public static func < (a: Point, b: Point) -> Bool { (a.season, a.episode) < (b.season, b.episode) }
    }

    public struct Term: Hashable, Sendable {
        public var lower: Point
        /// nil = open-ended.
        public var upper: Point?
        public func contains(_ p: Point) -> Bool { p >= lower && (upper.map { p <= $0 } ?? true) }
    }

    public struct ParseError: LocalizedError, Equatable {
        public let message: String
        public var errorDescription: String? { message }
    }

    public let terms: [Term]

    public init(terms: [Term]) { self.terms = terms }

    public init(_ text: String) throws {
        var terms: [Term] = []
        var context: Int?
        for raw in text.split(separator: ";") {
            let item = raw.filter { !$0.isWhitespace }.uppercased()
            guard !item.isEmpty else { continue }
            let parts = item.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            guard let left = Self.reference(parts[0], season: context) else {
                throw ParseError(message: "“\(raw.trimmingCharacters(in: .whitespaces))” isn't an episode — use S01E05, 1x05 or S01.")
            }
            let lower = Point(season: left.season, episode: left.episode ?? 0)
            var upper: Point? = Point(season: left.season, episode: left.episode ?? Int.max)
            if parts.count == 2 {
                if parts[1].isEmpty {
                    upper = nil
                } else if let right = Self.reference(parts[1], season: left.season) {
                    upper = Point(season: right.season, episode: right.episode ?? Int.max)
                } else {
                    throw ParseError(message: "“\(raw.trimmingCharacters(in: .whitespaces))” has an invalid end — use S01E10, 1x10 or 10.")
                }
            }
            if let upper, upper < lower {
                throw ParseError(message: "“\(raw.trimmingCharacters(in: .whitespaces))” ends before it starts.")
            }
            terms.append(Term(lower: lower, upper: upper))
            context = left.season
        }
        guard !terms.isEmpty else { throw ParseError(message: "The episode filter is empty.") }
        self.terms = terms
    }

    /// `S01E05`, `1X05`, `S01`, `1X`, or a bare episode number within `season`.
    private static func reference(_ s: Substring, season: Int?) -> (season: Int, episode: Int?)? {
        func digits(_ x: Substring) -> Int? { x.isEmpty || x.count > 4 || !x.allSatisfy(\.isNumber) ? nil : Int(x) }
        if s.hasPrefix("S") {
            let body = s.dropFirst()
            if let e = body.firstIndex(of: "E") {
                guard let sn = digits(body[..<e]), let ep = digits(body[body.index(after: e)...]) else { return nil }
                return (sn, ep)
            }
            return digits(body).map { ($0, nil) }
        }
        if let x = s.firstIndex(of: "X") {
            guard let sn = digits(s[..<x]) else { return nil }
            let rest = s[s.index(after: x)...]
            if rest.isEmpty { return (sn, nil) }
            return digits(rest).map { (sn, $0) }
        }
        if let season, let ep = digits(s) { return (season, ep) }
        return nil
    }

    /// Episodes match when any of them is in a term; a season pack when a term covers the whole season.
    /// Dated and unnumbered releases never match.
    public func matches(_ episode: RSSEpisode?) -> Bool {
        guard let episode, let season = episode.season else { return false }
        if episode.episodes.isEmpty {
            return terms.contains { t in
                t.lower <= Point(season: season, episode: 1) && (t.upper.map { $0 >= Point(season: season, episode: Int.max) } ?? true)
            }
        }
        return episode.episodes.contains { e in terms.contains { $0.contains(Point(season: season, episode: e)) } }
    }
}

// MARK: - Rule evaluation

/// A rule with its filters compiled once (regexes are costly to build per item).
public struct RSSRuleMatcher {
    public let rule: RSSRule
    private let mustContain: RSSTextFilter?
    private let mustNotContain: RSSTextFilter?
    private let episodes: RSSEpisodeFilter?
    /// Why the rule can't match anything (invalid regex or episode filter).
    public let error: String?

    public enum Skip: Hashable, Sendable {
        case publishedBeforeRule, tooSmall, tooLarge, episodeAlreadyDownloaded, alreadyDownloaded, noDownloadLink
        public var label: String {
            switch self {
            case .publishedBeforeRule: "Published before the rule was created"
            case .tooSmall: "Smaller than the minimum size"
            case .tooLarge: "Larger than the maximum size"
            case .episodeAlreadyDownloaded: "Episode already downloaded"
            case .alreadyDownloaded: "Already downloaded"
            case .noDownloadLink: "No download link"
            }
        }
    }

    public enum Result: Hashable, Sendable {
        /// The filters reject it (or the rule doesn't watch this feed).
        case noMatch
        /// Matches and would be downloaded; `episodeKeys` are what the smart filter records.
        case download(episodeKeys: [String])
        /// Matches the filters, but won't be downloaded.
        case skipped(Skip)

        public var matched: Bool { if case .noMatch = self { false } else { true } }
    }

    public init(_ rule: RSSRule) {
        self.rule = rule
        var error: String?
        do { mustContain = try RSSTextFilter(rule.mustContain, regex: rule.useRegex) }
        catch let e { mustContain = nil; error = e.localizedDescription }
        do { mustNotContain = try RSSTextFilter(rule.mustNotContain, regex: rule.useRegex) }
        catch let e { mustNotContain = nil; error = error ?? e.localizedDescription }
        let ep = rule.episodeFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        if ep.isEmpty {
            episodes = nil
        } else {
            do { episodes = try RSSEpisodeFilter(ep) }
            catch let e { episodes = nil; error = error ?? e.localizedDescription }
        }
        self.error = error
    }

    /// Text and episode filters only.
    public func matchesFilters(_ title: String) -> Bool {
        guard error == nil, let mustContain, mustContain.matches(title) else { return false }
        if let mustNotContain, mustNotContain.matches(title) { return false }
        if !rule.episodeFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let episodes, episodes.matches(RSSEpisode.parse(title)) else { return false }
        }
        return true
    }

    /// - grabbed: smart-filter keys already downloaded (the rule's history plus this pass's picks).
    /// - alreadyDownloaded: the item (or its torrent) was added before.
    public func check(_ item: RSSItem, feedID: UUID, grabbed: Set<String>, alreadyDownloaded: Bool) -> Result {
        guard rule.applies(to: feedID), matchesFilters(item.title) else { return .noMatch }
        if alreadyDownloaded { return .skipped(.alreadyDownloaded) }
        if rule.onlyNewItems && item.date < rule.createdAt { return .skipped(.publishedBeforeRule) }
        if let size = item.size {
            if let min = rule.minSize, size < min { return .skipped(.tooSmall) }
            if let max = rule.maxSize, size > max { return .skipped(.tooLarge) }
        }
        if item.downloadSource == nil { return .skipped(.noDownloadLink) }
        guard rule.smartEpisodeFilter, let keys = RSSEpisode.parse(item.title)?.keys, !keys.isEmpty else {
            return .download(episodeKeys: [])
        }
        return Self.smartFilter(keys: keys, repack: RSSEpisode.isRepack(item.title), grabbed: grabbed)
    }

    /// New episodes pass and record their keys; a REPACK/PROPER of grabbed episodes passes once more
    /// (recording "<key>-REPACK"); anything else is a duplicate.
    static func smartFilter(keys: [String], repack: Bool, grabbed: Set<String>) -> Result {
        let repackKeys = keys.map { $0 + "-REPACK" }
        if !keys.allSatisfy(grabbed.contains) { return .download(episodeKeys: keys + (repack ? repackKeys : [])) }
        if repack && !repackKeys.allSatisfy(grabbed.contains) { return .download(episodeKeys: repackKeys) }
        return .skipped(.episodeAlreadyDownloaded)
    }
}

public enum RSSAutoDownloader {
    public struct Candidate: Hashable, Sendable {
        public var feedID: UUID
        public var item: RSSItem
        public var result: RSSRuleMatcher.Result
    }

    /// What `rule` does with every item of the feeds it watches, oldest first, as auto-download would run it
    /// (so later copies of an episode show as duplicates of the first). Only items matching the filters.
    public static func preview(_ rule: RSSRule, feeds: [RSSFeed],
                               isDownloaded: (UUID, RSSItem) -> Bool) -> [Candidate] {
        let matcher = RSSRuleMatcher(rule)
        var grabbed = Set(rule.downloadedEpisodes)
        var out: [Candidate] = []
        for (feedID, item) in chronological(feeds) {
            let r = matcher.check(item, feedID: feedID, grabbed: grabbed, alreadyDownloaded: isDownloaded(feedID, item))
            guard r.matched else { continue }
            if case .download(let keys) = r { grabbed.formUnion(keys) }
            out.append(Candidate(feedID: feedID, item: item, result: r))
        }
        return out
    }

    public struct Decision: Hashable, Sendable {
        public var feedID: UUID
        public var item: RSSItem
        public var ruleID: UUID
        /// Smart-filter keys this pick added to the rule (to roll back if the download fails).
        public var episodeKeys: [String]
    }

    /// Runs the enabled rules over the feeds (oldest items first; the first matching rule wins) and records
    /// picked episodes in the rules' smart-filter history, so one pass never grabs an episode twice.
    public static func run(feeds: [RSSFeed], rules: inout [RSSRule], now: Date = Date(),
                           isDownloaded: (UUID, RSSItem) -> Bool) -> [Decision] {
        let matchers = rules.indices.filter { rules[$0].enabled }.map { ($0, RSSRuleMatcher(rules[$0])) }
        guard !matchers.isEmpty else { return [] }
        var grabbed = rules.map { Set($0.downloadedEpisodes) }
        var picked = Set<String>()
        var decisions: [Decision] = []
        for (feedID, item) in chronological(feeds) {
            let key = feedID.uuidString + "/" + item.id
            guard !picked.contains(key), !isDownloaded(feedID, item) else { continue }
            for (index, matcher) in matchers {
                guard case .download(let keys) = matcher.check(item, feedID: feedID, grabbed: grabbed[index],
                                                               alreadyDownloaded: false) else { continue }
                grabbed[index].formUnion(keys)
                let added = keys.filter { !rules[index].downloadedEpisodes.contains($0) }
                rules[index].downloadedEpisodes.append(contentsOf: added)
                rules[index].lastMatch = now
                picked.insert(key)
                decisions.append(Decision(feedID: feedID, item: item, ruleID: rules[index].id, episodeKeys: added))
                break
            }
        }
        return decisions
    }

    private static func chronological(_ feeds: [RSSFeed]) -> [(UUID, RSSItem)] {
        feeds.flatMap { f in f.items.map { (f.id, $0) } }.sorted { $0.1.date < $1.1.date }
    }
}

// MARK: - History

extension RSSFeed {
    /// Folds a fetch into the history: known items keep their read state and first-seen date, new ones are
    /// unread. Newest first, at most `limit` items — but never fewer than the feed itself lists, or items
    /// trimmed here would come back as "new" on the next refresh. Returns the ids of new items.
    @discardableResult
    public mutating func merge(_ fetched: [RSSItem], limit: Int) -> [String] {
        let known = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var newIDs: [String] = []
        var merged: [RSSItem] = []
        var seen = Set<String>()
        for var item in fetched where seen.insert(item.id).inserted {
            if let old = known[item.id] {
                item.read = old.read
                item.firstSeen = old.firstSeen
                item.size = item.size ?? old.size
                item.infoHash = item.infoHash ?? old.infoHash
            } else {
                newIDs.append(item.id)
            }
            merged.append(item)
        }
        merged += items.filter { !seen.contains($0.id) }
        merged.sort { $0.date > $1.date }
        items = Array(merged.prefix(max(limit, fetched.count)))
        return newIDs
    }
}
