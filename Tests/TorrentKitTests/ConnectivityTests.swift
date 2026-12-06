import Foundation
import Testing
@testable import TorrentKit

struct PortOwnershipTests {
    /// Captured from `lsof +c 0 -nP -i TCP:15927 -i UDP:15927 -F pcPnTt` while qBittorrent held the port.
    let qbittorrentLsof = """
    p74719
    cqbittorrent
    f21
    tIPv4
    PTCP
    n127.0.0.1:15927
    TST=LISTEN
    f22
    tIPv4
    PUDP
    n127.0.0.1:15927
    f25
    tIPv4
    PTCP
    n192.168.1.188:15927
    TST=LISTEN
    f26
    tIPv4
    PUDP
    n192.168.1.188:15927
    f29
    tIPv6
    PTCP
    n[fe80:1::1]:15927
    TST=LISTEN
    f30
    tIPv6
    PTCP
    n[2a02:2f08:831e:2801:c5e:1f8f:6bd4:15de]:15927
    TST=LISTEN
    f31
    tIPv4
    PTCP
    n192.168.1.188:50000->1.2.3.4:15927
    TST=ESTABLISHED
    p999
    criptide
    f10
    tIPv4
    PTCP
    n*:15927
    TST=LISTEN
    """

    @Test func parsesListenersAndSkipsConnections() {
        let l = PortOwnership.parse(lsof: qbittorrentLsof, port: 15927)
        #expect(l.count == 7)
        #expect(l.filter { $0.pid == 74719 && $0.proto == .tcp }.count == 4)
        #expect(l.contains { $0.address == "2a02:2f08:831e:2801:c5e:1f8f:6bd4:15de" && $0.family == .v6 })
        #expect(l.contains { $0.pid == 999 && $0.isWildcard })
        #expect(!l.contains { $0.address.contains("->") })
    }

    @Test func exactBindBeatsWildcard() {
        let l = PortOwnership.parse(lsof: qbittorrentLsof, port: 15927)
        // qBittorrent has the exact address, Riptide (999) only a wildcard: qBittorrent gets the traffic.
        let s = ConnectivityEvaluator.listenState(address: "192.168.1.188", family: .v4, proto: .tcp, listeners: l, ourPID: 999)
        guard case .otherProcess(let holder) = s else { Issue.record("expected another process, got \(s)"); return }
        #expect(holder.pid == 74719)
        // An address qBittorrent didn't bind falls through to Riptide's wildcard.
        #expect(ConnectivityEvaluator.listenState(address: "192.168.1.133", family: .v4, proto: .tcp, listeners: l, ourPID: 999) == .riptide)
        #expect(ConnectivityEvaluator.listenState(address: "2001:db8::9", family: .v6, proto: .tcp, listeners: l, ourPID: 999) == .notListening)
    }
}

struct InterfaceClassificationTests {
    let snapshot = NetworkSnapshot(addresses: [
        InterfaceAddress(interface: "en8", family: .v4, address: "192.168.1.133", prefixLength: 24),
        InterfaceAddress(interface: "en8", family: .v6, address: "2a02:2f08:831e:2801:c5e:1f8f:6bd4:15de", prefixLength: 64, flags: [.autoconf, .secured]),
        InterfaceAddress(interface: "en8", family: .v6, address: "2a02:2f08:831e:2801:a08f:52aa:1a91:9424", prefixLength: 64, flags: [.autoconf, .temporary]),
        InterfaceAddress(interface: "en8", family: .v6, address: "2a02:2f08:831e:2801:1111:2222:3333:4444", prefixLength: 64, flags: [.autoconf, .temporary, .deprecated]),
        InterfaceAddress(interface: "en8", family: .v6, address: "fe80::1", prefixLength: 64),
        InterfaceAddress(interface: "en8", family: .v6, address: "fd00::5", prefixLength: 64, flags: [.autoconf]),
        InterfaceAddress(interface: "en0", family: .v4, address: "192.168.1.188", prefixLength: 24),
        InterfaceAddress(interface: "en0", family: .v6, address: "2a02:2f08:831e:2801:146f:4955:32a0:2482", prefixLength: 64, flags: [.autoconf, .secured]),
        InterfaceAddress(interface: "utun4", family: .v6, address: "2001:db8:ffff::2", prefixLength: 64, isPointToPoint: true),
        InterfaceAddress(interface: "lo0", family: .v4, address: "127.0.0.1", prefixLength: 8, isLoopback: true),
    ], primaryInterface: "en8", displayNames: ["en8": "USB 10/100/1G/2.5G LAN", "en0": "Wi-Fi"])

