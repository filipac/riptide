import Foundation

/// Parses RSS 2.0, RSS 1.0 (RDF) and Atom feeds, including the torrent extensions trackers use
/// (`torrent:infoHash`/`contentLength`/`magnetURI` from ezRSS, `nyaa:infoHash`/`size`, `media:content`).
public enum RSSParser {
    public struct Feed: Sendable {
        public var title: String?
        public var items: [RSSItem]
    }

    public enum ParseError: LocalizedError {
        case notAFeed
        case malformed(String)
        public var errorDescription: String? {
            switch self {
            case .notAFeed: "The response isn't an RSS or Atom feed."
            case .malformed(let reason): "The feed couldn't be read: \(reason)"
            }
        }
    }

    /// `now` stamps `firstSeen` on every item (callers keep the old value for items they already know).
    public static func parse(_ data: Data, now: Date = Date()) throws -> Feed {
        let delegate = Delegate(now: now)
        let parser = XMLParser(data: RSSHTMLText.xmlSafeEntities(data))
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        let ok = parser.parse()
        guard delegate.sawFeedElement else {
            throw ok ? ParseError.notAFeed : ParseError.malformed(parser.parserError?.localizedDescription ?? "invalid XML")
        }
        // Tolerate trailing garbage after a well-formed feed (some trackers append debug output),
        // but not a document that broke before any item was read.
        if !ok && delegate.items.isEmpty {
            throw ParseError.malformed(parser.parserError?.localizedDescription ?? "invalid XML")
        }
        var seen = Set<String>()
        let items = delegate.items.filter { seen.insert($0.id).inserted }
        return Feed(title: delegate.feedTitle, items: items)
    }
}

// MARK: - XMLParser delegate

private final class Delegate: NSObject, XMLParserDelegate {
    let now: Date
    var feedTitle: String?
    var items: [RSSItem] = []
    var sawFeedElement = false

    private var stack: [String] = []
    private var text = ""
    private var current: Builder?

    init(now: Date) { self.now = now }

