import Foundation
import Testing
@testable import TorrentKit

struct DownloadFolderTests {
    private let documents = "/var/mobile/Containers/Data/Application/\(UUID().uuidString)/Documents"

    @Test func movesOnlyCompletePathComponentsAndPrefersTheClosestFolder() {
        let moves = [(old: "/Drive/TV", new: "/Media/TV"), (old: "/Drive/TV/Series", new: "/Other/Shows")]
        func restore(_ path: String, picked: [String] = []) -> String? {
            DownloadFolders.currentPath(of: path, documents: documents, picked: picked, moved: moves)
        }
        #expect(restore("/Drive/TV") == "/Media/TV")
        #expect(restore("/Drive/TV/Episode") == "/Media/TV/Episode")
        #expect(restore("/Drive/TV/Series/Été") == "/Other/Shows/Été")
        #expect(restore("/Drive/TV/Local/Episode", picked: ["/Drive/TV/Local"]) == nil)
        #expect(restore("/Drive/TV Shows") == nil)
        #expect(restore("/Drive/TV2/Downloads") == nil)
    }

    @Test func onlyRelocatesTheAppsOwnDocumentsFolder() {
        let previous = "/private/var/mobile/Containers/Data/Application/\(UUID().uuidString)/Documents"
        func restore(_ path: String, picked: [String] = []) -> String? {
            DownloadFolders.currentPath(of: path, documents: documents, picked: picked, moved: [])
        }
        #expect(restore(previous) == documents)
        #expect(restore(previous + "/Book/Documents") == documents + "/Book/Documents")
        #expect(restore(documents + "/Book") == nil)
        #expect(restore(previous + "Backup/Book") == nil)
        #expect(restore("/Volumes/External/Documents/Book") == nil)
        #expect(restore(previous + "/Book", picked: [previous]) == nil)
        #expect(restore(previous + "/Book", picked: [String(previous.dropLast())]) == documents + "/Book")
    }

    @Test func writeCheckLeavesExistingFilesAndNoTemporaryFiles() throws {
        let root = try makeTempDir("folder-check")
        defer { try? FileManager.default.removeItem(at: root) }
        let sentinel = root.appendingPathComponent(".riptide-write-test")
        let contents = Data("existing file".utf8)
        try contents.write(to: sentinel)
        #expect(DownloadFolders.canWrite(to: root))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == [sentinel.lastPathComponent])
        #expect(try Data(contentsOf: sentinel) == contents)
        #expect(!DownloadFolders.canWrite(to: root.appendingPathComponent("missing")))
    }
}
