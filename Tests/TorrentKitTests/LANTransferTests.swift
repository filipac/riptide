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

    @Test func resolvesLocalhost() async {
        let addresses = await PeerAddress("localhost", defaultPort: 1)!.resolve()
        #expect(addresses.contains("127.0.0.1") || addresses.contains("::1"))
        #expect(await PeerAddress("10.0.0.5", defaultPort: 1)!.resolve() == ["10.0.0.5"])
    }
}
