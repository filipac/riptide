import Foundation

/// Literal find & replace in announce URLs (a new passkey, a tracker's new domain).
public enum TrackerRewrite {
    public static func replace(in url: String, find: String, with replacement: String, caseSensitive: Bool) -> String {
        guard !find.isEmpty else { return url }
        return url.replacingOccurrences(of: find, with: replacement, options: caseSensitive ? [] : .caseInsensitive)
    }

    /// `list` with the text replaced. URLs that became duplicates of an earlier one (two mirrors renamed to the
    /// same domain) are dropped.
    public static func apply(to list: [TrackerEntry], find: String, with replacement: String,
                             caseSensitive: Bool) -> [TrackerEntry] {
        var seen = Set<String>()
        return list.compactMap { e in
            let url = replace(in: e.url, find: find, with: replacement, caseSensitive: caseSensitive)
            return seen.insert(url).inserted ? TrackerEntry(url: url, tier: e.tier) : nil
        }
    }

    public struct Rename: Sendable, Hashable {
        public let from: String
        public let to: String
    }

    public struct Change: Sendable, Hashable, Identifiable {
        public var id: String { torrentID }
        public let torrentID: String
        public let before: [TrackerEntry]
        public let after: [TrackerEntry]
        /// The URLs the replacement changed.
        public let renames: [Rename]
        /// Resulting URLs libtorrent couldn't announce to.
        public let invalidURLs: [String]
    }

    /// The torrents whose tracker list the replacement changes, by id.
    public static func plan(_ lists: [String: [TrackerEntry]], find: String, with replacement: String,
                            caseSensitive: Bool) -> [Change] {
        guard !find.isEmpty else { return [] }
        return lists.compactMap { id, before in
            let renames = before.compactMap { e -> Rename? in
                let url = replace(in: e.url, find: find, with: replacement, caseSensitive: caseSensitive)
                return url == e.url ? nil : Rename(from: e.url, to: url)
            }
            guard !renames.isEmpty else { return nil }
            let after = apply(to: before, find: find, with: replacement, caseSensitive: caseSensitive)
            return Change(torrentID: id, before: before, after: after, renames: renames,
                          invalidURLs: renames.map(\.to).filter { !TrackerURL.isValid($0) })
        }
        .sorted { $0.torrentID < $1.torrentID }
    }
}

/// Working copy for editing the trackers of one or more torrents. Rows are the union of their trackers.
/// Saving changes only what was edited: untouched trackers keep each torrent's own tier and order, so editing
/// several torrents at once doesn't flatten their differences.
public struct TrackerListEditor: Sendable, Equatable {
    public struct Row: Identifiable, Sendable, Hashable {
        public let id: UUID
        public var url: String
        /// Lowest tier among the torrents that list it; applied to all of them once edited.
        public var tier: Int
        /// Torrents that get this tracker.
        public var torrents: Set<String>
        /// The original URLs this row stands for (several after a replacement merged rows; empty = added).
        public var origins: Set<String>
        public var tierEdited = false

        public var host: String { TrackerURL.host(url) }
        public var isValid: Bool { TrackerURL.isValid(url) }
        /// Added, or changed by a replacement.
        public var isEdited: Bool { !origins.contains(url) }
    }

    public let original: [String: [TrackerEntry]]
    public private(set) var rows: [Row] = []
    /// Rows were dragged: their order then applies to every torrent.
    public private(set) var reordered = false

    public var torrentIDs: Set<String> { Set(original.keys) }

    public init(_ lists: [String: [TrackerEntry]]) {
        original = lists
        for id in lists.keys.sorted() {
            for e in lists[id] ?? [] {
                if let i = rows.firstIndex(where: { $0.url == e.url }) {
                    rows[i].tier = min(rows[i].tier, e.tier)
                    rows[i].torrents.insert(id)
                } else {
                    rows.append(Row(id: UUID(), url: e.url, tier: e.tier, torrents: [id], origins: [e.url]))
                }
            }
        }
        sortByTier()
    }

    // MARK: Editing

