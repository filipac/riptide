import Foundation

/// What a scene-style release name says about its content.
///
/// TV: a season marker (`S01`, `S01E02`, `S01-S03`, `1x02`, `Season 2`, `Complete Series`); the show is everything
/// before it ("Ed,.Edd.n.Eddy.S01.1080p…" → "Ed Edd n Eddy", season 1). Movies: the title runs up to the release
/// year, or up to the first quality/source tag ("Police.Academy.2.Their.First.Assignment.1985.1080p…").
/// Names with neither a year nor a quality tag (software, music…) aren't media.
public struct ReleaseInfo: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// `seasons` is empty for complete-series packs without season numbers.
        case show(seasons: [Int], episode: Int?)
        case movie(year: Int?)
    }

    /// Display title, original casing ("Ed Edd n Eddy").
    public let title: String
    public let kind: Kind
    /// Title words, original casing.
    let words: [String]

    /// Grouping key: lowercased, accent-free, apostrophes removed, without a leading article.
    public var key: String { Self.keyWords(words).joined(separator: " ") }

    public static func parse(_ name: String) -> ReleaseInfo? {
        let tokens = tokenize(stripExtension(name))
        guard tokens.count >= 2 else { return nil }
        let lower = tokens.map { $0.lowercased() }
        if let show = parseShow(tokens, lower) { return show }
        return parseMovie(tokens, lower)
    }

    // MARK: TV

    private static func parseShow(_ tokens: [String], _ lower: [String]) -> ReleaseInfo? {
        for i in 1..<lower.count {
            var seasons: [Int] = []
            var episode: Int?
            var titleEnd = i
            if let marker = seasonMarker(lower[i]) {
                seasons = [marker.season]
                episode = marker.episode
                // S01-S03 / S01-03: a season range.
                if episode == nil, i + 1 < lower.count {
                    let last = seasonMarker(lower[i + 1]).flatMap { $0.episode == nil ? $0.season : nil }
                        ?? (lower[i + 1].count <= 2 ? Int(lower[i + 1]) : nil)
                    if let last, last > marker.season, last - marker.season < 50 { seasons = Array(marker.season...last) }
                }
            } else if (lower[i] == "season" || lower[i] == "seasons"), i + 1 < lower.count,
                      lower[i + 1].count <= 2, let first = Int(lower[i + 1]) {
                seasons = [first]
                if i + 2 < lower.count, lower[i + 2].count <= 2, let last = Int(lower[i + 2]), last > first, last - first < 50 {
                    seasons = Array(first...last)
                }
            } else if lower[i] == "complete", i + 1 < lower.count, lower[i + 1] == "series" {
                seasons = []
            } else {
                continue
            }
            // "Show.Complete.Season.2" / "Friends.The.Complete.Series": drop the filler before the marker.
            while titleEnd > 1, ["complete", "the"].contains(lower[titleEnd - 1]) { titleEnd -= 1 }
            // "Doctor.Who.2005.S01": the year tells revivals apart in the name but not in the show.
            if titleEnd > 1, isYear(lower[titleEnd - 1]) { titleEnd -= 1 }
            let words = Array(tokens[..<titleEnd])
            guard !keyWords(words).isEmpty else { return nil }
            return ReleaseInfo(title: words.joined(separator: " "), kind: .show(seasons: seasons, episode: episode), words: words)
        }
        return nil
    }

    /// `s01`, `s01e02`, `s01e02e03`, `1x02`.
    static func seasonMarker(_ token: String) -> (season: Int, episode: Int?)? {
        let c = Array(token)
        if c.first == "s" {
            var i = 1
            var digits = ""
            while i < c.count, c[i].isNumber, digits.count < 2 { digits.append(c[i]); i += 1 }
            guard let season = Int(digits) else { return nil }
            if i == c.count { return (season, nil) }
            guard c[i] == "e" else { return nil }
            var episode: Int?
            while i < c.count, c[i] == "e" {  // S01E02E03: the first episode
                i += 1
                var e = ""
                while i < c.count, c[i].isNumber, e.count < 3 { e.append(c[i]); i += 1 }
                guard let n = Int(e) else { return nil }
                if episode == nil { episode = n }
            }
            return i == c.count ? (season, episode) : nil
        }
        let parts = token.split(separator: "x", omittingEmptySubsequences: false)
        if parts.count == 2, (1...2).contains(parts[0].count), (2...3).contains(parts[1].count),
           let s = Int(parts[0]), let e = Int(parts[1]) {
            return (s, e)
        }
        return nil
    }

    // MARK: Movies

    /// Quality, source, codec and edition tags: where a movie title has certainly ended.
    static let releaseTags: Set<String> = [
        "2160p", "1080p", "1080i", "720p", "576p", "480p", "4k", "8k", "uhd", "bluray", "blu", "bdrip", "brrip",
        "bdremux", "remux", "web", "webrip", "webdl", "hdtv", "dvdrip", "dvd", "hdrip", "hdcam", "x264", "x265",
        "h264", "h265", "hevc", "avc", "xvid", "divx", "hdr", "hdr10", "dv", "dovi", "sdr", "imax", "extended",
        "unrated", "uncut", "remastered", "repack", "proper", "hybrid", "criterion", "multi", "atmos", "ddp",
        "ddp5", "dd5", "dts", "aac", "ac3", "flac", "flac2", "truehd", "amzn", "nf", "dsnp", "hmax", "atvp",
        "pmtp", "10bit", "internal", "limited",
    ]

    private static func parseMovie(_ tokens: [String], _ lower: [String]) -> ReleaseInfo? {
        let tagIndex = lower.indices.dropFirst().first { releaseTags.contains(lower[$0]) }
        let end = tagIndex ?? lower.count
        // The release year is the last year before the tags ("Blade.Runner.2049.2017" → 2017); a title may start
        // with a number ("1917.2019").
        let yearIndex = (1..<max(1, end)).last { isYear(lower[$0]) }
        guard tagIndex != nil || yearIndex != nil else { return nil }
        let words = Array(tokens[..<(yearIndex ?? end)])
        guard !keyWords(words).isEmpty else { return nil }
        return ReleaseInfo(title: words.joined(separator: " "), kind: .movie(year: yearIndex.flatMap { Int(lower[$0]) }),
                           words: words)
    }

    // MARK: Words

    static func isYear(_ token: String) -> Bool {
        token.count == 4 && Int(token).map { (1900...2099).contains($0) } == true
    }

    private static let videoExtensions: Set<String> = ["mkv", "mp4", "m4v", "avi", "mov", "wmv", "ts", "m2ts", "webm"]

    private static func stripExtension(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."),
              videoExtensions.contains(name[name.index(after: dot)...].lowercased()) else { return name }
        return String(name[..<dot])
    }

    /// Words of a release name: anything but letters, digits and inner apostrophes separates them.
    static func tokenize(_ name: String) -> [String] {
        name.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "’") })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'’")) }
            .filter { !$0.isEmpty }
    }

    static let articles: Set<String> = ["the", "a", "an"]

    static func keyWords(_ words: [String]) -> [String] {
        var key = words.map {
            $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
                .replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "")
        }
        if key.count > 1, articles.contains(key[0]) { key.removeFirst() }
        return key
    }
}

