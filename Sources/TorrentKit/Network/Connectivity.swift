import Foundation

/// Who would receive traffic for one local endpoint.
public enum LocalListenState: Codable, Equatable, Sendable {
    case riptide
    case otherProcess(PortHolder)
    case notListening

    public var label: String {
        switch self {
        case .riptide: "Listening (Riptide)"
        case .otherProcess(let h): "Held by \(h.name) (pid \(h.pid))"
        case .notListening: "Not listening"
        }
    }
}

public struct EndpointCheck: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable { case ipv4, ipv6Stable, ipv6Temporary }
    public enum Verdict: String, Codable, Sendable {
        case reachable, reachableByOtherApp, notReachable, notListening, couldNotVerify, untested
    }

    public var id: String { "\(kind.rawValue)|\(localAddress)" }
    public var kind: Kind
    public var interface: String
    public var localAddress: String
    public var localPort: Int
    /// IPv6: the same address. IPv4: the router's public address when known.
    public var publicAddress: String?
    /// IPv4 behind NAT: the external port the router granted; otherwise the local port.
    public var publicPort: Int
    public var tcpListener: LocalListenState
    public var udpListener: LocalListenState
    public var tcp: PortCheckResult?
    public var lastSuccess: Date?

    public init(kind: Kind, interface: String, localAddress: String, localPort: Int, publicAddress: String?,
                publicPort: Int, tcpListener: LocalListenState, udpListener: LocalListenState,
                tcp: PortCheckResult? = nil, lastSuccess: Date? = nil) {
        self.kind = kind
        self.interface = interface
        self.localAddress = localAddress
        self.localPort = localPort
        self.publicAddress = publicAddress
        self.publicPort = publicPort
        self.tcpListener = tcpListener
        self.udpListener = udpListener
        self.tcp = tcp
        self.lastSuccess = lastSuccess
    }

    public var family: IPFamily { kind == .ipv4 ? .v4 : .v6 }

    /// An external success only counts when Riptide owns the local listener.
    public var verifiedForRiptide: Bool { tcp?.outcome == .reachable && tcpListener == .riptide }

    public var verdict: Verdict {
        guard let tcp else { return tcpListener == .riptide ? .untested : .notListening }
        switch tcp.outcome {
        case .reachable: return tcpListener == .riptide ? .reachable : .reachableByOtherApp
        case .unreachable: return tcpListener == .riptide ? .notReachable : .notListening
        case .couldNotVerify: return .couldNotVerify
        }
    }

    /// No public service probes UDP back, so UDP is never reported as verified.
    public var udpLabel: String {
        switch udpListener {
        case .riptide: "UDP listening locally · unverified externally"
        case .otherProcess(let h): "UDP held by \(h.name)"
        case .notListening: "UDP not listening"
        }
    }

    public var probedEndpoint: String {
        let host = publicAddress ?? (kind == .ipv4 ? "public IPv4 of router" : localAddress)
        return family == .v6 ? "[\(host)]:\(publicPort)" : "\(host):\(publicPort)"
    }
}

