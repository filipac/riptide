import Foundation

/// Rules for "the torrent's data is gone" (moved, deleted, drive not mounted) and for pointing a torrent
/// at the folder that now holds it.
public enum MissingData {
    /// libtorrent's wording for a missing file (ENOENT and friends). Other disk errors — permissions, a full
    /// disk — aren't missing data: the files may be right there.
    public static func mentionsMissingFiles(_ message: String) -> Bool {
        let m = message.lowercased()
        return ["no such file", "file not found", "does not exist", "cannot find the"].contains { m.contains($0) }
    }

    /// The file a `.fileError` names ("<path>: No such file or directory"), when it's absolute and missing-type.
    public static func missingPath(inFileError message: String) -> String? {
        guard mentionsMissingFiles(message), let r = message.range(of: ": ", options: .backwards) else { return nil }
        let path = String(message[..<r.lowerBound])
        return path.hasPrefix("/") ? path : nil
    }

    /// Whether the periodic disk check looks at a torrent: libtorrent believes it has data, or it was complete
    /// once (after a restart with the data gone, libtorrent rechecks it down to 0 % and starts over).
    /// Torrents being checked or moved are in flux.
    public static func shouldCheckDisk(_ t: TorrentStatus) -> Bool {
        guard t.hasMetadata else { return false }
        switch t.activity {
        case .checking, .moving, .downloadingMetadata: return false
        default: return t.totalDone > 0 || t.completedDate != nil
        }
    }

    /// The torrent's top-level items in its save folder (normally one folder, or one file), from its file paths.
    public static func topLevelItems(_ paths: [String]) -> [String] {
        var seen = Set<String>(), items: [String] = []
        for p in paths {
            guard let first = p.split(separator: "/", omittingEmptySubsequences: true).first.map(String.init),
                  seen.insert(first).inserted else { continue }
            items.append(first)
        }
        return items
    }

    /// Data is missing on disk when none of the torrent's top-level items exists in its save folder.
    /// No items (no metadata) = unknown = not missing.
    public static func isGoneFromDisk(savePath: String, items: [String], exists: (String) -> Bool) -> Bool {
        !items.isEmpty && !items.contains { exists(join(savePath, $0)) }
    }

    /// The torrent's data is gone: its error says a file is missing, or (unless it's being checked or moved)
    /// the disk check didn't find it, or a file error reported a missing file that's still missing.
    public static func isMissing(_ t: TorrentStatus, goneFromDisk: Bool, fileErrorPending: Bool) -> Bool {
        if mentionsMissingFiles(t.error) { return true }
        if t.activity == .checking || t.activity == .moving { return false }
        return goneFromDisk || fileErrorPending
    }

    /// The save path to set when the user picks "the folder that now contains the data": that folder when a
    /// top-level item is inside it, or its parent when they picked the torrent's own folder. nil when the data
    /// isn't there (setting it would make libtorrent download everything again into that folder).
    public static func savePath(forChosen folder: String, items: [String], exists: (String) -> Bool) -> String? {
        let folder = folder.count > 1 && folder.hasSuffix("/") ? String(folder.dropLast()) : folder
        guard !items.isEmpty else { return folder }
        if items.contains(where: { exists(join(folder, $0)) }) { return folder }
        let name = (folder as NSString).lastPathComponent
        if items.contains(name) {
            let parent = (folder as NSString).deletingLastPathComponent
            if items.contains(where: { exists(join(parent, $0)) }) { return parent }
        }
        return nil
    }

    static func join(_ folder: String, _ item: String) -> String { (folder as NSString).appendingPathComponent(item) }
}