    /// Collects one item's fields before choosing between competing sources.
    struct Builder {
        var title = ""
        var link: String?
        var guid: String?
        var enclosure: RSSItem.Enclosure?
        var mediaEnclosure: RSSItem.Enclosure?
        var published: Date?
        var updated: Date?
        var description: String?
        var content: String?
        var infoHash: String?
        var contentLength: Int64?
        var sizeElement: Int64?
        var magnet: String?
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String] = [:]) {
        let (prefix, name) = split(elementName)
        stack.append(elementName)
        text = ""
        if stack.count == 1 && ["rss", "feed", "RDF"].contains(name) { sawFeedElement = true }

        if (name == "item" || name == "entry") && isCore(prefix) {
            current = Builder()
            return
        }
        guard current != nil else { return }
        switch (name, prefix) {
        case ("enclosure", _) where isCore(prefix):
            if let url = attributes["url"]?.trimmed, !url.isEmpty {
                let enc = RSSItem.Enclosure(url: url, type: attributes["type"], length: attributes["length"].flatMap { Int64($0) })
                if current?.enclosure == nil || (enc.isTorrentLike && current?.enclosure?.isTorrentLike == false) {
                    current?.enclosure = enc
                }
            }
        case ("link", _) where isCore(prefix):
            // Atom: <link href rel type length/>. RSS links are text (handled at the end tag).
            guard let href = attributes["href"]?.trimmed, !href.isEmpty else { return }
            switch attributes["rel"] ?? "alternate" {
            case "enclosure":
                current?.enclosure = RSSItem.Enclosure(url: href, type: attributes["type"],
                                                      length: attributes["length"].flatMap { Int64($0) })
            case "alternate":
                if current?.link == nil { current?.link = href }
            default: break
            }
        case ("content", "media"):
            if let url = attributes["url"]?.trimmed, !url.isEmpty,
               (attributes["type"] ?? "").contains("bittorrent") || url.hasPrefix("magnet:") {
                current?.mediaEnclosure = RSSItem.Enclosure(url: url, type: attributes["type"],
                                                           length: attributes["fileSize"].flatMap { Int64($0) })
            }
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        text += String(decoding: CDATABlock, as: UTF8.self)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        defer {
            stack.removeLast()
            text = ""
        }
        let (prefix, name) = split(elementName)
        let value = text.trimmed

        guard current != nil else {
            // Channel/feed title: <rss><channel><title> or <feed><title> (not an image's title).
            if name == "title" && isCore(prefix) && feedTitle == nil && !value.isEmpty,
               let parent = stack.dropLast().last.map({ split($0).1 }), parent == "channel" || parent == "feed" {
                feedTitle = value
            }
            return
        }
        if (name == "item" || name == "entry") && isCore(prefix) {
            if let item = current.flatMap(finish) { items.append(item) }
            current = nil
            return
        }
        // Only direct children of the item, so nested elements (e.g. <source><title>) don't leak in.
        guard let parent = stack.dropLast().last.map({ split($0).1 }), parent == "item" || parent == "entry" else { return }
        // Core fields only without a prefix (so `media:title` can't replace the title); the torrent
        // extensions under any prefix (torrent:, nyaa:, …).
        switch isCore(prefix) ? name : "\(prefix ?? ""):\(name)" {
        case "title": current?.title = value
        case "link": if !value.isEmpty { current?.link = value }
        case "guid", "id": if !value.isEmpty { current?.guid = value }
        case "pubDate", "published", "issued", "dc:date", "dcterms:issued":
            if current?.published == nil { current?.published = RSSDates.parse(value) }
        case "updated", "dcterms:modified": current?.updated = RSSDates.parse(value)
        case "description", "summary": if !value.isEmpty { current?.description = value }
        case "content", "content:encoded": if !value.isEmpty { current?.content = value }
        default:
            switch name {
            case "infoHash", "infohash", "info_hash": current?.infoHash = RSSInfoHash.normalize(value)
            case "contentLength", "contentlength": current?.contentLength = Int64(value)
            case "size": current?.sizeElement = Int64(value) ?? RSSSizeText.parse(value)
            case "magnetURI", "magneturi", "magnet": if value.hasPrefix("magnet:") { current?.magnet = value }
            default: break
            }
        }
    }

    private func finish(_ b: Builder) -> RSSItem? {
        var link = b.link
        var enclosure = b.enclosure ?? b.mediaEnclosure
        var magnet = b.magnet
        // Magnet links can sit in <link> or the enclosure instead of a .torrent URL.
        if magnet == nil, let l = link, l.hasPrefix("magnet:") { magnet = l }
        if magnet == nil, let e = enclosure?.url, e.hasPrefix("magnet:") { magnet = e }
        if link?.hasPrefix("magnet:") == true { link = nil }
        if enclosure?.url.hasPrefix("magnet:") == true { enclosure = nil }

        let summary = b.description.map(RSSHTMLText.plain) ?? b.content.map(RSSHTMLText.plain)
        let infoHash = b.infoHash ?? magnet.flatMap(RSSInfoHash.fromMagnet)
        let enclosureSize = enclosure?.length.flatMap { $0 >= 1 << 20 ? $0 : nil }  // small ones are the .torrent itself
        let size = b.contentLength ?? b.sizeElement ?? summary.flatMap(RSSSizeText.labeled) ?? enclosureSize
            ?? summary.flatMap(RSSSizeText.single)

        let title = b.title.isEmpty ? (summary.map { String($0.prefix(120)) } ?? "") : RSSHTMLText.title(b.title)
        // Ids drop passkey parameters so items keep their identity (and download history) across passkey resets.
        let key = (b.guid ?? link ?? enclosure?.url).map(SecretMasker.stripSecrets) ?? infoHash ?? (title.isEmpty ? nil : title)
        guard let key, !(link == nil && enclosure == nil && magnet == nil && title.isEmpty) else { return nil }
        return RSSItem(id: key, title: title, link: link, guid: b.guid, enclosure: enclosure,
                       published: b.published ?? b.updated, summary: summary.map { String($0.prefix(4000)) },
                       infoHash: infoHash, size: size.flatMap { $0 > 0 ? $0 : nil }, magnet: magnet, firstSeen: now)
    }

    private func split(_ qualified: String) -> (prefix: String?, name: String) {
        guard let i = qualified.lastIndex(of: ":") else { return (nil, qualified) }
        return (String(qualified[..<i]), String(qualified[qualified.index(after: i)...]))
    }

    /// RSS/Atom elements without a namespace prefix (or with an explicit atom/rss/rdf one). Prefixed
    /// lookalikes such as `media:title` or `itunes:summary` mustn't overwrite the real fields.
    private func isCore(_ prefix: String?) -> Bool {
        guard let prefix else { return true }
        return ["atom", "rss", "rdf"].contains(prefix)
    }
}

