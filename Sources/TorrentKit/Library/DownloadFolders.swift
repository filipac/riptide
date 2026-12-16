import Foundation

/// Resolves iOS download folders before libtorrent opens files from the previous installation.
public enum DownloadFolders {
    public static func currentPath(of saved: String, documents: String, picked: [String],
                                   moved: [(old: String, new: String)]) -> String? {
        // Foundation and libtorrent may use /private/var and /var for the same folder.
        func parts(_ path: String) -> [Substring] {
            let components = path.split(separator: "/")
            return components.starts(with: ["private", "var"]) ? Array(components.dropFirst()) : components
        }
        let path = parts(saved)
        guard saved.hasPrefix("/"), !path.contains("..") else { return nil }

        func depth(of root: String) -> Int {
            let prefix = parts(root)
            return root.hasPrefix("/") && path.starts(with: prefix) ? prefix.count : -1
        }
        func rebased(to root: String, after depth: Int) -> String {
            let tail = path.dropFirst(depth)
            guard !tail.isEmpty else { return root }
            return root + (root.hasSuffix("/") ? "" : "/") + tail.joined(separator: "/")
        }

        // A nested bookmark can move independently of its parent. A more specific
        // folder that still resolves in place also takes precedence over a moved parent.
        var closest = depth(of: documents)
        for folder in picked { closest = max(closest, depth(of: folder)) }
        var destination: String?
        for move in moved {
            let length = depth(of: move.old)
            if length > closest {
                closest = length
                destination = move.new
            }
        }
        if closest >= 0 { return destination.map { rebased(to: $0, after: closest) } }

        // Only Apple's app container changes on reinstall. An unavailable external
        // drive might have its own Documents directory and must keep its original path.
        for i in path.indices where i >= 4 && path[i] == "Documents" {
            guard path[(i - 4)..<(i - 1)].elementsEqual(["Containers", "Data", "Application"]),
                  UUID(uuidString: String(path[i - 1])) != nil else { continue }
            return rebased(to: documents, after: i + 1)
        }
        return nil
    }

    /// Some Files providers report writable folders incorrectly. Create only our own probe.
    public static func canWrite(to url: URL) -> Bool {
        let probe = url.appendingPathComponent(".riptide-write-test-\(UUID().uuidString)")
        do {
            try Data().write(to: probe, options: .withoutOverwriting)
            try FileManager.default.removeItem(at: probe)
            return true
        } catch {
            return false
        }
    }
}
