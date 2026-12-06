import Foundation

/// On, off or flip a boolean preference (turtle mode, prioritize downloads) from automation.
public enum SwitchAction: String, Sendable, Equatable, CaseIterable {
    case on, off, toggle

    /// `1/true/yes/on`, `0/false/no/off`, `toggle`; nil or empty means toggle. Unknown words give nil.
    public init?(parameter: String?) {
        guard let raw = parameter?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty else {
            self = .toggle
            return
        }
        if raw == "toggle" { self = .toggle; return }
        guard let value = URLCommandParser.bool(raw) else { return nil }
        self = value ? .on : .off
    }

    public func resolve(current: Bool) -> Bool {
        switch self {
        case .on: true
        case .off: false
        case .toggle: !current
        }
    }
}

/// A torrent to add from automation (riptide://add, the Add intent).
public struct AddTorrentCommand: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case magnet(String)
        /// http(s) URL of a .torrent; downloaded to a temporary file before adding.
        case remoteTorrent(URL)
        /// A .torrent on disk (file:// URL or absolute path).
        case localTorrent(URL)
    }

    public var source: Source
    /// Group name (matched case-insensitively, created when missing); nil = no group.
    public var group: String?
    /// true = add paused, false = start, nil = the "start when added" preference.
    public var paused: Bool?

    public init(source: Source, group: String? = nil, paused: Bool? = nil) {
        self.source = source
        self.group = group
        self.paused = paused
    }
}

/// riptide:// commands for automation (Shortcuts "Open URL", scripts, launchers).
public enum URLCommand: Equatable, Sendable {
    /// Pause every torrent, or only those in the named group.
    case pauseAll(group: String?)
    /// Start every torrent, or only those in the named group.
    case resumeAll(group: String?)
    /// Pause torrents by info hash (Riptide's torrent id).
    case pause(ids: [String])
    /// Start torrents by info hash; `force` bypasses the queue.
    case resume(ids: [String], force: Bool)
    /// Alternative speed limits ("turtle mode").
    case speedLimit(SwitchAction)
    case prioritizeDownloads(SwitchAction)
    case add(AddTorrentCommand)
    /// Show the main window.
    case open
    /// Show the Statistics window.
    case stats
    /// Report current transfer rates (only useful with an x-success callback).
    case speeds
}

/// Error for a recognised command with bad input; `message` is shown in the log, Shortcuts and x-error.
public struct URLCommandError: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
    public var description: String { message }
}

/// x-callback-url targets (https://x-callback-url.com): Shortcuts' "Open X-Callback URL" adds these.
public struct XCallback: Equatable, Sendable {
    public var success: URL?
    public var error: URL?
    public var cancel: URL?

    public init(success: URL? = nil, error: URL? = nil, cancel: URL? = nil) {
        self.success = success
        self.error = error
        self.cancel = cancel
    }

    public var isEmpty: Bool { success == nil && error == nil && cancel == nil }

    /// x-success with the command's results appended as query parameters.
    public func successURL(_ results: [(String, String)] = []) -> URL? {
        success.map { Self.appending(results, to: $0) }
    }

    /// x-error with `errorCode` and `errorMessage` appended (x-callback-url convention).
    public func errorURL(message: String, code: Int = 1) -> URL? {
        error.map { Self.appending([("errorCode", String(code)), ("errorMessage", message)], to: $0) }
    }

    /// Appends query parameters, percent-encoding everything but unreserved characters
    /// (URLComponents leaves `+`, `:` and `/` alone, which some callback receivers misread).
    public static func appending(_ items: [(String, String)], to url: URL) -> URL {
        guard !items.isEmpty, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let added = items.map { "\(encode($0.0))=\(encode($0.1))" }.joined(separator: "&")
        let existing = c.percentEncodedQuery ?? ""
        c.percentEncodedQuery = existing.isEmpty ? added : existing + "&" + added
        return c.url ?? url
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func encode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s
    }
}