// MARK: - Helpers

enum RSSDates {
    /// RFC 822 (RSS), ISO 8601 (Atom, dc:date) and the "yyyy-MM-dd HH:mm:ss" some trackers emit.
    static func parse(_ raw: String) -> Date? {
        let s = raw.trimmed
        guard !s.isEmpty else { return nil }
        if s.first?.isNumber == true, s.count >= 10, s[s.index(s.startIndex, offsetBy: 4)] == "-" {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = iso.date(from: s) { return d }
            iso.formatOptions = [.withInternetDateTime]
            if let d = iso.date(from: s) { return d }
            return format(s, ["yyyy-MM-dd HH:mm:ss Z", "yyyy-MM-dd HH:mm:ssZ", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss",
                              "yyyy-MM-dd"])
        }
        // Weekday names are often wrong or localized; drop them.
        var body = s
        if let comma = s.firstIndex(of: ","), s.distance(from: s.startIndex, to: comma) <= 10 {
            body = s[s.index(after: comma)...].trimmed
        }
        // "yyyy" happily reads "26" as the year 26, so pick the pattern by the year's width.
        let parts = body.split(separator: " ")
        let year = parts.count >= 3 && parts[2].count == 2 ? "yy" : "yyyy"
        return format(body, ["Z", "zzz", ""].flatMap { zone in
            ["HH:mm:ss", "HH:mm"].map { "d MMM \(year) \($0) \(zone)".trimmingCharacters(in: .whitespaces) }
        } + ["d MMM \(year)"])
    }

    private static func format(_ s: String, _ patterns: [String]) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        for p in patterns {
            f.dateFormat = p
            if let d = f.date(from: s) { return d }
        }
        return nil
    }
}

public enum RSSInfoHash {
    /// Lowercase hex for a 40-char hex or 32-char base32 v1 info-hash; nil otherwise.
    public static func normalize(_ raw: String) -> String? {
        let s = raw.trimmed
        if s.count == 40, s.allSatisfy(\.isHexDigit) { return s.lowercased() }
        if s.count == 32 { return base32ToHex(s.uppercased()) }
        return nil
    }

    public static func fromMagnet(_ magnet: String) -> String? {
        guard let items = URLComponents(string: magnet)?.queryItems else { return nil }
        for item in items where item.name == "xt" {
            if let v = item.value, v.lowercased().hasPrefix("urn:btih:") {
                return normalize(String(v.dropFirst("urn:btih:".count)))
            }
        }
        return nil
    }