    @Test func stableVersusTemporary() {
        #expect(snapshot.stableIPv6(on: "en8")?.address == "2a02:2f08:831e:2801:c5e:1f8f:6bd4:15de")
        #expect(snapshot.temporaryIPv6(on: "en8").map(\.address) == ["2a02:2f08:831e:2801:a08f:52aa:1a91:9424"])
        #expect(snapshot.ipv4(on: "en8")?.address == "192.168.1.133")
        #expect(snapshot.candidateInterfaces == ["en8", "en0"])
        #expect(snapshot.allStableIPv6 == ["2a02:2f08:831e:2801:146f:4955:32a0:2482", "2a02:2f08:831e:2801:c5e:1f8f:6bd4:15de"])
        #expect(snapshot.displayName("en0") == "Wi-Fi (en0)")
    }

    @Test func liveEnumerationFindsLoopback() {
        #expect(NetworkInspector.addresses().contains { $0.isLoopback && $0.address == "127.0.0.1" })
    }
}

struct StaleFirewallTests {
    let verified = AddressRecord(address: "2a02:2f08:831e:2801:c5e:1f8f:6bd4:15de", interface: "en8")

    @Test func noWarningWhenUnchangedOrNeverVerified() {
        let same = InterfaceAddress(interface: "en8", family: .v6, address: verified.address, prefixLength: 64, flags: [.secured])
        #expect(ConnectivityEvaluator.staleWarning(verified: verified, current: same, currentInterface: "en8", ruleset: "WAN6_IN", rule: 30, port: 15927) == nil)
        #expect(ConnectivityEvaluator.staleWarning(verified: nil, current: same, currentInterface: "en8", ruleset: "WAN6_IN", rule: 30, port: 15927) == nil)
    }

    @Test func prefixChangeProducesExactRuleUpdate() throws {
        let moved = InterfaceAddress(interface: "en8", family: .v6, address: "2a02:2f08:9999:aa00:77:1:2:3", prefixLength: 64, flags: [.secured])
        let w = try #require(ConnectivityEvaluator.staleWarning(verified: verified, current: moved, currentInterface: "en8", ruleset: "WAN6_IN", rule: 30, port: 15927))
        #expect(w.reason == .prefixChanged)
        #expect(w.previous.address == verified.address)
        #expect(w.current?.address == moved.address)
        #expect(w.commands.contains("set firewall ipv6-name WAN6_IN rule 30 destination address 2a02:2f08:9999:aa00:77:1:2:3"))
        #expect(w.commands.contains("commit") && w.commands.contains("save"))
    }

    @Test func interfaceSwitchAndUnknownRuleNumber() throws {
        let wifi = InterfaceAddress(interface: "en0", family: .v6, address: "2a02:2f08:831e:2801:146f:4955:32a0:2482", prefixLength: 64, flags: [.secured])
        let w = try #require(ConnectivityEvaluator.staleWarning(verified: verified, current: wifi, currentInterface: "en0", ruleset: "WAN6_IN", rule: nil, port: 15927))
        #expect(w.reason == .interfaceChanged)
        #expect(w.commands.contains("rule <rule> destination address 2a02:2f08:831e:2801:146f:4955:32a0:2482"))
        #expect(w.commands.contains("show configuration commands"))
        #expect(w.explanation.contains("en8") && w.explanation.contains("en0"))
    }

