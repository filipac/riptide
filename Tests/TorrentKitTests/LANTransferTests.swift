import Testing
@testable import TorrentKit

@Suite struct LANTransferTests {
    @Test func othersShareTheBudget() {
        #expect(UploadPriority.perTorrentCap(budgetBps: 500 * 1024, activeOthers: 0) == 500 * 1024)
        #expect(UploadPriority.perTorrentCap(budgetBps: 500 * 1024, activeOthers: 5) == 100 * 1024)
        #expect(UploadPriority.perTorrentCap(budgetBps: 500 * 1024, activeOthers: 10_000) == 1024)  // floor
    }

    @Test func capsCombineWithOwnLimits() {
        #expect(UploadPriority.combined(own: 0, cap: nil) == 0)
        #expect(UploadPriority.combined(own: 50_000, cap: nil) == 50_000)
        #expect(UploadPriority.combined(own: 0, cap: 10_000) == 10_000)
        #expect(UploadPriority.combined(own: 5_000, cap: 10_000) == 5_000)
        #expect(UploadPriority.combined(own: 50_000, cap: 10_000) == 10_000)
    }

    @Test func peerAddresses() {
        func parts(_ text: String) -> [String]? {
            PeerAddress(text, defaultPort: 15927).map { [$0.host, String($0.port)] }
        }
        #expect(parts("192.168.1.20:51413") == ["192.168.1.20", "51413"])
        #expect(parts(" 192.168.1.20 ") == ["192.168.1.20", "15927"])
        #expect(parts("[2a02:2f08::1]:6881") == ["2a02:2f08::1", "6881"])
        #expect(parts("fe80::1") == ["fe80::1", "15927"])
        #expect(parts("macbook.local:15927") == ["macbook.local", "15927"])
        #expect(parts("macbook.local") == ["macbook.local", "15927"])
        #expect(PeerAddress("192.168.1.20", defaultPort: 1)?.isIP == true)
        #expect(PeerAddress("macbook.local", defaultPort: 1)?.isIP == false)
        #expect(parts("192.168.1.20:0") == nil)
        #expect(parts("192.168.1.20:abc") == nil)
        #expect(parts("not a host") == nil)
        #expect(parts("") == nil)
    }

    @Test func formatsAddresses() {
        #expect(PeerAddress.format(ip: "192.168.1.133", port: 15927) == "192.168.1.133:15927")
        #expect(PeerAddress.format(ip: "2a02::1", port: 6881) == "[2a02::1]:6881")
        #expect(PeerAddress(PeerAddress.format(ip: "2a02::1", port: 6881), defaultPort: 1)?.host == "2a02::1")
    }

    @Test func resolvesLocalhost() async {
        let addresses = await PeerAddress("localhost", defaultPort: 1)!.resolve()
        #expect(addresses.contains("127.0.0.1") || addresses.contains("::1"))
        #expect(await PeerAddress("10.0.0.5", defaultPort: 1)!.resolve() == ["10.0.0.5"])
    }
}

@Suite struct LocalNetworkTests {
    @Test func localAddresses() {
        for ip in ["192.168.1.133", "10.0.0.5", "172.16.0.1", "172.31.255.255", "169.254.3.4", "127.0.0.1",
                   "::ffff:192.168.1.20", "fd12:3456::1", "fe80::1", "::1"] {
            #expect(LocalNetwork.isLocal(ip), "\(ip)")
        }
        for ip in ["8.8.8.8", "172.32.0.1", "172.15.0.1", "192.169.0.1", "2a02:2f08:8903:5c01::1", "::", "garbage", ""] {
            #expect(!LocalNetwork.isLocal(ip), "\(ip)")
        }
    }

    @Test func lanUploadCapsInternetUploads() {
        var s = EngineSettings()
        func up(_ settings: EngineSettings, lan: Bool, downloads: Bool = false) -> String? {
            settings.libtorrentSettings(listenInterfaces: "", openFileLimit: 1000, downloadsActive: downloads,
                                        lanUploadActive: lan)["upload_rate_limit"]
        }
        #expect(up(s, lan: false) == "0")
        #expect(up(s, lan: true) == String(500 * 1024))
        s.prioritizeDownloads = true
        s.prioritizedUploadKBps = 200
        #expect(up(s, lan: true, downloads: true) == String(200 * 1024))  // strictest cap wins
        s.lanUploadFirst = false
        #expect(up(s, lan: true) == "0")
    }
}

@Suite struct OnLinkTests {
    @Test func sameSubnetCountsAsLocal() {
        let own = [
            InterfaceAddress(interface: "en8", family: .v6, address: "2a02:2f08:8903:5c01:10bb:bd9:f02c:2bf2", prefixLength: 64),
            InterfaceAddress(interface: "en8", family: .v4, address: "85.1.2.3", prefixLength: 24),
        ]
        #expect(LocalNetwork.isOnLink("2a02:2f08:8903:5c01::77", addresses: own))
        #expect(!LocalNetwork.isOnLink("2a02:2f08:8903:5c02::77", addresses: own))
        #expect(LocalNetwork.isOnLink("85.1.2.200", addresses: own))
        #expect(!LocalNetwork.isOnLink("85.1.3.1", addresses: own))
        #expect(LocalNetwork.isOnLink("192.168.1.20", addresses: []))
        #expect(LocalNetwork.isOnLink("fe80::1%en0", addresses: []))
        #expect(!LocalNetwork.isOnLink("8.8.8.8", addresses: own))
    }
}

@Suite struct SubnetRangeTests {
    @Test func ownSubnetsBecomeRanges() {
        let addresses = [
            InterfaceAddress(interface: "en8", family: .v6, address: "2a02:2f08:8903:5c01:10bb:bd9:f02c:2bf2", prefixLength: 64),
            InterfaceAddress(interface: "en8", family: .v6, address: "2a02:2f08:8903:5c01:5953:a69a:60d9:ba2e", prefixLength: 64),
            InterfaceAddress(interface: "en8", family: .v4, address: "192.168.1.133", prefixLength: 24),  // already local
            InterfaceAddress(interface: "en9", family: .v4, address: "85.1.2.3", prefixLength: 24),
            InterfaceAddress(interface: "en8", family: .v6, address: "fe80::1", prefixLength: 64),        // already local
            InterfaceAddress(interface: "utun4", family: .v6, address: "2a01::5", prefixLength: 64, isPointToPoint: true),
            InterfaceAddress(interface: "lo0", family: .v4, address: "127.0.0.1", prefixLength: 8, isLoopback: true),
            InterfaceAddress(interface: "en0", family: .v6, address: "2a03::9", prefixLength: 16),           // too wide
        ]
        let ranges = LocalNetwork.subnetRanges(addresses).map { "\($0.first) - \($0.last)" }
        #expect(ranges == [
            "2a02:2f08:8903:5c01:: - 2a02:2f08:8903:5c01:ffff:ffff:ffff:ffff",
            "85.1.2.0 - 85.1.2.255",
        ])
    }
}