    private static func base32ToHex(_ s: String) -> String? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var bits = 0, value = 0
        var bytes: [UInt8] = []
        for ch in s {
            guard let idx = alphabet.firstIndex(of: ch) else { return nil }
            value = (value << 5) | idx
            bits += 5
            if bits >= 8 {
                bytes.append(UInt8((value >> (bits - 8)) & 0xff))
                bits -= 8
            }
        }
        guard bytes.count == 20 else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

/// Sizes written as text ("1.37 GB", "700 MiB", "1,5 GB").
public enum RSSSizeText {
    private static let unit = #"(\d+(?:[.,]\d+)*)\s*(TiB|GiB|MiB|KiB|TB|GB|MB|KB|kB|B|bytes)\b"#
    private static let labeledPattern = try! NSRegularExpression(
        pattern: #"(?i)\b(?:size|total size|marime|mărime|dimensiune)\s*[:=]?\s*"# + unit)
    private static let anyPattern = try! NSRegularExpression(pattern: "(?i)" + unit)

    public static func parse(_ s: String) -> Int64? {
        guard let m = anyPattern.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return bytes(s, m)
    }

    /// "Size: 1.37 GB" anywhere in a description.
    public static func labeled(_ s: String) -> Int64? {
        guard let m = labeledPattern.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return bytes(s, m)
    }

    /// The only size mentioned in the text, when there's exactly one (several = ambiguous).
    public static func single(_ s: String) -> Int64? {
        let matches = anyPattern.matches(in: s, range: NSRange(s.startIndex..., in: s))
        let values = Set(matches.compactMap { bytes(s, $0) })
        return values.count == 1 ? values.first : nil
    }

    private static func bytes(_ s: String, _ m: NSTextCheckingResult) -> Int64? {
        guard let nr = Range(m.range(at: 1), in: s), let ur = Range(m.range(at: 2), in: s),
              let number = number(String(s[nr])) else { return nil }
        let multiplier: Double = switch s[ur].uppercased() {
        case "TB", "TIB": 1_099_511_627_776
        case "GB", "GIB": 1_073_741_824
        case "MB", "MIB": 1_048_576
        case "KB", "KIB": 1024
        default: 1
        }
        return Int64(number * multiplier)
    }

    /// "1,234.5" and "1.234,5" (thousands + decimals), "1,5" (decimal comma), "1,234" (thousands).
    private static func number(_ raw: String) -> Double? {
        var s = raw
        if s.contains(",") && s.contains(".") {
            s = s.lastIndex(of: ",")! > s.lastIndex(of: ".")!
                ? s.replacingOccurrences(of: ".", with: "").replacingOccurrences(of: ",", with: ".")
                : s.replacingOccurrences(of: ",", with: "")
        } else if let comma = s.lastIndex(of: ",") {
            let decimals = s.distance(from: comma, to: s.endIndex) - 1
            s = decimals == 3 ? s.replacingOccurrences(of: ",", with: "") : s.replacingOccurrences(of: ",", with: ".")
        }
        return Double(s)
    }
}

enum RSSHTMLText {
    private static let tags = try! NSRegularExpression(pattern: "<[^>]+>")
    private static let breaks = try! NSRegularExpression(pattern: "(?i)<\\s*(br|/p|/div|/li|/tr)\\s*/?>")

    /// Tags removed (line breaks kept), common entities decoded, whitespace collapsed.
    static func plain(_ html: String) -> String {
        var s = breaks.stringByReplacingMatches(in: html, range: NSRange(html.startIndex..., in: html), withTemplate: "\n")
        s = tags.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        return title(s)
    }

    /// Entities decoded and whitespace collapsed, but no tag stripping: a title like "Show <Uncut>" is text.
    static func title(_ text: String) -> String {
        let s = decodeEntities(text)
        let lines = s.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        var out: [String] = []
        for line in lines where !(line.isEmpty && (out.last?.isEmpty ?? true)) { out.append(line) }
        return out.joined(separator: "\n").trimmed
    }

