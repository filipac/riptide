import Foundation
import Testing
@testable import TorrentKit

struct EdgeRouterTests {
    /// Shaped like the owner's EdgeRouter X config (addresses from the documentation range).
    let config = """
    set firewall ipv6-name WAN6_IN default-action drop
    set firewall ipv6-name WAN6_IN description 'WAN inbound ipv6 traffic forwarded to LAN'
    set firewall ipv6-name WAN6_IN rule 10 action accept
    set firewall ipv6-name WAN6_IN rule 10 state established enable
    set firewall ipv6-name WAN6_IN rule 30 action drop
    set firewall ipv6-name WAN6_IN rule 50 action accept
    set firewall ipv6-name WAN6_IN rule 50 description 'Transmission IPv6'
    set firewall ipv6-name WAN6_IN rule 50 destination address '2001:db8:1:2:10bb:bd9:f02c:2bf2'
    set firewall ipv6-name WAN6_IN rule 50 destination port 64734
    set firewall ipv6-name WAN6_IN rule 50 protocol tcp_udp
    set firewall ipv6-name WAN6_IN rule 51 action accept
    set firewall ipv6-name WAN6_IN rule 51 description 'qBittorrent IPv6'
    set firewall ipv6-name WAN6_IN rule 51 destination address '2001:db8:1:2:10bb:bd9:f02c:2bf2'
    set firewall ipv6-name WAN6_IN rule 51 destination port 15927
    set firewall ipv6-name WAN6_IN rule 51 protocol tcp_udp
    set port-forward auto-firewall enable
    set port-forward lan-interface switch0
    set port-forward rule 1 description 'emby 1'
    set port-forward rule 1 forward-to address 192.168.1.133
    set port-forward rule 1 forward-to port 8096
    set port-forward rule 1 original-port 8096
    set port-forward rule 1 protocol tcp_udp
    """

    @Test func parsesRulesAndForwards() throws {
        let c = EdgeRouterConfig.parse(config)
        let rule = try #require(c.peerRule(ruleset: "WAN6_IN", port: 15927))
        #expect(rule.number == 51 && rule.description == "qBittorrent IPv6" && rule.proto == "tcp_udp")
        #expect(rule.destinationAddress == "2001:db8:1:2:10bb:bd9:f02c:2bf2")
        #expect(c.peerRule(ruleset: "WAN6_IN", port: 1234) == nil)
        #expect(c.rules(ruleset: "WAN6_IN", targeting: "2001:db8:1:2:10bb:bd9:f02c:2bf2", excluding: 51).map(\.number) == [50])
        #expect(c.portForwardEnabled)
        #expect(c.peerForward(port: 8096)?.forwardAddress == "192.168.1.133")
        #expect(c.peerForward(port: 15927) == nil)
        #expect(EdgeRouterConfig.nextFreeNumber(c.portForwards.keys, after: 1) == 2)
        #expect(EdgeRouterConfig.nextFreeNumber([50, 51], after: 50) == 52)
    }

    @Test func portSpecsAndTokens() {
        #expect(EdgeRouterConfig.portSpec("15927", contains: 15927))
        #expect(EdgeRouterConfig.portSpec("80,15927", contains: 15927))
        #expect(EdgeRouterConfig.portSpec("15000-16000", contains: 15927))
        #expect(!EdgeRouterConfig.portSpec("1-100", contains: 15927))
        #expect(EdgeRouterConfig.tokens("set a b 'two words' 'x:y'") == ["set", "a", "b", "two words", "x:y"])
        #expect(IPv6.same("2001:db8::1", "2001:0db8:0:0::1"))
    }

    @Test func plansExactCommands() throws {
        #expect(try EdgeRouterPlan.updateIPv6(ruleset: "WAN6_IN", rules: [51, 50], address: "2001:db8::5")
                == ["set firewall ipv6-name WAN6_IN rule 51 destination address 2001:db8::5",
                    "set firewall ipv6-name WAN6_IN rule 50 destination address 2001:db8::5"])
        #expect(try EdgeRouterPlan.updateIPv6(ruleset: "WAN6_IN", rules: [51], address: nil)
                == ["delete firewall ipv6-name WAN6_IN rule 51 destination address"])
        let created = try EdgeRouterPlan.createIPv6(ruleset: "WAN6_IN", rule: 52, address: "2001:db8::5", port: 15927)
        #expect(created.contains("set firewall ipv6-name WAN6_IN rule 52 destination port 15927"))
        #expect(created.contains("set firewall ipv6-name WAN6_IN rule 52 destination address 2001:db8::5"))
        #expect(try EdgeRouterPlan.createForward(rule: 4, lanAddress: "192.168.1.133", port: 15927)
                .contains("set port-forward rule 4 forward-to address 192.168.1.133"))
        let script = EdgeRouterPlan.script(["set x 1"])
        #expect(script.hasPrefix("W=/opt/vyatta/sbin/vyatta-cfg-cmd-wrapper; $W begin"))
        #expect(script.contains("$W set x 1 || { $W discard; $W end; exit 11; }"))
        #expect(script.hasSuffix("$W save || { $W end; exit 13; }; $W end"))
    }

    @Test func rejectsAnythingThatCouldInjectCommands() {
        #expect(throws: (any Error).self) { try EdgeRouterPlan.updateIPv6(ruleset: "WAN6_IN; reboot", rules: [51], address: "2001:db8::1") }
        #expect(throws: (any Error).self) { try EdgeRouterPlan.updateIPv6(ruleset: "WAN6_IN", rules: [51], address: "2001:db8::1; reboot") }
        #expect(throws: (any Error).self) { try EdgeRouterPlan.updateIPv6(ruleset: "WAN6_IN", rules: [0], address: "2001:db8::1") }
        #expect(throws: (any Error).self) { try EdgeRouterPlan.createForward(rule: 4, lanAddress: "1.2.3.4 && x", port: 15927) }
        #expect(throws: (any Error).self) { try EdgeRouterPlan.createIPv6(ruleset: "WAN6_IN", rule: 5, address: nil, port: 70000) }
        #expect(!RouterSSH.validHost("-oProxyCommand=x") && !RouterSSH.validHost("a b") && RouterSSH.validHost("192.168.1.1"))
        #expect(!RouterSSH.validUser("-l") && !RouterSSH.validUser("a;b") && RouterSSH.validUser("ubnt") && RouterSSH.validUser(""))
        #expect(RouterSSH.arguments(host: "192.168.1.1", user: "ubnt", port: 22, command: "x").suffix(2) == ["ubnt@192.168.1.1", "x"])
    }
}