public struct MappingStatus: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case disabled, requesting, mapped, failed }
    public struct Entry: Codable, Equatable, Sendable {
        public var transport: String       // "NAT-PMP" / "UPnP"
        public var proto: String           // "TCP" / "UDP"
        public var externalPort: Int?
        public var error: String?
        public var date: Date
        /// The LAN address the router maps to (libtorrent maps every listening IPv4 address separately).
        public var localAddress: String

        public init(transport: String, proto: String, externalPort: Int?, error: String?, date: Date, localAddress: String = "") {
            self.transport = transport
            self.proto = proto
            self.externalPort = externalPort
            self.error = error
            self.date = date
            self.localAddress = localAddress
        }

        private enum CodingKeys: String, CodingKey { case transport, proto, externalPort, error, date, localAddress }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            transport = try c.decode(String.self, forKey: .transport)
            proto = try c.decode(String.self, forKey: .proto)
            externalPort = try c.decodeIfPresent(Int.self, forKey: .externalPort)
            error = try c.decodeIfPresent(String.self, forKey: .error)
            date = try c.decode(Date.self, forKey: .date)
            localAddress = try c.decodeIfPresent(String.self, forKey: .localAddress) ?? ""
        }
    }
    public var enabled: Bool
    public var entries: [Entry] = []

    public init(enabled: Bool, entries: [Entry] = []) {
        self.enabled = enabled
        self.entries = entries
    }

    /// The router mapping for one LAN address (falls back to any mapping when the address is unknown).
    public func tcpMapping(for local: String? = nil) -> Entry? { mapping("TCP", local) }
    public func udpMapping(for local: String? = nil) -> Entry? { mapping("UDP", local) }
    public var tcpMapping: Entry? { tcpMapping() }

    private func mapping(_ proto: String, _ local: String?) -> Entry? {
        let mapped = entries.filter { $0.proto == proto && $0.externalPort != nil }
        guard let local else { return mapped.first }
        // Prefer UPnP's answer when both agree on the address; either is fine.
        return mapped.first { $0.localAddress == local && $0.transport == "UPnP" }
            ?? mapped.first { $0.localAddress == local }
            ?? (mapped.allSatisfy { $0.localAddress.isEmpty } ? mapped.first : nil)
    }

    public func state(for local: String? = nil) -> State {
        if !enabled { return .disabled }
        if tcpMapping(for: local) != nil { return .mapped }
        if entries.contains(where: { $0.error != nil && (local == nil || $0.localAddress.isEmpty || $0.localAddress == local) }) {
            return .failed
        }
        return .requesting
    }

    public var state: State { state() }

    public func summary(for local: String? = nil) -> String {
        switch state(for: local) {
        case .disabled: return "Automatic port mapping is off"
        case .requesting: return "Asking the router (UPnP / NAT-PMP)…"
        case .mapped:
            let t = tcpMapping(for: local)!
            var s = "Mapping created via \(t.transport): external TCP port \(t.externalPort!)"
            if let u = udpMapping(for: local) { s += ", UDP port \(u.externalPort!)" }
            if !t.localAddress.isEmpty { s += " → \(t.localAddress)" }
            return s
        case .failed:
            let errors = entries.filter { $0.error != nil && (local == nil || $0.localAddress.isEmpty || $0.localAddress == local) }
                .map { "\($0.transport): \($0.error!)" }
            return "Router mapping failed — " + errors.joined(separator: "; ")
        }
    }

    public var summary: String { summary() }
}

public struct AddressRecord: Codable, Equatable, Sendable {
    public var address: String
    public var interface: String
    public var date: Date
    public init(address: String, interface: String, date: Date = Date()) {
        self.address = address
        self.interface = interface
        self.date = date
    }
}

public struct StaleFirewallWarning: Codable, Equatable, Sendable {
    public enum Reason: String, Codable, Sendable { case prefixChanged, interfaceChanged, addressChanged, addressMissing }
    public var reason: Reason
    public var previous: AddressRecord
    public var current: AddressRecord?
    public var commands: String

    public var explanation: String {
        let prev = "\(previous.address) on \(previous.interface)"
        switch reason {
        case .prefixChanged:
            return "Your ISP changed the IPv6 prefix. The firewall rule that worked for \(prev) no longer matches \(current?.address ?? "")."
        case .interfaceChanged:
            return "You switched from \(previous.interface) to \(current?.interface ?? "another interface"). The firewall rule targets \(previous.address); this interface uses \(current?.address ?? "a different address")."
        case .addressChanged:
            return "The stable IPv6 address changed from \(previous.address) to \(current?.address ?? ""). The firewall rule may still point at the old one."
        case .addressMissing:
            return "The address the firewall rule covered (\(prev)) is gone and there is no stable IPv6 address on this interface now."
        }
    }
}