    /// HTML named entities trackers put in feeds (XML itself only knows amp, lt, gt, quot, apos).
    static let entities: [String: UInt32] = [
        "amp": 38, "lt": 60, "gt": 62, "quot": 34, "apos": 39, "nbsp": 160, "ndash": 8211, "mdash": 8212,
        "hellip": 8230, "copy": 169, "reg": 174, "trade": 8482, "laquo": 171, "raquo": 187, "lsquo": 8216,
        "rsquo": 8217, "ldquo": 8220, "rdquo": 8221, "bull": 8226, "middot": 183, "deg": 176, "times": 215,
        "euro": 8364, "aacute": 225, "agrave": 224, "acirc": 226, "auml": 228, "eacute": 233, "egrave": 232,
        "icirc": 238, "ouml": 246, "uuml": 252, "szlig": 223, "abreve": 259, "scedil": 351, "tcedil": 355,
        "scommaaccent": 537, "tcommaaccent": 539,
    ]
    private static let named = entities.compactMapValues { Unicode.Scalar($0).map { String($0) } }

    /// Trackers' feeds aren't always valid XML: HTML entities (`&nbsp;`) and bare `&` in URLs make XMLParser
    /// reject the whole document. Outside CDATA sections, known HTML entities become numeric references and
    /// other stray `&` become `&amp;`. Works on bytes: the markup is ASCII in every encoding a feed declares.
    static func xmlSafeEntities(_ data: Data) -> Data {
        let amp = UInt8(ascii: "&"), semi = UInt8(ascii: ";"), hash = UInt8(ascii: "#")
        guard data.contains(amp) else { return data }
        let bytes = [UInt8](data)
        let cdataOpen = Array("<![CDATA[".utf8), cdataClose = Array("]]>".utf8)
        func isLetter(_ b: UInt8) -> Bool { (65...90).contains(b) || (97...122).contains(b) }
        func isAlnum(_ b: UInt8) -> Bool { isLetter(b) || (48...57).contains(b) }
        func starts(_ pattern: [UInt8], at i: Int) -> Bool {
            i + pattern.count <= bytes.count && bytes[i..<(i + pattern.count)].elementsEqual(pattern)
        }
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count + 64)
        var i = 0
        while i < bytes.count {
            if starts(cdataOpen, at: i) {
                var j = i + cdataOpen.count
                while j < bytes.count && !starts(cdataClose, at: j) { j += 1 }
                let end = min(bytes.count, j + cdataClose.count)
                out += bytes[i..<end]
                i = end
                continue
            }
            guard bytes[i] == amp else {
                out.append(bytes[i])
                i += 1
                continue
            }
            var j = i + 1
            let numeric = j < bytes.count && bytes[j] == hash
            if numeric { j += 1 }
            let nameStart = j
            while j < bytes.count, j - i <= 16, isAlnum(bytes[j]) { j += 1 }
            if j < bytes.count, bytes[j] == semi, j > nameStart, numeric || isLetter(bytes[nameStart]) {
                let name = String(decoding: bytes[nameStart..<j], as: UTF8.self)
                if numeric || ["amp", "lt", "gt", "quot", "apos"].contains(name) {
                    out += bytes[i...j]
                } else {
                    out += Array((entities[name].map { "&#\($0);" } ?? "&amp;\(name);").utf8)
                }
                i = j + 1
            } else {
                out += Array("&amp;".utf8)
                i += 1
            }
        }
        return Data(out)
    }

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "&", let semi = s[i...].prefix(10).firstIndex(of: ";") {
                let entity = String(s[s.index(after: i)..<semi])
                var decoded: String?
                if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
                    decoded = UInt32(entity.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String($0) }
                } else if entity.hasPrefix("#") {
                    decoded = UInt32(entity.dropFirst()).flatMap(Unicode.Scalar.init).map { String($0) }
                } else {
                    decoded = named[entity]
                }
                if let decoded {
                    out += decoded
                    i = s.index(after: semi)
                    continue
                }
            }
            out.append(s[i])
            i = s.index(after: i)
        }
        return out
    }
}

extension StringProtocol {
    fileprivate var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