/// One parsed riptide:// URL: the command (or why its input is invalid) and where to report back.
public struct ParsedURLCommand: Equatable, Sendable {
    /// The command word as given ("turtle", "add", …), lowercased.
    public let name: String
    public let result: Result<URLCommand, URLCommandError>
    public let callback: XCallback

    public init(name: String, result: Result<URLCommand, URLCommandError>, callback: XCallback = XCallback()) {
        self.name = name
        self.result = result
        self.callback = callback
    }
}

/// Parses riptide:// automation URLs. Accepted forms: `riptide://<command>?…`, `riptide:<command>?…` and
/// `riptide://x-callback-url/<command>?…`. Command words are case-insensitive.
public enum URLCommandParser {
    public static let scheme = "riptide"

    /// Every command word with its aliases (the first is the canonical name).
    public static let commandNames: [[String]] = [
        ["pause-all", "stop-all"],
        ["resume-all", "start-all"],
        ["pause", "stop"],
        ["resume", "start"],
        ["turtle", "speed-limit", "alt-speed"],
        ["prioritize-downloads"],
        ["add"],
        ["open", "show"],
        ["stats"],
        ["speeds"],
    ]

    static let maxLinkLength = 65_536
    static let maxGroupLength = 100
    /// Query keys `add` understands; with an unencoded link, every other key belongs to the link.
    static let addKeys: Set<String> = ["url", "magnet", "link", "group", "paused", "x-success", "x-error", "x-cancel", "x-source"]
    /// Schemes an x-callback target may not use: loops, local files/apps, scripts and network mounts.
    static let blockedCallbackSchemes: Set<String> = ["riptide", "file", "javascript", "data", "about", "blob",
                                                      "smb", "afp", "nfs", "cifs", "ftp", "sftp", "vnc", "ssh", "telnet"]

    /// nil when the URL isn't riptide:// or names no command handled here (AppModel logs it as unknown).
    public static func parse(_ url: URL) -> ParsedURLCommand? {
        guard url.scheme?.lowercased() == scheme,
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var segments = comps.path.split(separator: "/").map(String.init)
        var word: String
        if let host = comps.host, !host.isEmpty {
            word = host
        } else if !segments.isEmpty {
            word = segments.removeFirst()
        } else {
            return nil
        }
        if word.lowercased() == "x-callback-url" {
            guard !segments.isEmpty else { return nil }
            word = segments.removeFirst()
        }
        let name = word.lowercased()
        guard let canonical = commandNames.first(where: { $0.contains(name) })?.first else { return nil }

        let raw = comps.percentEncodedQueryItems ?? []
        let query = Query(raw: raw)
        let callbackResult = callback(query)
        let callback = (try? callbackResult.get()) ?? XCallback()
        let result: Result<URLCommand, URLCommandError>
        do {
            if case .failure(let error) = callbackResult { throw error }
            result = .success(try command(canonical, query: query, pathArgument: segments.first))
        } catch let error as URLCommandError {
            result = .failure(error)
        } catch {
            result = .failure(URLCommandError(error.localizedDescription))
        }
        return ParsedURLCommand(name: name, result: result, callback: callback)
    }

    // MARK: Commands

    private static func command(_ name: String, query: Query, pathArgument: String?) throws -> URLCommand {
        switch name {
        case "pause-all": return .pauseAll(group: try group(query["group"]))
        case "resume-all": return .resumeAll(group: try group(query["group"]))
        case "pause": return .pause(ids: try hashes(query["hash"] ?? query["id"]))
        case "resume":
            return .resume(ids: try hashes(query["hash"] ?? query["id"]), force: try flag(query["force"], "force") ?? false)
        case "turtle": return .speedLimit(try switchAction(query["on"] ?? pathArgument))
        case "prioritize-downloads": return .prioritizeDownloads(try switchAction(query["on"] ?? pathArgument))
        case "add": return .add(try add(query))
        case "open": return .open
        case "stats": return .stats
        case "speeds": return .speeds
        default: throw URLCommandError("Unknown command \(name)")
        }
    }

