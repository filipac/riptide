import Foundation

/// The parts of an EdgeOS configuration Riptide cares about, parsed from
/// `show configuration commands` (one `set …` line per value).
public struct EdgeRouterConfig: Equatable, Sendable {
    public struct FirewallRule: Equatable, Sendable, Identifiable {
        public var id: Int { number }
        public let number: Int
        public var action: String?
        public var description: String?
        public var destinationAddress: String?
        public var destinationPort: String?
        public var proto: String?

        /// "15927", "15927,64734" and "15000-16000" style port specs.
        public func allows(port: Int) -> Bool { EdgeRouterConfig.portSpec(destinationPort, contains: port) }
    }

    public struct PortForward: Equatable, Sendable, Identifiable {
        public var id: Int { number }
        public let number: Int
        public var description: String?
        public var originalPort: String?
        public var forwardAddress: String?
        public var forwardPort: String?
        public var proto: String?

        public func forwards(port: Int) -> Bool { EdgeRouterConfig.portSpec(originalPort, contains: port) }
    }

    /// ruleset name → rule number → rule, for `firewall ipv6-name <ruleset>`.
    public var ipv6Rulesets: [String: [Int: FirewallRule]] = [:]
    public var portForwards: [Int: PortForward] = [:]
    public var portForwardEnabled = false

    public init() {}

    public static func parse(_ text: String) -> EdgeRouterConfig {
        var c = EdgeRouterConfig()
        for line in text.split(whereSeparator: \.isNewline) {
            let t = tokens(String(line))
            guard t.count >= 4, t[0] == "set" else { continue }
            if t[1] == "firewall", t[2] == "ipv6-name", t.count >= 7, t[4] == "rule", let n = Int(t[5]) {
                var rule = c.ipv6Rulesets[t[3], default: [:]][n] ?? FirewallRule(number: n)
                let rest = Array(t[6...])
                switch rest.first {
                case "action": rule.action = rest.dropFirst().first
                case "description": rule.description = rest.dropFirst().first
                case "protocol": rule.proto = rest.dropFirst().first
                case "destination" where rest.count >= 3:
                    if rest[1] == "address" { rule.destinationAddress = rest[2] }
                    if rest[1] == "port" { rule.destinationPort = rest[2] }
                default: break
                }
                c.ipv6Rulesets[t[3], default: [:]][n] = rule
            } else if t[1] == "port-forward" {
                if t[2] == "auto-firewall" || t[2] == "lan-interface" { c.portForwardEnabled = true }
                guard t[2] == "rule", t.count >= 6, let n = Int(t[3]) else { continue }
                var f = c.portForwards[n] ?? PortForward(number: n)
                let rest = Array(t[4...])
                switch rest.first {
                case "description": f.description = rest.dropFirst().first
                case "original-port": f.originalPort = rest.dropFirst().first
                case "protocol": f.proto = rest.dropFirst().first
                case "forward-to" where rest.count >= 3:
                    if rest[1] == "address" { f.forwardAddress = rest[2] }
                    if rest[1] == "port" { f.forwardPort = rest[2] }
                default: break
                }
                c.portForwards[n] = f
            }
        }
        return c
    }

    /// The accepting IPv6 rule for the peer port (lowest number wins).
    public func peerRule(ruleset: String, port: Int) -> FirewallRule? {
        ipv6Rulesets[ruleset]?.values.filter { $0.action == "accept" && $0.allows(port: port) }
            .min { $0.number < $1.number }
    }

    /// Other accepting rules that target the same address (e.g. another client's port on this Mac).
    public func rules(ruleset: String, targeting address: String, excluding: Int?) -> [FirewallRule] {
        (ipv6Rulesets[ruleset]?.values ?? [:].values)
            .filter { $0.number != excluding && $0.action == "accept" && $0.destinationAddress.map { IPv6.same($0, address) } == true }
            .sorted { $0.number < $1.number }
    }

    public func peerForward(port: Int) -> PortForward? {
        portForwards.values.filter { $0.forwards(port: port) }.min { $0.number < $1.number }
    }

    public static func nextFreeNumber(_ used: some Collection<Int>, after: Int, step: Int = 1) -> Int {
        var n = after + step
        while used.contains(n) { n += step }
        return n
    }

    static func portSpec(_ spec: String?, contains port: Int) -> Bool {
        guard let spec else { return false }
        return spec.split(separator: ",").contains { part in
            let r = part.split(separator: "-")
            if r.count == 2, let a = Int(r[0]), let b = Int(r[1]) { return (a...b).contains(port) }
            return Int(part) == port
        }
    }

    /// Splits a config line honouring single quotes (EdgeOS quotes values containing spaces or colons).
    static func tokens(_ line: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var quoted = false
        var hasToken = false
        for ch in line {
            if ch == "'" { quoted.toggle(); hasToken = true; continue }
            if ch == " " && !quoted {
                if hasToken { out.append(cur); cur = ""; hasToken = false }
                continue
            }
            cur.append(ch)
            hasToken = true
        }
        if hasToken { out.append(cur) }
        return out
    }
}

extension IPv6 {
    /// Compares two IPv6 literals by value ("2001:db8::1" == "2001:0db8:0:0::1").
    public static func same(_ a: String, _ b: String) -> Bool {
        guard let x = bytes(a), let y = bytes(b) else { return a == b }
        return x == y
    }
}

