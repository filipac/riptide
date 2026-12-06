import CommonCrypto
import Foundation

/// Salted PBKDF2-HMAC-SHA256 hash of the Web API password; the password itself is never stored.
public struct WebAPIPasswordHash: Codable, Equatable, Sendable {
    public var salt: Data
    public var hash: Data
    public var iterations: Int

    /// Same work factor qBittorrent uses for its WebUI password.
    public static let defaultIterations = 100_000

    public init(password: String, iterations: Int = defaultIterations, salt: Data = WebAPIRandom.bytes(16)) {
        self.salt = salt
        self.iterations = iterations
        hash = Self.derive(password: password, salt: salt, iterations: iterations)
    }

    public func verify(_ password: String) -> Bool {
        WebAPIRandom.constantTimeEqual(Self.derive(password: password, salt: salt, iterations: iterations), hash)
    }

    public static func derive(password: String, salt: Data, iterations: Int, length: Int = 32) -> Data {
        var key = [UInt8](repeating: 0, count: length)
        let status = password.withCString { pw in
            salt.withUnsafeBytes { s in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pw, password.utf8.count,
                                     s.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(clamping: iterations),
                                     &key, length)
            }
        }
        precondition(status == kCCSuccess, "PBKDF2 failed (\(status))")
        return Data(key)
    }
}

public enum WebAPIRandom {
    /// SystemRandomNumberGenerator is arc4random (a CSPRNG) on Apple platforms.
    public static func bytes(_ count: Int) -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &g) })
    }

    /// 32 characters from [A-Za-z0-9/+] like qBittorrent's SIDs.
    public static func sessionID() -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
        var g = SystemRandomNumberGenerator()
        return String((0..<32).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &g)] })
    }

    public static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }
}

/// User settings for the Web API (persisted by the app in webapi.json).
public struct WebAPIConfig: Codable, Equatable, Sendable {
    public var enabled = false
    public var port = 8080
    /// false = 127.0.0.1 only.
    public var bindAllInterfaces = false
    public var username = "admin"
    public var password: WebAPIPasswordHash?
    /// Like qBittorrent's "Bypass authentication for clients on localhost".
    public var bypassLocalhost = false

    public init() {}

    private enum CodingKeys: String, CodingKey { case enabled, port, bindAllInterfaces, username, password, bypassLocalhost }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
        port = (try? c.decodeIfPresent(Int.self, forKey: .port)) ?? 8080
        bindAllInterfaces = (try? c.decodeIfPresent(Bool.self, forKey: .bindAllInterfaces)) ?? false
        username = (try? c.decodeIfPresent(String.self, forKey: .username)) ?? "admin"
        password = try? c.decodeIfPresent(WebAPIPasswordHash.self, forKey: .password)
        bypassLocalhost = (try? c.decodeIfPresent(Bool.self, forKey: .bypassLocalhost)) ?? false
    }

    /// Why the server must not listen with these settings (nil = fine).
    public var listenProblem: String? {
        if !(1...65535).contains(port) { return "Choose a port between 1 and 65535." }
        if bindAllInterfaces && password == nil { return "Set a password before listening on all interfaces." }
        if password == nil && !bypassLocalhost {
            return "Set a password, or allow clients on this Mac without authentication."
        }
        return nil
    }

    /// Changing these invalidates existing sessions.
    func sameCredentials(as other: WebAPIConfig) -> Bool {
        username == other.username && password == other.password && bypassLocalhost == other.bypassLocalhost
    }
}

/// Cookie sessions (`SID`), expiring after an hour without use like qBittorrent's default.
struct WebAPISessions {
    var timeout: TimeInterval = 3600
    var limit = 256
    private(set) var lastUse: [String: Date] = [:]

    mutating func create(now: Date) -> String {
        expire(now: now)
        if lastUse.count >= limit, let oldest = lastUse.min(by: { $0.value < $1.value })?.key { lastUse[oldest] = nil }
        let sid = WebAPIRandom.sessionID()
        lastUse[sid] = now
        return sid
    }

    /// True (and refreshed) when `sid` is a live session.
    mutating func validate(_ sid: String?, now: Date) -> Bool {
        guard let sid, let last = lastUse[sid] else { return false }
        guard now.timeIntervalSince(last) < timeout else { lastUse[sid] = nil; return false }
        lastUse[sid] = now
        return true
    }

    mutating func remove(_ sid: String?) { if let sid { lastUse[sid] = nil } }
    mutating func removeAll() { lastUse = [:] }

    private mutating func expire(now: Date) {
        lastUse = lastUse.filter { now.timeIntervalSince($0.value) < timeout }
    }
}

/// Bans an address after repeated failed logins (qBittorrent: 5 failures, then a ban).
struct WebAPILoginThrottle {
    var maxFailures = 5
    var banDuration: TimeInterval = 600
    private var failures: [String: (count: Int, bannedUntil: Date?)] = [:]

    func isBanned(_ address: String, now: Date) -> Bool {
        guard let until = failures[address]?.bannedUntil else { return false }
        return now < until
    }

    /// Returns the failure count so far.
    @discardableResult
    mutating func recordFailure(_ address: String, now: Date) -> Int {
        var entry = failures[address] ?? (0, nil)
        if let until = entry.bannedUntil, now >= until { entry = (0, nil) }
        entry.count += 1
        if entry.count >= maxFailures { entry.bannedUntil = now.addingTimeInterval(banDuration) }
        failures[address] = entry
        if failures.count > 4096 { failures = failures.filter { $0.value.bannedUntil.map { now < $0 } ?? false } }
        return entry.count
    }

    mutating func reset(_ address: String) { failures[address] = nil }
}

/// Host-header helpers for the CSRF check and the localhost bypass.
enum WebAPIHost {
    /// "localhost:8080" → ("localhost", 8080); "[::1]:8080" → ("::1", 8080).
    static func split(_ authority: String) -> (host: String, port: Int?) {
        let a = authority.trimmingCharacters(in: .whitespaces).lowercased()
        if a.hasPrefix("[") , let close = a.firstIndex(of: "]") {
            let host = String(a[a.index(after: a.startIndex)..<close])
            let rest = a[a.index(after: close)...]
            return (host, rest.hasPrefix(":") ? Int(rest.dropFirst()) : nil)
        }
        let colons = a.filter { $0 == ":" }.count
        if colons == 1, let colon = a.lastIndex(of: ":") {
            return (String(a[..<colon]), Int(a[a.index(after: colon)...]))
        }
        return (a, nil)
    }

    /// Names that can only reach this Mac. A DNS-rebinding page uses its own hostname, which isn't here.
    static func isLoopbackName(_ host: String) -> Bool {
        let h = host.lowercased()
        if h == "localhost" || h.hasSuffix(".localhost") || h == "::1" || h == "0:0:0:0:0:0:0:1" { return true }
        let octets = h.split(separator: ".")
        return octets.count == 4 && octets[0] == "127" && octets.allSatisfy { UInt8($0) != nil }
    }

    /// qBittorrent's CSRF rule: when Origin (or else Referer) is present, its host and port must match Host.
    static func isCrossSite(origin: String?, referer: String?, host: String?) -> Bool {
        guard let source = origin.flatMap({ $0.isEmpty ? nil : $0 }) ?? referer.flatMap({ $0.isEmpty ? nil : $0 }) else {
            return false
        }
        guard let host, let url = URL(string: source), let sourceHost = url.host else { return true }
        let target = split(host)
        let normalized = sourceHost.hasPrefix("[") ? String(sourceHost.dropFirst().dropLast()) : sourceHost
        return normalized.lowercased() != target.host || url.port != target.port
    }
}
