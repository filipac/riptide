import Foundation

/// Private-tracker feed and download URLs carry the user's passkey (FileList: `?passkey=…`, others in the
/// path). Everything that logs or shows a URL goes through `mask`, so a screenshot or a shared log
/// never leaks it.
public enum SecretMasker {
    public static let placeholder = "•••"

    /// Query parameters whose value is always secret, whatever it looks like.
    static let secretNames: Set<String> = [
        "passkey", "pass_key", "torrent_pass", "key", "apikey", "api_key", "api", "token", "access_token", "auth",
        "authkey", "auth_key", "secret", "sig", "signature", "rsskey", "rss_key", "pk", "pass", "password", "pwd",
        "hash_key", "uid_key", "session", "sid",
    ]

    /// The URL with secret-looking path segments, query values, user info and fragments replaced by `•••`.
    public static func mask(_ url: String) -> String {
        let s = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("magnet:") { return maskMagnet(s) }
        guard let c = URLComponents(string: s), c.scheme != nil else { return maskTokens(s) }
        var out = ""
        if let scheme = c.scheme { out += scheme + ":" }
        if let host = c.percentEncodedHost {
            out += "//"
            if c.percentEncodedUser != nil || c.percentEncodedPassword != nil { out += placeholder + "@" }
            out += host
            if let port = c.port { out += ":" + String(port) }
        }
        out += c.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
            .map { isSecretPathSegment(String($0)) ? placeholder : String($0) }
            .joined(separator: "/")
        if let items = c.percentEncodedQueryItems {
            out += "?" + items.map { item in
                guard let value = item.value else { return item.name }
                return item.name + "=" + maskValue(name: item.name, value: value)
            }.joined(separator: "&")
        }
        if let fragment = c.percentEncodedFragment { out += "#" + (looksLikeSecret(fragment) ? placeholder : fragment) }
        return out
    }

    /// Every URL inside free text (error messages, log lines) masked.
    public static func maskURLs(in text: String) -> String {
        let ns = text as NSString
        var out = text
        for m in urlPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            guard let r = Range(m.range, in: out) else { continue }
            out.replaceSubrange(r, with: mask(ns.substring(with: m.range)))
        }
        return out
    }

    /// The URL without query parameters known to hold secrets (path keys stay). Used for item ids, so an
    /// item keeps its identity when the user resets their passkey.
    public static func stripSecrets(_ url: String) -> String {
        guard !url.lowercased().hasPrefix("magnet:"), var c = URLComponents(string: url),
              let items = c.percentEncodedQueryItems else { return url }
        let kept = items.filter { !secretNames.contains($0.name.lowercased()) }
        guard kept.count != items.count else { return url }
        c.percentEncodedQueryItems = kept.isEmpty ? nil : kept
        return c.string ?? url
    }

    /// Long random-looking tokens: ≥16 characters of letters, digits, `-`, `_` mixing letters and digits,
    /// or ≥32 such characters of any mix.
    public static func looksLikeSecret(_ raw: String) -> Bool {
        let s = raw.removingPercentEncoding ?? raw
        guard s.count >= 16, s.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        if s.count >= 32 { return true }
        return s.contains(where: \.isNumber) && s.contains(where: \.isLetter)
    }

    // MARK: Private

    private static let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_=+")
    private static let urlPattern = try! NSRegularExpression(pattern: #"(?i)\b(?:https?|udp|wss?|ftp)://[^\s"'<>]+|magnet:\?[^\s"'<>]+"#)
    private static let tokenPattern = try! NSRegularExpression(pattern: #"[A-Za-z0-9_\-=+]{16,}"#)

    private static func maskValue(name: String, value: String) -> String {
        if secretNames.contains(name.lowercased()) { return placeholder }
        let decoded = value.removingPercentEncoding ?? value
        if decoded.contains("://") { return mask(decoded) }
        return looksLikeSecret(value) ? placeholder : value
    }

    /// A path segment such as `/rss/<passkey>` or `/dl/<passkey>.torrent` (judged without its extension).
    private static func isSecretPathSegment(_ segment: String) -> Bool {
        guard !segment.isEmpty else { return false }
        let stem = segment.split(separator: ".", maxSplits: 1).first.map(String.init) ?? segment
        return looksLikeSecret(stem)
    }

    /// Magnets: keep the info-hash and name, mask tracker URLs (announce passkeys) and odd parameters.
    private static func maskMagnet(_ s: String) -> String {
        guard let c = URLComponents(string: s), let items = c.percentEncodedQueryItems else { return maskTokens(s) }
        let parts = items.map { item -> String in
            guard let value = item.value else { return item.name }
            switch item.name {
            case "xt", "dn", "xl": return item.name + "=" + value
            case "tr", "ws", "as", "xs": return item.name + "=" + mask(value.removingPercentEncoding ?? value)
            default: return item.name + "=" + maskValue(name: item.name, value: value)
            }
        }
        return "magnet:?" + parts.joined(separator: "&")
    }

    /// Fallback for strings URLComponents can't parse.
    private static func maskTokens(_ s: String) -> String {
        let ns = s as NSString
        var out = s
        for m in tokenPattern.matches(in: s, range: NSRange(location: 0, length: ns.length)).reversed()
            where looksLikeSecret(ns.substring(with: m.range)) {
            guard let r = Range(m.range, in: out) else { continue }
            out.replaceSubrange(r, with: placeholder)
        }
        return out
    }
}