/// EdgeOS configuration commands Riptide may run, built only from validated values.
public enum EdgeRouterPlan {
    public struct Invalid: LocalizedError {
        public let message: String
        public init(message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    public static func validRuleset(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 28 && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-.".contains($0)) }
    }

    static func checkIpv6(_ a: String) throws -> String {
        guard !a.contains("%"), IPv6.bytes(a) != nil else { throw Invalid(message: "\(a) isn't an IPv6 address") }
        return a
    }

    static func checkIpv4(_ a: String) throws -> String {
        var addr = in_addr()
        guard inet_pton(AF_INET, a, &addr) == 1 else { throw Invalid(message: "\(a) isn't an IPv4 address") }
        return a
    }

    static func checkRuleset(_ r: String) throws -> String {
        guard validRuleset(r) else { throw Invalid(message: "\(r) isn't a valid ruleset name") }
        return r
    }

    static func checkNumber(_ n: Int) throws -> Int {
        guard (1...9999).contains(n) else { throw Invalid(message: "rule number \(n) is out of range") }
        return n
    }

    static func checkPort(_ p: Int) throws -> Int {
        guard (1...65535).contains(p) else { throw Invalid(message: "port \(p) is out of range") }
        return p
    }

    /// Point existing rules at `address`, or remove their address match (any host, port still restricted).
    public static func updateIPv6(ruleset: String, rules: [Int], address: String?) throws -> [String] {
        let rs = try checkRuleset(ruleset)
        return try rules.map { n in
            let base = "firewall ipv6-name \(rs) rule \(try checkNumber(n)) destination address"
            if let address { return "set \(base) \(try checkIpv6(address))" }
            return "delete \(base)"
        }
    }

    public static func createIPv6(ruleset: String, rule: Int, address: String?, port: Int) throws -> [String] {
        let base = "firewall ipv6-name \(try checkRuleset(ruleset)) rule \(try checkNumber(rule))"
        var lines = [
            "set \(base) action accept",
            "set \(base) description 'Riptide peer port'",
            "set \(base) destination port \(try checkPort(port))",
            "set \(base) protocol tcp_udp",
        ]
        if let address { lines.insert("set \(base) destination address \(try checkIpv6(address))", at: 2) }
        return lines
    }

    public static func createForward(rule: Int, lanAddress: String, port: Int) throws -> [String] {
        let base = "port-forward rule \(try checkNumber(rule))"
        let p = try checkPort(port)
        return [
            "set \(base) description 'Riptide peer port'",
            "set \(base) original-port \(p)",
            "set \(base) protocol tcp_udp",
            "set \(base) forward-to address \(try checkIpv4(lanAddress))",
            "set \(base) forward-to port \(p)",
        ]
    }

    public static func updateForward(rule: Int, lanAddress: String) throws -> [String] {
        ["set port-forward rule \(try checkNumber(rule)) forward-to address \(try checkIpv4(lanAddress))"]
    }

    /// A non-interactive EdgeOS session: begin, the commands, commit, save, end. Discards on any failure.
    public static func script(_ commands: [String]) -> String {
        let w = "/opt/vyatta/sbin/vyatta-cfg-cmd-wrapper"
        var s = "W=\(w); $W begin || exit 10; "
        for c in commands { s += "$W \(c) || { $W discard; $W end; exit 11; }; " }
        s += "$W commit || { $W discard; $W end; exit 12; }; $W save || { $W end; exit 13; }; $W end"
        return s
    }

    public static let readConfigCommand = "/opt/vyatta/bin/vyatta-op-cmd-wrapper show configuration commands"
    public static let versionCommand = "/opt/vyatta/bin/vyatta-op-cmd-wrapper show version"
}

/// Runs commands on the router with the system `ssh` (the user's keys, agent and ~/.ssh/config).
public enum RouterSSH {
    public struct Failure: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    public static func validHost(_ h: String) -> Bool {
        !h.isEmpty && h.count <= 253 && !h.hasPrefix("-")
            && h.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".-:".contains($0)) }
    }

    public static func validUser(_ u: String) -> Bool {
        u.isEmpty || (u.count <= 32 && !u.hasPrefix("-") && u.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) })
    }

    /// `BatchMode` (never prompts), a short connect timeout and trust-on-first-use for the host key.
    public static func arguments(host: String, user: String, port: Int, command: String) -> [String] {
        ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "StrictHostKeyChecking=accept-new",
         "-o", "LogLevel=ERROR", "-p", String(port), user.isEmpty ? host : "\(user)@\(host)", command]
    }

    public static func run(host: String, user: String, port: Int, command: String,
                           timeout: TimeInterval = 40) async throws -> String {
        guard validHost(host) else { throw Failure(message: "Invalid router address") }
        guard validUser(user) else { throw Failure(message: "Invalid user name") }
        #if os(macOS)
        return try await Task.detached(priority: .userInitiated) { () throws -> String in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            p.arguments = arguments(host: host, user: user, port: port, command: command)
            let out = Pipe(), err = Pipe()
            p.standardOutput = out
            p.standardError = err
            p.standardInput = FileHandle.nullDevice
            try p.run()
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
            let stdout = out.fileHandleForReading.readDataToEndOfFile()
            let stderr = err.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            killer.cancel()
            let text = String(decoding: stdout, as: UTF8.self)
            guard p.terminationStatus == 0 else {
                let e = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let detail = e.isEmpty ? text.trimmingCharacters(in: .whitespacesAndNewlines) : e
                throw Failure(message: "ssh exited with \(p.terminationStatus)" + (detail.isEmpty ? "" : ": \(detail.prefix(400))"))
            }
            return text
        }.value
        #else
        throw Failure(message: "Router changes over SSH need the Mac app")
        #endif
    }
}
