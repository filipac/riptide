import Foundation

/// A tracker's seeding requirement (hit-and-run rule): seed for a minimum time and/or up to a minimum ratio.
public struct SeedGoalRule: Codable, Hashable, Sendable, Identifiable {
    public enum Requirement: String, Codable, Sendable, CaseIterable {
        /// Time OR ratio.
        case either
        /// Time AND ratio.
        case both
    }

    public var id: UUID
    /// Tracker host; any of its mirrors matches.
    public var tracker: String
    public var minSeedingHours: Double?
    public var minRatio: Double?
    public var requirement: Requirement
    public var enabled: Bool

    public init(id: UUID = UUID(), tracker: String, minSeedingHours: Double? = 72, minRatio: Double? = nil,
                requirement: Requirement = .either, enabled: Bool = true) {
        self.id = id
        self.tracker = tracker
        self.minSeedingHours = minSeedingHours
        self.minRatio = minRatio
        self.requirement = requirement
        self.enabled = enabled
    }

    /// Enabled, for a tracker, with at least one requirement.
    public var isActive: Bool {
        enabled && !tracker.isEmpty && ((minSeedingHours ?? 0) > 0 || (minRatio ?? 0) > 0)
    }

    private enum CodingKeys: String, CodingKey { case id, tracker, minSeedingHours, minRatio, requirement, enabled }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        tracker = (try? c.decodeIfPresent(String.self, forKey: .tracker)) ?? ""
        minSeedingHours = try? c.decodeIfPresent(Double.self, forKey: .minSeedingHours)
        minRatio = try? c.decodeIfPresent(Double.self, forKey: .minRatio)
        requirement = (try? c.decodeIfPresent(Requirement.self, forKey: .requirement)) ?? .either
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
    }
}

/// How far a torrent is from its goal.
public struct SeedGoalProgress: Sendable, Hashable {
    public let seedingSeconds: Int64
    public let requiredSeconds: Int64?
    public let ratio: Double
    public let requiredRatio: Double?
    public let requirement: SeedGoalRule.Requirement

    public init(rule: SeedGoalRule, seedingSeconds: Int64, ratio: Double) {
        self.seedingSeconds = seedingSeconds
        requiredSeconds = rule.minSeedingHours.flatMap { $0 > 0 ? Int64(($0 * 3600).rounded()) : nil }
        self.ratio = ratio
        requiredRatio = rule.minRatio.flatMap { $0 > 0 ? $0 : nil }
        requirement = rule.requirement
    }

    public var timeMet: Bool { requiredSeconds.map { seedingSeconds >= $0 } ?? false }
    // The UI rounds ratios to 2 decimals; don't keep a torrent at "1.00 of 1.00" pending.
    public var ratioMet: Bool { requiredRatio.map { ratio >= $0 - 0.005 } ?? false }

    public var isMet: Bool {
        switch (requiredSeconds, requiredRatio) {
        case (nil, nil): true
        case (.some, nil): timeMet
        case (nil, .some): ratioMet
        case (.some, .some): requirement == .both ? timeMet && ratioMet : timeMet || ratioMet
        }
    }

    public var remainingSeconds: Int64? { requiredSeconds.map { max(0, $0 - seedingSeconds) } }
    public var remainingRatio: Double? { requiredRatio.map { ratio.isFinite ? max(0, $0 - ratio) : 0 } }

    /// "41 h of 72 h or ratio 0.40 of 1.00".
    public var summary: String {
        var parts: [String] = []
        if let req = requiredSeconds { parts.append("\(Self.hours(seedingSeconds)) of \(Self.hours(req))") }
        if let req = requiredRatio { parts.append("ratio \(Self.ratio(ratio)) of \(Self.ratio(req))") }
        return parts.joined(separator: requirement == .both ? " and " : " or ")
    }

    /// What's left: "31 h to go", "ratio 0.60 to go", "31 h or ratio 0.60 to go"; "" when met.
    public var remainingSummary: String {
        guard !isMet else { return "" }
        var parts: [String] = []
        if let s = remainingSeconds, !(requirement == .both && timeMet) { parts.append(Self.hours(s, roundUp: true)) }
        if let r = remainingRatio, !(requirement == .both && ratioMet) { parts.append("ratio \(Self.ratio(r))") }
        return parts.joined(separator: requirement == .both ? " and " : " or ") + " to go"
    }

    /// Whole hours from 10 h up, tenths below ("0.5 h", "41 h").
    static func hours(_ seconds: Int64, roundUp: Bool = false) -> String {
        let s = max(0, seconds)
        func div(_ a: Int64, _ b: Int64) -> Int64 { roundUp ? (a + b - 1) / b : a / b }
        if s >= 36_000 { return "\(div(s, 3600)) h" }
        let tenths = div(s * 10, 3600)
        return tenths % 10 == 0 ? "\(tenths / 10) h" : "\(tenths / 10).\(tenths % 10) h"
    }

    static func ratio(_ r: Double) -> String { r.isFinite ? String(format: "%.2f", r) : "∞" }
}

public enum SeedGoalEvaluator {
    /// The goal that decides for a torrent under `rules` (all rules matching its trackers): the first unmet one,
    /// else the first. nil when no rule applies.
    public static func evaluate(_ rules: [SeedGoalRule], seedingSeconds: Int64,
                                ratio: Double) -> (rule: SeedGoalRule, progress: SeedGoalProgress)? {
        let goals = rules.filter(\.isActive).map { ($0, SeedGoalProgress(rule: $0, seedingSeconds: seedingSeconds, ratio: ratio)) }
        return goals.first { !$0.1.isMet } ?? goals.first
    }
}
