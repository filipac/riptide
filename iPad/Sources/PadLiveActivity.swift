import ActivityKit
import Foundation
import TorrentKit
import UIKit

/// Riptide's own Live Activity on the Lock Screen: name, progress, speeds, peers and a live countdown while
/// downloads run without the background task (setting off, or iPadOS declined / ended it); while that task runs
/// iPadOS shows its own card, so this one steps aside. Started while the app is open (ActivityKit only allows that from the foreground), updated
/// every few seconds for as long as the app runs (in the background thanks to the continued processing task),
/// and ended with a "Downloaded" state when everything is done. If iPadOS suspends the app the last state
/// goes stale after a minute and says so.
@MainActor
final class LiveDownloadActivity {
    static let enabledKey = "liveActivity"
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    private var activity: Activity<DownloadActivityAttributes>?
    private var tracked: Set<String> = []
    private var last: DownloadActivityAttributes.ContentState?
    private var lastUpdate = Date.distantPast
    private var lastFailure: String?

    /// At launch: activities left by a previous run (the app was killed) show old numbers; end them.
    func cleanUpLeftovers() {
        for leftover in Activity<DownloadActivityAttributes>.activities { Self.end(leftover, nil, .immediate) }
    }

    func tick(model: PadModel) {
        let active = DownloadContinuation.downloading(model)
        if active.isEmpty {
            if activity != nil { finish(model: model) }
            return
        }
        // iPadOS shows its own Lock Screen card for the background task (it can't be hidden); one card is enough.
        if model.continuation.isActive {
            if let activity {
                Self.end(activity, nil, .immediate)
                self.activity = nil
                tracked = []
                last = nil
                PadLog.write("live activity: ended (the background task shows progress)")
            }
            return
        }
        tracked.formUnion(active.map(\.id))
        let shown = model.torrents.filter { tracked.contains($0.id) }
        let state = Self.state(active: active, shown: shown)
        guard let activity else {
            start(state)
            return
        }
        // Every 5 s, or at once when the set of downloads changes.
        let changed = state.count != last?.count || state.title != last?.title
        guard changed || Date().timeIntervalSince(lastUpdate) >= 5, state != last else { return }
        last = state
        lastUpdate = Date()
        nonisolated(unsafe) let a = activity  // ActivityKit's Activity isn't Sendable; only used from here
        let content = Self.content(state)
        Task { await a.update(content) }
    }

    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        if !on, let activity {
            Self.end(activity, nil, .immediate)
            self.activity = nil
            tracked = []
        }
    }

    private func start(_ state: DownloadActivityAttributes.ContentState) {
        guard Self.enabled, UIApplication.shared.applicationState == .active else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            noteFailure("Live Activities are turned off for Riptide (Settings ▸ Riptide)")
            return
        }
        do {
            activity = try Activity.request(attributes: DownloadActivityAttributes(), content: Self.content(state), pushType: nil)
            last = state
            lastUpdate = Date()
            lastFailure = nil
            PadLog.write("live activity: started (\(state.count) downloading)")
        } catch {
            noteFailure("couldn't start: \(error.localizedDescription)")
        }
    }

    /// Everything we showed is done (or paused / removed): end with the outcome.
    private func finish(model: PadModel) {
        guard let activity else { return }
        let shown = model.torrents.filter { tracked.contains($0.id) }
        let completed = !shown.isEmpty && shown.allSatisfy { $0.remaining == 0 && $0.hasMetadata }
        self.activity = nil
        tracked = []
        last = nil
        if completed {
            var state = Self.state(active: shown, shown: shown)
            state.finished = true
            state.done = state.total
            state.downRate = 0
            state.upRate = 0
            state.finishes = nil
            PadLog.write("live activity: finished")
            Self.end(activity, ActivityContent(state: state, staleDate: nil), .after(.now + 15 * 60))
        } else {
            PadLog.write("live activity: ended (nothing downloading)")
            Self.end(activity, nil, .immediate)
        }
    }

    private static func end(_ activity: Activity<DownloadActivityAttributes>,
                            _ content: ActivityContent<DownloadActivityAttributes.ContentState>?,
                            _ policy: ActivityUIDismissalPolicy) {
        nonisolated(unsafe) let a = activity
        Task { await a.end(content, dismissalPolicy: policy) }
    }

    private func noteFailure(_ message: String) {
        guard message != lastFailure else { return }
        lastFailure = message
        PadLog.write("live activity: \(message)")
    }

    private static func content(_ state: DownloadActivityAttributes.ContentState) -> ActivityContent<DownloadActivityAttributes.ContentState> {
        // Updates come every few seconds while the app runs; without one for a minute it was suspended.
        ActivityContent(state: state, staleDate: .now + 60, relevanceScore: 100)
    }

    private static func state(active: [TorrentStatus], shown: [TorrentStatus]) -> DownloadActivityAttributes.ContentState {
        let total = shown.reduce(Int64(0)) { $0 + $1.totalWanted }
        let done = shown.reduce(Int64(0)) { $0 + $1.totalWantedDone }
        let down = shown.reduce(0) { $0 + $1.downloadRate }
        let remaining = max(0, total - done)
        let seconds = down > 0 && remaining > 0 ? Double(remaining) / Double(down) : nil
        return .init(title: active.count == 1 ? active[0].name : "\(active.count) torrents",
                     count: active.count, done: done, total: total, downRate: down,
                     upRate: shown.reduce(0) { $0 + $1.uploadRate }, peers: shown.reduce(0) { $0 + $1.connectedPeers },
                     // Rounded to 10 s so the countdown doesn't jump on every small speed change.
                     finishes: seconds.flatMap { $0 < 7 * 86400 ? Date(timeIntervalSinceNow: ($0 / 10).rounded() * 10) : nil },
                     finished: false)
    }
}
