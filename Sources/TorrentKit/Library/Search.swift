import Foundation

/// Torrent-name search the way people type it. Release names use dots, underscores and dashes instead of
/// spaces ("How.I.Met.Your.Mother.S01"), so both sides are split into words, ignoring case and accents:
/// - every typed word must match a word of the name, in any order: its start ("how" finds How, not Show),
///   or anywhere inside it once the word is long enough to be specific ("ruman" → Truman, "e03" → S02E03);
/// - words may run together or be split differently ("spiderman" ↔ "Spider-Man");
/// - small typos are forgiven (one in words of 4–6 letters, two from 7), but only when nothing matches
///   exactly, so "home" lists Homeland without Hope. Words with digits ("s01e02", "1080p") never match
///   fuzzily: one digit off is a different episode.
public struct SearchQuery: Sendable, Equatable {
    public enum Match: Sendable, Equatable { case exact, fuzzy }

    let words: [String]

    public init(_ text: String) { words = Self.words(text) }

    public var isEmpty: Bool { words.isEmpty }

    public func match(_ name: String) -> Match? {
        guard !isEmpty else { return .exact }
        let name = Name(name)
        var fuzzy = false
        for i in words.indices where !covered(i, in: name) {
            let q = words[i]
            guard name.words.contains(where: { Self.isTypo(q, of: $0) }) else { return nil }
            fuzzy = true
        }
        return fuzzy ? .fuzzy : .exact
    }

    public func matches(_ name: String) -> Bool { match(name) != nil }

    /// The items whose names match: the exact matches when there are any, otherwise the fuzzy ones.
    public func filter<T>(_ items: [T], name: (T) -> String) -> [T] {
        guard !isEmpty else { return items }
        var exact: [T] = [], fuzzy: [T] = []
        for item in items {
            switch match(name(item)) {
            case .exact?: exact.append(item)
            case .fuzzy?: fuzzy.append(item)
            case nil: break
            }
        }
        return exact.isEmpty ? fuzzy : exact
    }

    /// Polling changes transfer counters every second. Reuse matching positions only
    /// while the query and the ordered names in the current view are identical.
    /// Return the current items, never the previous tick's data.
    public struct Cache: Sendable {
        private var previous = SearchQuery("")
        private var names: [String] = []
        private var positions: [Int] = []

        public init() {}

        public mutating func filter<T>(_ items: [T], query: SearchQuery, name: (T) -> String) -> [T] {
            guard !query.isEmpty else {
                if !previous.isEmpty { self = Cache() }
                return items
            }
            if query != previous || items.count != names.count || items.indices.contains(where: { name(items[$0]) != names[$0] }) {
                previous = query
                names = items.map(name)
                positions = query.filter(Array(names.indices)) { names[$0] }
            }
            return positions.map { items[$0] }
        }
    }

    // MARK: Matching

    /// A typed word matches on its own, or joined with its neighbour ("spider man" → "Spiderman").
    private func covered(_ i: Int, in name: Name) -> Bool {
        let q = words[i]
        if name.contains(q) { return true }
        if i > 0, name.contains(words[i - 1] + q) { return true }
        if i + 1 < words.count, name.contains(q + words[i + 1]) { return true }
        return false
    }

    private struct Name {
        let words: [String]
        /// The name without separators, from the start of each word: finds typed words spanning several.
        let tails: [Substring]

        init(_ text: String) {
            words = SearchQuery.words(text)
            let compact = words.joined()
            var tails: [Substring] = []
            var offset = compact.startIndex
            for w in words {
                tails.append(compact[offset...])
                // Joining words can combine Unicode characters across the old separator.
                offset = compact.utf8.index(offset, offsetBy: w.utf8.count)
            }
            self.tails = tails
        }

        func contains(_ q: String) -> Bool {
            let infix = SearchQuery.allowsInfix(q)
            return words.contains { $0.hasPrefix(q) || (infix && $0.contains(q)) }
                || tails.contains { $0.hasPrefix(q) }
        }
    }

    /// Short words only match word starts, or "how" would find The Truman Show; with digits ("e03", "264")
    /// three characters are specific enough.
    static func allowsInfix(_ q: String) -> Bool {
        q.count >= 4 || (q.count >= 3 && q.contains(where: \.isNumber))
    }

    static func isTypo(_ q: String, of word: String) -> Bool {
        guard q.count >= 4, !q.contains(where: \.isNumber), !word.contains(where: \.isNumber) else { return false }
        let limit = q.count >= 7 ? 2 : 1
        guard word.count >= q.count - limit else { return false }
        let a = Array(q), b = Array(word)
        // Typos rarely hit the first letter; requiring it keeps "show" from finding "how". Swapping the first
        // two letters is still a typo.
        guard a[0] == b[0] || (b.count > 1 && a[0] == b[1] && a[1] == b[0]) else { return false }
        return prefixDistance(a, b, limit: limit) <= limit
    }

    /// Edit distance (with adjacent swaps) between `a` and the closest prefix of `b`, so a half-typed word
    /// with a typo still matches.
    static func prefixDistance(_ a: [Character], _ b: [Character], limit: Int) -> Int {
        let b = Array(b.prefix(a.count + limit))
        guard !a.isEmpty, !b.isEmpty else { return max(a.count, b.isEmpty ? a.count : 0) }
        var before = [Int](repeating: 0, count: b.count + 1)
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                var d = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { d = min(d, before[j - 2] + 1) }
                current[j] = d
            }
            (before, previous, current) = (previous, current, before)
        }
        return previous.min() ?? a.count
    }

    /// Lowercased, accent-free words; anything that isn't a letter or digit separates them.
    static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) })
            .map(String.init)
    }
}
