import Foundation

/// One announce URL of a torrent. Trackers in one tier are mirrors (libtorrent uses one and falls back to the
/// next); every tier is announced to.
public struct TrackerEntry: Codable, Hashable, Sendable {
    public var url: String
    public var tier: Int

    public init(url: String, tier: Int) {
        self.url = url
        self.tier = tier
    }

    public var host: String { TrackerURL.host(url) }
}

/// Parsing and display of announce URLs. Private trackers put the passkey in the URL, so anything shown or
/// logged goes through `masked`.
public enum TrackerURL {
    public static let schemes: Set<String> = ["http", "https", "udp", "ws", "wss"]

    /// Lowercased host without credentials or port ("reactor.filelist.io"); "" when there is none.
    public static func host(_ url: String) -> String {
        var rest = Substring(url.trimmingCharacters(in: .whitespacesAndNewlines))
        if let r = rest.range(of: "://") { rest = rest[r.upperBound...] }
        if let end = rest.firstIndex(where: { "/?#".contains($0) }) { rest = rest[..<end] }
        if let at = rest.lastIndex(of: "@") { rest = rest[rest.index(after: at)...] }
        if rest.hasPrefix("[") {
            guard let close = rest.firstIndex(of: "]") else { return "" }
            return rest[rest.index(after: rest.startIndex)..<close].lowercased()
        }
        if let colon = rest.lastIndex(of: ":") { rest = rest[..<colon] }
        return rest.lowercased()
    }

    /// A URL libtorrent can announce to: a tracker scheme, a host, no whitespace.
    public static func isValid(_ url: String) -> Bool {
        guard !url.contains(where: \.isWhitespace), let r = url.range(of: "://") else { return false }
        return schemes.contains(url[..<r.lowerBound].lowercased()) && !host(url).isEmpty
    }

    /// Query keys whose values are credentials whatever they look like.
    static let secretKeys: Set<String> = ["passkey", "pk", "key", "authkey", "auth", "torrent_pass", "token",
                                          "secret", "apikey", "api_key", "uid", "user", "username", "pass",
                                          "password"]

    /// The URL with credentials shortened to a few leading characters + "…": passkeys in the path
    /// (`/0123456789abcdef…/announce`), values of `passkey=`-style query items and `user:pass@`.
    /// The prefix is kept so an old and a new passkey can be told apart.
    public static func masked(_ url: String) -> String {
        var out = ""
        var rest = Substring(url)
        if let r = url.range(of: "://") {
            out = String(url[..<r.upperBound])
            rest = url[r.upperBound...]
            let authEnd = rest.firstIndex(where: { "/?#".contains($0) }) ?? rest.endIndex
            let authority = rest[..<authEnd]
            if let at = authority.lastIndex(of: "@") {
                out += "…@" + authority[authority.index(after: at)...]
            } else {
                out += authority
            }
            rest = rest[authEnd...]
        }
        var token = ""
        var key = ""
        var isValue = false
        func flush() {
            let secret = (isValue && secretKeys.contains(key.lowercased())) || looksSecret(token)
            out += secret ? shortened(token) : token
            token = ""
        }
        for ch in rest {
            guard "/?&=#;".contains(ch) else { token.append(ch); continue }
            if ch == "=" {
                key = token
                flush()
                isValue = true
            } else {
                flush()
                isValue = false
            }
            out.append(ch)
        }
        flush()
        return out
    }

    /// Long tokens of letters and digits (with at least one digit) are passkeys, not path words like "announce".
    static func looksSecret(_ s: String) -> Bool {
        s.count >= 12 && s.contains(where: \.isNumber)
            && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    static func shortened(_ s: String) -> String {
        s.isEmpty ? s : String(s.prefix(min(4, s.count / 4))) + "…"
    }

    /// Short name for a host: its registrable domain ("reactor.filelist.io" → "filelist.io",
    /// "tracker.example.co.uk" → "example.co.uk"). IP addresses stay as they are.
    public static func displayName(host: String) -> String {
        if host.contains(":") || host.allSatisfy({ $0.isNumber || $0 == "." }) { return host }
        let labels = host.split(separator: ".")
        guard labels.count > 2 else { return host }
        let second = String(labels[labels.count - 2])
        let keep = labels[labels.count - 1].count == 2 && ["co", "com", "net", "org", "ac", "gov", "edu"].contains(second) ? 3 : 2
        return labels.suffix(keep).joined(separator: ".")
    }
}

public enum TrackerFailure {
    /// The tracker no longer knows the torrent (deleted or replaced there): "Unregistered torrent",
    /// "Torrent not registered with this tracker".
    public static func isUnregistered(_ reason: String) -> Bool {
        let r = reason.lowercased()
        return r.contains("unregistered") || r.contains("not registered")
    }
}