    /// Adds a tracker to every torrent (an existing row is extended to all of them).
    public mutating func add(_ url: String, tier: Int) {
        let url = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return }
        if let i = rows.firstIndex(where: { $0.url == url }) {
            rows[i].torrents = torrentIDs
        } else {
            rows.append(Row(id: UUID(), url: url, tier: max(0, tier), torrents: torrentIDs, origins: [], tierEdited: true))
            sortByTier()
        }
    }

    public mutating func remove(_ ids: Set<UUID>) { rows.removeAll { ids.contains($0.id) } }

    public mutating func setTier(_ id: UUID, _ tier: Int) {
        guard let i = rows.firstIndex(where: { $0.id == id }), rows[i].tier != max(0, tier) else { return }
        rows[i].tier = max(0, tier)
        rows[i].tierEdited = true
        sortByTier()
    }

    /// Drag & drop: moved rows join the tier of the row they land after (or before, at the top).
    public mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.filter { rows.indices.contains($0) }.map { rows[$0] }
        guard !moving.isEmpty else { return }
        var rest = rows.enumerated().filter { !source.contains($0.offset) }.map(\.element)
        let at = min(rest.count, destination - source.filter { $0 < destination }.count)
        let neighbour = at > 0 ? rest[at - 1] : rest.first
        let placed = moving.map { row -> Row in
            var r = row
            if let tier = neighbour?.tier, tier != r.tier {
                r.tier = tier
                r.tierEdited = true
            }
            return r
        }
        rest.insert(contentsOf: placed, at: max(0, at))
        rows = rest
        reordered = true
        sortByTier()
    }

    /// The rows a replacement would change, with their new URL.
    public func previewReplace(find: String, with replacement: String, caseSensitive: Bool) -> [(row: Row, url: String)] {
        rows.compactMap { row in
            let url = TrackerRewrite.replace(in: row.url, find: find, with: replacement, caseSensitive: caseSensitive)
            return url == row.url ? nil : (row, url)
        }
    }

    /// Replaces text in every row; rows that end up identical merge. Returns how many URLs changed.
    @discardableResult
    public mutating func replace(find: String, with replacement: String, caseSensitive: Bool) -> Int {
        let changes = previewReplace(find: find, with: replacement, caseSensitive: caseSensitive)
        for (row, url) in changes {
            if let i = rows.firstIndex(where: { $0.id == row.id }) { rows[i].url = url }
        }
        var merged: [Row] = []
        for row in rows {
            if let i = merged.firstIndex(where: { $0.url == row.url }) {
                merged[i].torrents.formUnion(row.torrents)
                merged[i].origins.formUnion(row.origins)
                merged[i].tierEdited = merged[i].tierEdited || row.tierEdited
                merged[i].tier = min(merged[i].tier, row.tier)
            } else {
                merged.append(row)
            }
        }
        rows = merged
        return changes.count
    }

    // MARK: Result

    /// The tracker list a torrent gets on save.
    public func result(for id: String) -> [TrackerEntry] {
        guard let before = original[id] else { return [] }
        var items: [(entry: TrackerEntry, order: Int)] = []
        for (index, row) in rows.enumerated() where row.torrents.contains(id) {
            // Where the torrent listed this tracker itself; nil = new for this torrent.
            let own = before.enumerated().first { row.origins.contains($0.element.url) }
            let tier = row.tierEdited || own == nil ? row.tier : own!.element.tier
            let order = reordered || own == nil ? before.count + index : own!.offset
            items.append((TrackerEntry(url: row.url, tier: tier), order))
        }
        var seen = Set<String>()
        return items.sorted { ($0.entry.tier, $0.order) < ($1.entry.tier, $1.order) }
            .map(\.entry)
            .filter { seen.insert($0.url).inserted }
    }

    /// New tracker lists for the torrents whose list changed.
    public var changes: [String: [TrackerEntry]] {
        var out: [String: [TrackerEntry]] = [:]
        for (id, before) in original {
            let after = result(for: id)
            if after != Self.byTier(before) { out[id] = after }
        }
        return out
    }

    /// Added or edited URLs libtorrent couldn't announce to (URLs the torrents already had are left alone).
    public var invalidRows: [Row] { rows.filter { $0.isEdited && !$0.isValid } }

    // MARK: Helpers

    private mutating func sortByTier() {
        rows = rows.enumerated().sorted { ($0.element.tier, $0.offset) < ($1.element.tier, $1.offset) }.map(\.element)
    }

    static func byTier(_ list: [TrackerEntry]) -> [TrackerEntry] {
        list.enumerated().sorted { ($0.element.tier, $0.offset) < ($1.element.tier, $1.offset) }.map(\.element)
    }
}
