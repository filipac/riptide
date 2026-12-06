import Foundation

/// File names for .torrent files written by Riptide (export, create).
public enum TorrentFileNaming {
    /// `<name>.torrent`, safe for Finder: no "/" or ":" (path separators), no leading dot (hidden), ≤ 255 bytes.
    public static func fileName(for name: String) -> String { stem(name) + ".torrent" }

    /// File names for writing several torrents into one folder: "Name.torrent", "Name (2).torrent", …
    /// Compared case-insensitively, like the default APFS volume; `existing` are names already in the folder.
    public static func uniqueFileNames(for names: [String], existing: Set<String> = []) -> [String] {
        var taken = Set(existing.map { $0.lowercased() })
        return names.map { name in
            let base = stem(name)
            var candidate = base + ".torrent"
            var n = 2
            while taken.contains(candidate.lowercased()) {
                candidate = "\(base) (\(n)).torrent"
                n += 1
            }
            taken.insert(candidate.lowercased())
            return candidate
        }
    }

    /// `<folder>/<name>.torrent`, numbered when that file already exists.
    public static func uniqueURL(for name: String, in folder: URL, fileManager: FileManager = .default) -> URL {
        let existing = (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
        let file = uniqueFileNames(for: [name], existing: Set(existing))[0]
        return folder.appendingPathComponent(file, isDirectory: false)
    }

    /// Where a new torrent goes by default: next to its content, or Downloads when that folder is read-only.
    public static func defaultFolder(for source: URL, downloads: URL, isWritable: (URL) -> Bool) -> URL {
        let parent = source.deletingLastPathComponent()
        return isWritable(parent) ? parent : downloads
    }

    private static func stem(_ name: String) -> String {
        var s = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        s = String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix(".") { s.removeFirst() }
        if s.isEmpty { s = "Untitled" }
        // Leave room for " (999).torrent" within the 255-byte file name limit.
        while s.utf8.count > 240 { s.removeLast() }
        return s
    }
}