/// TV shows (with their seasons) and movie collections found among torrent names.
public struct MediaCatalog: Sendable, Equatable {
    public struct Season: Sendable, Equatable, Identifiable {
        public var id: Int { number }
        public let number: Int
        public let torrentIDs: Set<String>
    }

    public struct Show: Sendable, Equatable, Identifiable {
        public let id: String          // grouping key
        public let name: String
        public let torrentIDs: Set<String>
        public let seasons: [Season]   // ascending
    }

    /// Movies whose titles start the same way: a franchise (Police Academy, Avengers) or several releases of one film.
    public struct Collection: Sendable, Equatable, Identifiable {
        public let id: String
        public let name: String
        public let torrentIDs: Set<String>
    }

    public let shows: [Show]
    public let collections: [Collection]

    public static let empty = MediaCatalog(shows: [], collections: [])

    init(shows: [Show], collections: [Collection]) {
        self.shows = shows
        self.collections = collections
    }

    /// `names`: torrent id → name.
    public init(names: [String: String]) {
        var showTorrents: [String: [(id: String, info: ReleaseInfo, seasons: [Int])]] = [:]
        var movies: [(id: String, info: ReleaseInfo)] = []
        for (id, name) in names {
            guard let info = ReleaseInfo.parse(name) else { continue }
            switch info.kind {
            case .show(let seasons, _): showTorrents[info.key, default: []].append((id, info, seasons))
            case .movie: movies.append((id, info))
            }
        }

        shows = showTorrents.map { key, members in
            var bySeason: [Int: Set<String>] = [:]
            for m in members { for s in m.seasons { bySeason[s, default: []].insert(m.id) } }
            return Show(id: key, name: Self.displayName(members.map(\.info)), torrentIDs: Set(members.map(\.id)),
                        seasons: bySeason.keys.sorted().map { Season(number: $0, torrentIDs: bySeason[$0]!) })
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        collections = Self.collections(movies)
    }

    public func show(_ id: String) -> Show? { shows.first { $0.id == id } }
    public func collection(_ id: String) -> Collection? { collections.first { $0.id == id } }

    // MARK: Grouping

    /// The most common spelling among a show's torrents (ties: the one that sorts first).
    private static func displayName(_ infos: [ReleaseInfo]) -> String {
        let counts = Dictionary(infos.map { ($0.title, 1) }, uniquingKeysWith: +)
        return counts.max { a, b in a.value != b.value ? a.value < b.value : a.key > b.key }?.key ?? ""
    }

    static let stopWords: Set<String> = ["the", "of", "a", "an", "and", "in", "on", "to", "at", "for", "with", "vs", "v", "or", "from"]

    /// Each movie joins the group of its shortest title prefix that (1) at least one other movie shares and
    /// (2) is specific enough: it ends on a real word and has two of them ("Police Academy"), or it is a whole
    /// title ("Avengers", "Jumanji", "Cars"), or it is one long word shared by three or more. "Star" (Star Wars +
    /// Star Trek), "Lord of" (Lord of War + Lord of the Rings) and "Monsters" (University + Inc) don't qualify.
    /// The shortest such prefix has the same members whichever movie looks at it, so groups are consistent.
    static func collections(_ movies: [(id: String, info: ReleaseInfo)]) -> [Collection] {
        let keyed = movies.map { (id: $0.id, info: $0.info, key: ReleaseInfo.keyWords($0.info.words)) }
        var members: [String: [Int]] = [:]  // prefix → indices into keyed
        for (i, m) in keyed.enumerated() {
            for k in 1...m.key.count { members[m.key[..<k].joined(separator: " "), default: []].append(i) }
        }
        let fullTitles = Set(keyed.map { $0.key.joined(separator: " ") })

        func isValid(_ prefix: ArraySlice<String>, count: Int) -> Bool {
            guard count >= 2, let last = prefix.last, !stopWords.contains(last) else { return false }
            if prefix.filter({ !stopWords.contains($0) }).count >= 2 { return true }
            if fullTitles.contains(prefix.joined(separator: " ")) { return true }
            return prefix.count == 1 && count >= 3 && last.count >= 5
        }

        var groups: [String: [Int]] = [:]
        for m in keyed {
            for k in 1...m.key.count {
                let prefix = m.key[..<k]
                let joined = prefix.joined(separator: " ")
                if let ids = members[joined], isValid(prefix, count: ids.count) {
                    groups[joined] = ids
                    break
                }
            }
        }

        return groups.map { key, indices in
            let group = indices.map { keyed[$0] }
            // Name: the words every member shares (Diary of a Wimpy Kid, not the shorter key), minus trailing filler.
            var common = group[0].key.count
            for g in group.dropFirst() {
                common = min(common, zip(group[0].key, g.key).prefix { $0 == $1 }.count)
            }
            while common > 1, stopWords.contains(group[0].key[common - 1]) { common -= 1 }
            let first = group.min { a, b in
                a.info.title.localizedStandardCompare(b.info.title) == .orderedAscending
            }!
            let offset = first.info.words.count - first.key.count  // a dropped leading article
            let name = first.info.words[offset..<(offset + common)].joined(separator: " ")
            return Collection(id: key, name: name, torrentIDs: Set(group.map(\.id)))
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
