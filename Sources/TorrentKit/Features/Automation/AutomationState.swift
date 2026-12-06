import Foundation

/// Everything the Automation feature persists (automation.json).
public struct AutomationState: Codable, Equatable, Sendable {
    public var watchFolders: [WatchFolder] = []
    /// Ordered: the first matching rule wins.
    public var rules: [GroupRule] = []
    /// Group id (uuidString) → folder a finished download of that group moves to.
    public var moveOnComplete: [String: String] = [:]
    public var schedule = SpeedSchedule()
    /// When the schedule last set the alternative speed (boundaries up to then are applied).
    public var scheduleAppliedAt: Date?
    /// Watch folder id (uuidString) → files already handled that are still in the folder.
    public var watchHandled: [String: Set<WatchFileSignature>] = [:]

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case watchFolders, rules, moveOnComplete, schedule, scheduleAppliedAt, watchHandled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        watchFolders = (try? c.decodeIfPresent([WatchFolder].self, forKey: .watchFolders)) ?? []
        rules = (try? c.decodeIfPresent([GroupRule].self, forKey: .rules)) ?? []
        moveOnComplete = (try? c.decodeIfPresent([String: String].self, forKey: .moveOnComplete)) ?? [:]
        schedule = (try? c.decodeIfPresent(SpeedSchedule.self, forKey: .schedule)) ?? SpeedSchedule()
        scheduleAppliedAt = try? c.decodeIfPresent(Date.self, forKey: .scheduleAppliedAt)
        watchHandled = (try? c.decodeIfPresent([String: Set<WatchFileSignature>].self, forKey: .watchHandled)) ?? [:]
    }

    /// Where a finished torrent of `group` should move; nil when the group has no destination or the
    /// data is already there.
    public func moveDestination(group: UUID?, savePath: String) -> String? {
        guard let group, let dest = moveOnComplete[group.uuidString], !dest.isEmpty else { return nil }
        let standard = { (p: String) in URL(fileURLWithPath: (p as NSString).expandingTildeInPath).standardizedFileURL.path }
        return standard(dest) == standard(savePath) ? nil : standard(dest)
    }
}

/// libtorrent reports "finished" for every complete torrent as it loads and after rechecks; a real
/// completion is a torrent that was downloading at the previous poll (same rule AppModel logs by).
public struct CompletionTracker: Sendable {
    private var lastActivity: [String: TorrentActivity] = [:]

    public init() {}

    /// Call once per poll, after handling that poll's events.
    public mutating func update(_ torrents: [TorrentStatus]) {
        lastActivity = Dictionary(torrents.map { ($0.id, $0.activity) }, uniquingKeysWith: { a, _ in a })
    }

    public func isRealCompletion(_ id: String) -> Bool { lastActivity[id] == .downloading }
}
