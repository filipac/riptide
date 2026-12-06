import Foundation

/// A folder whose new .torrent files are added automatically.
public struct WatchFolder: Codable, Identifiable, Hashable, Sendable {
    public enum AfterAdd: String, Codable, CaseIterable, Sendable { case keep, moveToAdded, trash }

    public var id: UUID
    public var path: String
    public var enabled: Bool
    /// Group for torrents no group rule claims (nil = none).
    public var groupID: UUID?
    public var afterAdd: AfterAdd

    /// Subfolder that `.moveToAdded` files go to (not scanned: only the folder's top level is).
    public static let addedFolderName = "Added"

    public init(id: UUID = UUID(), path: String, enabled: Bool = true, groupID: UUID? = nil, afterAdd: AfterAdd = .moveToAdded) {
        self.id = id
        self.path = path
        self.enabled = enabled
        self.groupID = groupID
        self.afterAdd = afterAdd
    }

    private enum CodingKeys: String, CodingKey { case id, path, enabled, groupID, afterAdd }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        path = try c.decode(String.self, forKey: .path)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        groupID = try? c.decodeIfPresent(UUID.self, forKey: .groupID)
        afterAdd = (try? c.decodeIfPresent(AfterAdd.self, forKey: .afterAdd)) ?? .moveToAdded
    }
}

/// One file seen in a watch folder.
public struct WatchFileSample: Sendable, Hashable {
    public var name: String
    public var size: Int64
    public var modified: Date

    public init(name: String, size: Int64, modified: Date) {
        self.name = name
        self.size = size
        self.modified = modified
    }

    public var signature: WatchFileSignature {
        WatchFileSignature(name: name, size: size, modified: modified.timeIntervalSince1970)
    }
}

/// A file version already handled (added, skipped or failed): not retried until it changes.
public struct WatchFileSignature: Codable, Hashable, Sendable {
    public var name: String
    public var size: Int64
    public var modified: Double

    public init(name: String, size: Int64, modified: Double) {
        self.name = name
        self.size = size
        self.modified = modified
    }
}

/// Decides when a watch folder's files are ready to add: a `.torrent` file whose size and modification
/// date stayed the same for `settle` seconds, so files still being written (browser downloads, copies
/// over the network) aren't read half-way.
public struct WatchFolderTracker: Sendable {
    private struct Pending: Sendable {
        var signature: WatchFileSignature
        var since: Date
    }

    public var settle: TimeInterval
    private var pending: [String: Pending] = [:]

    public init(settle: TimeInterval = 2) { self.settle = settle }

    /// Visible `.torrent` files only (Finder's "._" companions and other dotfiles are skipped).
    public static func isCandidate(_ name: String) -> Bool {
        !name.hasPrefix(".") && (name as NSString).pathExtension.lowercased() == "torrent"
    }

    /// Files from one listing that are ready now. Call on every scan; files not in `handled` and unchanged
    /// since an earlier scan at least `settle` seconds ago are returned (once: the caller handles them).
    public mutating func ready(in samples: [WatchFileSample], handled: Set<WatchFileSignature>, now: Date) -> [WatchFileSample] {
        var result: [WatchFileSample] = []
        var seen = Set<String>()
        for s in samples.sorted(by: { $0.name < $1.name }) where Self.isCandidate(s.name) {
            seen.insert(s.name)
            let sig = s.signature
            // An empty file is still being created; a handled one waits until it changes.
            guard s.size > 0, !handled.contains(sig) else { pending[s.name] = nil; continue }
            if let p = pending[s.name], p.signature == sig {
                if now.timeIntervalSince(p.since) >= settle {
                    result.append(s)
                    pending[s.name] = nil
                }
            } else {
                pending[s.name] = Pending(signature: sig, since: now)
            }
        }
        pending = pending.filter { seen.contains($0.key) }
        return result
    }

    /// Handled signatures of files that are gone are forgotten (a file saved again under the same name
    /// is new).
    public static func prune(_ handled: Set<WatchFileSignature>, keeping samples: [WatchFileSample]) -> Set<WatchFileSignature> {
        let present = Set(samples.map(\.signature))
        return handled.filter { present.contains($0) }
    }

    /// The folder's top-level regular files; nil when it can't be read (missing, unmounted, no access).
    public static func list(_ folder: URL) -> [WatchFileSample]? {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys) else {
            return nil
        }
        return urls.compactMap { url in
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { return nil }
            return WatchFileSample(name: url.lastPathComponent, size: Int64(v.fileSize ?? 0),
                                   modified: v.contentModificationDate ?? .distantPast)
        }
    }

    /// "a.torrent" → "a 2.torrent", "a 3.torrent"… when the name is taken.
    public static func uniqueName(_ name: String, taken: Set<String>) -> String {
        guard taken.contains(name) else { return name }
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var n = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            if !taken.contains(candidate) { return candidate }
            n += 1
        }
    }
}
