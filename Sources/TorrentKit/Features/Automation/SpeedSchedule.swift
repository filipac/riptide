import Foundation

/// Weekly alternative-speed window (like Transmission's scheduler): on the selected days from `start`
/// to `end`. A window whose end is earlier than its start runs overnight into the next day; equal
/// start and end means the whole day.
public struct SpeedSchedule: Codable, Equatable, Sendable {
    public var enabled: Bool
    /// Calendar weekdays the window starts on (1 = Sunday … 7 = Saturday, like `Calendar`).
    public var days: Set<Int>
    /// Minutes after midnight, 0..<1440.
    public var start: Int
    public var end: Int

    public init(enabled: Bool = false, days: Set<Int> = Set(1...7), start: Int = 9 * 60, end: Int = 17 * 60) {
        self.enabled = enabled
        self.days = days.filter { (1...7).contains($0) }
        self.start = Self.clamp(start)
        self.end = Self.clamp(end)
    }

    private enum CodingKeys: String, CodingKey { case enabled, days, start, end }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SpeedSchedule()
        self.init(enabled: (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? d.enabled,
                  days: (try? c.decodeIfPresent(Set<Int>.self, forKey: .days)) ?? d.days,
                  start: (try? c.decodeIfPresent(Int.self, forKey: .start)) ?? d.start,
                  end: (try? c.decodeIfPresent(Int.self, forKey: .end)) ?? d.end)
    }

    private static func clamp(_ minute: Int) -> Int { min(max(minute, 0), 24 * 60 - 1) }

    /// Whether `date` falls inside a window (start inclusive, end exclusive).
    public func isActive(at date: Date, calendar: Calendar = .current) -> Bool {
        let c = calendar.dateComponents([.weekday, .hour, .minute], from: date)
        guard let weekday = c.weekday, let hour = c.hour, let minute = c.minute else { return false }
        let now = hour * 60 + minute
        let yesterday = weekday == 1 ? 7 : weekday - 1
        if start == end { return days.contains(weekday) }
        if start < end { return days.contains(weekday) && now >= start && now < end }
        return (days.contains(weekday) && now >= start) || (days.contains(yesterday) && now < end)
    }

    /// The next moment after `date` at which `isActive` flips; nil when it never does (no days, or
    /// every day all day).
    public func nextChange(after date: Date, calendar: Calendar = .current) -> Date? {
        let current = isActive(at: date, calendar: calendar)
        let today = calendar.startOfDay(for: date)
        // The state can only flip at a window's start or end, or at midnight (all-day windows).
        var candidates: [Date] = []
        for offset in 0...8 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: today) else { continue }
            for minute in Set([start, end, 0]) {
                if let d = calendar.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: day), d > date {
                    candidates.append(d)
                }
            }
        }
        return candidates.sorted().first { isActive(at: $0, calendar: calendar) != current }
    }

    /// The state the schedule wants now if a boundary passed since it last applied (`lastApplied`, nil =
    /// never). nil = leave the setting alone, so a manual toggle holds until the next boundary.
    public func pendingChange(lastApplied: Date?, now: Date, calendar: Calendar = .current) -> Bool? {
        guard enabled else { return nil }
        if let lastApplied, lastApplied <= now {
            guard let next = nextChange(after: lastApplied, calendar: calendar), next <= now else { return nil }
        }
        return isActive(at: now, calendar: calendar)
    }
}