public struct PortConflict: Codable, Equatable, Sendable {
    public var port: Int
    public var holders: [PortHolder]
    public var failedAddresses: [String]
    public var message: String

    public init(port: Int, holders: [PortHolder], failedAddresses: [String], message: String) {
        self.port = port
        self.holders = holders
        self.failedAddresses = failedAddresses
        self.message = message
    }
}

public struct ConnectivityReport: Codable, Equatable, Sendable {
    public var generated: Date
    public var port: Int
    public var interface: String?
    public var interfaceName: String?
    /// Riptide's own sockets on the peer port (ground truth from the OS).
    public var listeners: [SocketListener]
    public var conflict: PortConflict?
    public var mapping: MappingStatus
    public var ipv4: EndpointCheck?
    public var ipv6Stable: EndpointCheck?
    public var ipv6Temporary: [EndpointCheck]
    public var staleFirewall: StaleFirewallWarning?
    public var manualForward: String?
    public var ipv6RuleSuggestion: String?
    public var checkerName: String
    public var lastSuccessfulCheck: Date?
    public var notes: [String]

    public init(generated: Date, port: Int, interface: String?, interfaceName: String?, listeners: [SocketListener],
                conflict: PortConflict?, mapping: MappingStatus, ipv4: EndpointCheck?, ipv6Stable: EndpointCheck?,
                ipv6Temporary: [EndpointCheck], staleFirewall: StaleFirewallWarning?, manualForward: String?,
                ipv6RuleSuggestion: String?, checkerName: String, lastSuccessfulCheck: Date?, notes: [String]) {
        self.generated = generated
        self.port = port
        self.interface = interface
        self.interfaceName = interfaceName
        self.listeners = listeners
        self.conflict = conflict
        self.mapping = mapping
        self.ipv4 = ipv4
        self.ipv6Stable = ipv6Stable
        self.ipv6Temporary = ipv6Temporary
        self.staleFirewall = staleFirewall
        self.manualForward = manualForward
        self.ipv6RuleSuggestion = ipv6RuleSuggestion
        self.checkerName = checkerName
        self.lastSuccessfulCheck = lastSuccessfulCheck
        self.notes = notes
    }

    public var allEndpoints: [EndpointCheck] { [ipv4, ipv6Stable].compactMap { $0 } + ipv6Temporary }
    public var anyVerified: Bool { allEndpoints.contains { $0.verifiedForRiptide } }
}

/// Persisted between launches.
public struct ConnectivityMemory: Codable, Equatable, Sendable {
    /// The last stable IPv6 address that passed the external check: the one the firewall rule covers.
    public var verifiedIPv6: AddressRecord?
    public var lastSuccess: [String: Date] = [:]
    public var lastReport: ConnectivityReport?
    public init() {}

    public static func key(_ kind: EndpointCheck.Kind, _ address: String, _ port: Int) -> String {
        "\(kind.rawValue)|\(address)|\(port)"
    }
}

/// Pure decision logic, unit-tested without a network.
public enum ConnectivityEvaluator {
    public static func listenState(address: String, family: IPFamily, proto: SocketListener.Proto,
                                   listeners: [SocketListener], ourPID: Int32) -> LocalListenState {
        let receivers = PortOwnership.receivers(of: address, family: family, proto: proto, in: listeners)
        if receivers.contains(where: { $0.pid == ourPID }) {
            // If another process has the same exact bind (SO_REUSEPORT) delivery is ambiguous; flag it.
            if let other = receivers.first(where: { $0.pid != ourPID }) {
                return .otherProcess(PortHolder(pid: other.pid, name: other.command))
            }
            return .riptide
        }
        if let other = receivers.first {
            return .otherProcess(PortHolder(pid: other.pid, name: PortOwnership.appName(pid: other.pid, fallback: other.command)))
        }
        return .notListening
    }