    private static func add(_ query: Query) throws -> AddTorrentCommand {
        guard let key = ["url", "magnet", "link"].first(where: { query.raw(for: $0) != nil }),
              let rawLink = query.raw(for: key) else {
            throw URLCommandError("add needs url=<magnet link or http(s) URL of a .torrent>")
        }
        // An unencoded link ("url=magnet:?xt=…&dn=…&tr=…") arrives split at its own "&": put the pieces back.
        // Encoders escape "=" inside values, so a literal "=" means the link wasn't encoded.
        let strays = query.items.filter { !addKeys.contains($0.name.lowercased()) }
        let link: String
        if !strays.isEmpty && rawLink.contains("=") {
            link = ([rawLink] + strays.map { "\($0.name)=\($0.value ?? "")" }).joined(separator: "&")
        } else {
            link = rawLink.removingPercentEncoding ?? rawLink
        }
        return AddTorrentCommand(source: try torrentSource(link), group: try group(query["group"]),
                                 paused: try flag(query["paused"], "paused"))
    }

    // MARK: Values

    /// A magnet link, an http(s) URL of a .torrent, or a local .torrent (file:// URL or absolute path).
    public static func torrentSource(_ input: String) throws -> AddTorrentCommand.Source {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { throw URLCommandError("The link is empty") }
        guard s.utf8.count <= maxLinkLength else { throw URLCommandError("The link is too long") }
        let lower = s.lowercased()
        if lower.hasPrefix("magnet:") { return .magnet(try magnet(s)) }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            // Don't echo the URL: tracker download links carry passkeys, and errors end up in riptide.log.
            guard let url = URL(string: s), let host = url.host, !host.isEmpty else {
                throw URLCommandError("Not a valid http(s) URL")
            }
            return .remoteTorrent(url)
        }
        if lower.hasPrefix("file:") || s.hasPrefix("/") {
            let url = lower.hasPrefix("file:") ? URL(string: s) : URL(fileURLWithPath: s)
            guard let url, url.isFileURL, url.pathExtension.lowercased() == "torrent" else {
                throw URLCommandError("Local files must be .torrent files: \(s)")
            }
            return .localTorrent(url.standardizedFileURL)
        }
        throw URLCommandError("Expected a magnet link or an http(s) URL of a .torrent file")
    }

    /// Validates a magnet link: it needs an `xt` with a v1 (40 hex / 32 base32) or v2 (btmh) info hash.
    public static func magnet(_ input: String) throws -> String {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.lowercased().hasPrefix("magnet:"), let q = s.firstIndex(of: "?") else {
            throw URLCommandError("Not a magnet link")
        }
        let params = s[s.index(after: q)...].split(separator: "&").map { part -> (String, String) in
            let kv = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let value = kv.count > 1 ? String(kv[1]) : ""
            return (String(kv[0]).lowercased(), value.removingPercentEncoding ?? value)
        }
        let topics = params.filter { $0.0 == "xt" || $0.0.hasPrefix("xt.") }.map { $0.1.lowercased() }
        guard !topics.isEmpty else { throw URLCommandError("The magnet link has no info hash (xt=urn:btih:…)") }
        let valid = topics.contains { topic in
            if topic.hasPrefix("urn:btih:") {
                let hash = topic.dropFirst("urn:btih:".count)
                return (hash.count == 40 && hash.allSatisfy(\.isHexDigit))
                    || (hash.count == 32 && hash.allSatisfy { "abcdefghijklmnopqrstuvwxyz234567".contains($0) })
            }
            if topic.hasPrefix("urn:btmh:") {
                let hash = topic.dropFirst("urn:btmh:".count)
                return hash.hasPrefix("1220") && hash.count == 68 && hash.allSatisfy(\.isHexDigit)
            }
            return false
        }
        guard valid else { throw URLCommandError("The magnet link's info hash isn't valid") }
        return s
    }

    /// Trimmed group name; empty means no group.
    public static func group(_ value: String?) throws -> String? {
        guard let name = value?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        guard name.count <= maxGroupLength else { throw URLCommandError("The group name is too long") }
        guard !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw URLCommandError("The group name contains control characters")
        }
        return name
    }

    /// Comma-separated info hashes (40 hex for v1/hybrid torrents, 64 hex for v2-only), lowercased.
    static func hashes(_ value: String?) throws -> [String] {
        let list = (value ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard !list.isEmpty else { throw URLCommandError("Missing hash=<info hash>[,<info hash>…]") }
        var seen = Set<String>()
        for h in list where !((h.count == 40 || h.count == 64) && h.allSatisfy(\.isHexDigit)) {
            throw URLCommandError("Not an info hash: \(h)")
        }
        return list.filter { seen.insert($0).inserted }
    }

    static func switchAction(_ value: String?) throws -> SwitchAction {
        guard let action = SwitchAction(parameter: value) else {
            throw URLCommandError("on= must be 1, 0 or toggle (got \"\(value ?? "")\")")
        }
        return action
    }

    static func flag(_ value: String?, _ name: String) throws -> Bool? {
        guard let value, !value.isEmpty else { return nil }
        guard let b = bool(value) else { throw URLCommandError("\(name)= must be 1 or 0 (got \"\(value)\")") }
        return b
    }

    static func bool(_ value: String) -> Bool? {
        switch value.trimmingCharacters(in: .whitespaces).lowercased() {
        case "1", "true", "yes", "on": true
        case "0", "false", "no", "off": false
        default: nil
        }
    }

    private static func callback(_ query: Query) -> Result<XCallback, URLCommandError> {
        var cb = XCallback()
        let targets: [(String, WritableKeyPath<XCallback, URL?>)] = [("x-success", \.success), ("x-error", \.error),
                                                                       ("x-cancel", \.cancel)]
        for (key, path) in targets {
            guard let value = query[key], !value.isEmpty else { continue }
            guard let url = URL(string: value), let scheme = url.scheme?.lowercased(),
                  !blockedCallbackSchemes.contains(scheme), !url.isFileURL else {
                return .failure(URLCommandError("\(key) must be an app or web URL (got \"\(value)\")"))
            }
            cb[keyPath: path] = url
        }
        return .success(cb)
    }

    /// Query items, kept percent-encoded so an unencoded link can be reassembled byte for byte.
    private struct Query {
        let items: [URLQueryItem]
        init(raw: [URLQueryItem]) { items = raw }

        func raw(for key: String) -> String? {
            items.first { $0.name.lowercased() == key }.flatMap { $0.value }
        }

        subscript(key: String) -> String? {
            raw(for: key).map { $0.removingPercentEncoding ?? $0 }
        }
    }
}

/// Current transfer rates, as reported to Shortcuts and x-success callbacks.
public struct TransferSpeeds: Equatable, Sendable {
    public var download: Int
    public var upload: Int
    public var active: Int
    public var total: Int

    public init(download: Int, upload: Int, active: Int, total: Int) {
        self.download = download
        self.upload = upload
        self.active = active
        self.total = total
    }

    public static func rate(_ bytesPerSecond: Int) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        f.allowsNonnumericFormatting = false   // "0 KB/s", not "Zero KB/s"
        return f.string(fromByteCount: Int64(max(0, bytesPerSecond))) + "/s"
    }

    /// "↓ 1.2 MB/s · ↑ 350 KB/s · 3 of 74 torrents active"
    public var summary: String {
        "↓ \(Self.rate(download)) · ↑ \(Self.rate(upload)) · \(active) of \(total) torrent\(total == 1 ? "" : "s") active"
    }

    /// Parameters for an x-success callback.
    public var callbackItems: [(String, String)] {
        [("download", String(download)), ("upload", String(upload)), ("downloadText", Self.rate(download)),
         ("uploadText", Self.rate(upload)), ("active", String(active)), ("total", String(total)), ("summary", summary)]
    }
}
