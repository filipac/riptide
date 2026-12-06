import Foundation

public enum NotificationCategory: String, Codable, CaseIterable, Sendable {
    case downloadFinished, trackerRejected, portUnreachable, watchFolder, other

    public var label: String {
        switch self {
        case .downloadFinished: "Download finished"
        case .trackerRejected: "A tracker rejects a torrent"
        case .portUnreachable: "Incoming port unreachable or taken by another app"
        case .watchFolder: "Watch folder adds and failures"
        case .other: "Other (RSS and other features)"
        }
    }
}

/// What the Notifications feature persists (notifications.json).
public struct NotificationState: Codable, Equatable, Sendable {
    public var enabled = true
    /// Categories switched off (stored this way so new categories start on).
    public var disabled: Set<NotificationCategory> = []
    /// Torrent id → tracker reasons already notified (each is notified once per torrent).
    public var notifiedRejections: [String: [String]] = [:]

    public init() {}

    public func allows(_ category: NotificationCategory) -> Bool { enabled && !disabled.contains(category) }

    private enum CodingKeys: String, CodingKey { case enabled, disabled, notifiedRejections }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        // Unknown category names (from a newer version) are dropped instead of failing the whole file.
        let raw = (try? c.decodeIfPresent([String].self, forKey: .disabled)) ?? []
        disabled = Set(raw.compactMap(NotificationCategory.init(rawValue:)))
        notifiedRejections = (try? c.decodeIfPresent([String: [String]].self, forKey: .notifiedRejections)) ?? [:]
    }

    /// Records a tracker rejection; true when this torrent hasn't been notified for this reason before.
    public mutating func firstRejection(of torrentID: String, reason: String) -> Bool {
        guard !(notifiedRejections[torrentID] ?? []).contains(reason) else { return false }
        notifiedRejections[torrentID, default: []].append(reason)
        return true
    }
}

/// Telling a tracker refusing a torrent ("Unregistered torrent", "unknown passkey") apart from network
/// trouble (timeouts, refused connections, DNS, HTTP 5xx), which says nothing about the torrent.
public enum TrackerRejection {
    private static let transient = [
        "unreachable", "timed out", "timeout", "connection refused", "connection reset", "connection aborted",
        "no route to host", "host not found", "name or service", "nodename nor servname", "temporary failure",
        "network is down", "operation canceled", "operation cancelled", "operation aborted", "broken pipe",
        "end of file", "ssl", "certificate", "handshake", "service unavailable", "bad gateway",
        "gateway timeout", "internal server error", "too many requests", "address family", "can't assign",
        "cannot assign", "socket is not connected", "permission denied",
    ]

    public static func isRejection(_ message: String) -> Bool {
        let m = message.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return !m.isEmpty && !transient.contains { m.contains($0) }
    }

    public struct Item: Sendable, Equatable {
        public var torrentID: String
        public var name: String
        public var host: String
        public var reason: String

        public init(torrentID: String, name: String, host: String, reason: String) {
            self.torrentID = torrentID
            self.name = name
            self.host = host
            self.reason = reason
        }
    }

    public struct Summary: Sendable, Equatable {
        public var title: String
        public var body: String
        /// Set when the notification is about one torrent (clicking it selects the torrent).
        public var torrentID: String?
    }

    /// One notification per reason for a batch of new rejections, so a tracker turning away many
    /// torrents at once produces one notification instead of dozens.
    public static func summarize(_ items: [Item]) -> [Summary] {
        var order: [String] = []
        var byReason: [String: [Item]] = [:]
        for item in items {
            if byReason[item.reason] == nil { order.append(item.reason) }
            byReason[item.reason, default: []].append(item)
        }
        return order.map { reason in
            let group = byReason[reason]!
            let hosts = Array(Set(group.map(\.host))).sorted().joined(separator: ", ")
            if group.count == 1, let one = group.first {
                return Summary(title: "Tracker rejected \(one.name)", body: "\(one.host): \(reason)", torrentID: one.torrentID)
            }
            let names = group.prefix(3).map(\.name).joined(separator: ", ")
            let more = group.count > 3 ? " and \(group.count - 3) more" : ""
            return Summary(title: "Tracker rejected \(group.count) torrents",
                           body: "\(hosts): \(reason) — \(names)\(more)", torrentID: nil)
        }
    }
}