    public static func staleWarning(verified: AddressRecord?, current: InterfaceAddress?, currentInterface: String,
                                    ruleset: String, rule: Int?, port: Int) -> StaleFirewallWarning? {
        guard let verified else { return nil }
        guard let current else {
            return StaleFirewallWarning(reason: .addressMissing, previous: verified, current: nil,
                                        commands: EdgeRouter.ipv6RuleUpdate(ruleset: ruleset, rule: rule,
                                                                            from: verified.address, to: nil, port: port))
        }
        if current.address == verified.address { return nil }
        let reason: StaleFirewallWarning.Reason
        if currentInterface != verified.interface {
            reason = .interfaceChanged
        } else if IPv6.prefix64(current.address) != IPv6.prefix64(verified.address) {
            reason = .prefixChanged
        } else {
            reason = .addressChanged
        }
        return StaleFirewallWarning(
            reason: reason, previous: verified,
            current: AddressRecord(address: current.address, interface: current.interface),
            commands: EdgeRouter.ipv6RuleUpdate(ruleset: ruleset, rule: rule, from: verified.address,
                                                to: current.address, port: port))
    }
}

public enum IPv6 {
    public static func bytes(_ address: String) -> [UInt8]? {
        var addr = in6_addr()
        guard inet_pton(AF_INET6, address, &addr) == 1 else { return nil }
        return withUnsafeBytes(of: &addr) { Array($0) }
    }

    /// First 64 bits, hex, e.g. "2a02:2f08:831e:2801".
    public static func prefix64(_ address: String) -> String? {
        guard let b = bytes(address) else { return nil }
        return stride(from: 0, to: 8, by: 2).map { String(format: "%x", UInt16(b[$0]) << 8 | UInt16(b[$0 + 1])) }
            .joined(separator: ":")
    }
}

/// EdgeOS CLI snippets the user can review and paste into the router.
public enum EdgeRouter {
    static func ruleRef(_ rule: Int?) -> String { rule.map(String.init) ?? "<rule>" }

    public static func ipv6RuleUpdate(ruleset: String, rule: Int?, from old: String, to new: String?, port: Int) -> String {
        var lines: [String] = []
        if rule == nil {
            lines.append("# Find the rule number that allows port \(port) (set it in Settings ▸ Network to fill it in):")
            lines.append("show configuration commands | grep 'ipv6-name \(ruleset)' | grep -e '\(port)' -e '\(old)'")
        }
        guard let new else {
            lines.append("# No stable IPv6 address on this interface right now; nothing to point the rule at yet.")
            return lines.joined(separator: "\n")
        }
        lines += [
            "configure",
            "set firewall ipv6-name \(ruleset) rule \(ruleRef(rule)) destination address \(new)",
            "commit",
            "save",
            "exit",
        ]
        return lines.joined(separator: "\n")
    }

    public static func ipv6NewRule(ruleset: String, rule: Int?, address: String, port: Int) -> String {
        let r = "set firewall ipv6-name \(ruleset) rule \(ruleRef(rule))"
        return [
            "configure",
            "\(r) action accept",
            "\(r) description 'Riptide peer port'",
            "\(r) destination address \(address)",
            "\(r) destination port \(port)",
            "\(r) protocol tcp_udp",
            "commit",
            "save",
            "exit",
        ].joined(separator: "\n")
    }

    public static func ipv4PortForward(lanAddress: String, port: Int) -> String {
        [
            "# Requires port-forward to be set up already (wan-interface, lan-interface, auto-firewall enable).",
            "configure",
            "set port-forward rule <rule> description 'Riptide peer port'",
            "set port-forward rule <rule> original-port \(port)",
            "set port-forward rule <rule> protocol tcp_udp",
            "set port-forward rule <rule> forward-to address \(lanAddress)",
            "set port-forward rule <rule> forward-to port \(port)",
            "commit",
            "save",
            "exit",
        ].joined(separator: "\n")
    }
}