    @Test func prefix64() {
        #expect(IPv6.prefix64("2a02:2f08:831e:2801:c5e:1f8f:6bd4:15de") == "2a02:2f08:831e:2801")
        #expect(IPv6.prefix64("2001:db8::1") == "2001:db8:0:0")
        #expect(IPv6.prefix64("nope") == nil)
    }
}

struct EndpointVerdictTests {
    func endpoint(_ listener: LocalListenState, _ outcome: PortCheckResult.Outcome?) -> EndpointCheck {
        EndpointCheck(kind: .ipv6Stable, interface: "en8", localAddress: "2001:db8::1", localPort: 15927,
                      publicAddress: "2001:db8::1", publicPort: 15927, tcpListener: listener, udpListener: listener,
                      tcp: outcome.map { PortCheckResult(outcome: $0, detail: "") })
    }

    @Test func successOnlyCountsWhenRiptideOwnsTheListener() {
        #expect(endpoint(.riptide, .reachable).verifiedForRiptide)
        #expect(endpoint(.riptide, .reachable).verdict == .reachable)
        let other = endpoint(.otherProcess(PortHolder(pid: 1, name: "qBittorrent")), .reachable)
        #expect(!other.verifiedForRiptide)
        #expect(other.verdict == .reachableByOtherApp)
        #expect(endpoint(.riptide, .unreachable).verdict == .notReachable)
        #expect(endpoint(.riptide, .couldNotVerify).verdict == .couldNotVerify)
        #expect(endpoint(.riptide, nil).verdict == .untested)
        #expect(endpoint(.riptide, .reachable).udpLabel.contains("unverified"))
    }

    @Test func mappingCreatedIsSeparateFromVerified() {
        var m = MappingStatus(enabled: true)
        #expect(m.state == .requesting)
        m.entries.append(.init(transport: "NAT-PMP", proto: "TCP", externalPort: nil, error: "no router", date: Date()))
        #expect(m.state == .failed)
        m.entries.append(.init(transport: "UPnP", proto: "TCP", externalPort: 40001, error: nil, date: Date()))
        #expect(m.state == .mapped)
        #expect(m.summary.contains("40001"))
        #expect(MappingStatus(enabled: false).state == .disabled)
    }

    @Test func checkerResponseParsing() {
        let ok = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\n1\r\n0\r\n\r\n".utf8)
        #expect(TransmissionPortChecker.interpret(ok, host: "x").outcome == .reachable)
        let closed = Data("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n0".utf8)
        #expect(TransmissionPortChecker.interpret(closed, host: "x").outcome == .unreachable)
        let down = Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n".utf8)
        let r = TransmissionPortChecker.interpret(down, host: "x")
        #expect(r.outcome == .couldNotVerify && r.detail.contains("502"))
        #expect(TransmissionPortChecker.interpret(Data("garbage".utf8), host: "x").outcome == .couldNotVerify)
    }
}

struct PerAddressMappingTests {
    @Test func mappingIsChosenForTheTestedLANAddress() {
        var m = MappingStatus(enabled: true)
        m.entries = [
            .init(transport: "NAT-PMP", proto: "TCP", externalPort: 15928, error: nil, date: Date(), localAddress: "192.168.1.188"),
            .init(transport: "NAT-PMP", proto: "TCP", externalPort: 15927, error: nil, date: Date(), localAddress: "192.168.1.133"),
            .init(transport: "UPnP", proto: "UDP", externalPort: 15927, error: nil, date: Date(), localAddress: "192.168.1.133"),
        ]
        #expect(m.tcpMapping(for: "192.168.1.133")?.externalPort == 15927)
        #expect(m.tcpMapping(for: "192.168.1.188")?.externalPort == 15928)
        #expect(m.tcpMapping(for: "192.168.1.50") == nil)
        #expect(m.state(for: "192.168.1.50") == .requesting)
        #expect(m.summary(for: "192.168.1.133").contains("→ 192.168.1.133"))
    }
}
