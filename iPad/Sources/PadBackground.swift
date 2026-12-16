import BackgroundTasks
import Foundation
import TorrentKit

/// Keeps downloads going after Riptide leaves the screen, with iPadOS 26's continued processing tasks: requested
/// when the user starts downloads and as the app leaves the screen (requests are only accepted from the
/// foreground), shown by the system with the progress Riptide reports, and finished when nothing is downloading
/// any more. iPadOS may still end it early (or the user can stop it); then the app is suspended as before.
@MainActor
final class DownloadContinuation {
    /// Info.plist BGTaskSchedulerPermittedIdentifiers holds `<prefix>.*`; every request registers and submits its
    /// own full identifier (registering the wildcard itself is refused).
    static let identifierPrefix = "app.riptide.RiptidePad.downloads"
    static let enabledKey = "backgroundDownloads"
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    private var pendingID: String?
    private var pendingSince = Date.distantPast
    private var task: BGContinuedProcessingTask?
    private weak var model: PadModel?

    var isRunning: Bool { task != nil }
    /// Running or requested: iPadOS shows (or is about to show) its own progress card.
    var isActive: Bool { task != nil || pendingID != nil }

    func attach(model: PadModel) { self.model = model }

    /// After a user action that starts or resumes downloads, and when the app is about to leave the screen.
    func beginIfNeeded(_ reason: String) {
        guard Self.enabled, task == nil, pendingID == nil, let model else { return }
        let active = Self.downloading(model)
        guard !active.isEmpty else { return }
        let id = Self.identifierPrefix + "." + UUID().uuidString
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGContinuedProcessingTask else { task.setTaskCompleted(success: false); return }
                PadModel.shared.continuation.run(task)
            }
        }
        guard registered else {
            PadLog.write("background: register refused for \(id)")
            return
        }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: Self.title(active), subtitle: Self.summary(model))
        // Default strategy (queue): if it can't start right now it starts as soon as the system allows.
        do {
            try BGTaskScheduler.shared.submit(request)
            pendingID = id
            pendingSince = Date()
            PadLog.write("background: requested (\(reason)), \(active.count) downloading")
        } catch {
            PadLog.write("background: request failed (\(reason)): \(error.localizedDescription) [\((error as NSError).domain) \((error as NSError).code)]")
        }
    }

    private func run(_ task: BGContinuedProcessingTask) {
        pendingID = nil
        self.task = task
        PadLog.write("background: running \(task.identifier)")
        task.expirationHandler = {
            Task { @MainActor in PadModel.shared.continuation.end(success: false, why: "expired or stopped") }
        }
        tick()
    }

    /// Every polling tick: report progress (stalled tasks get expired) or finish when nothing downloads.
    func tick() {
        // A queued request that never started: withdraw it so Riptide's own Lock Screen card can take over.
        if task == nil, let id = pendingID, Date().timeIntervalSince(pendingSince) > 30 {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
            pendingID = nil
            PadLog.write("background: request didn't start within 30 s, withdrawn")
        }
        guard let task, let model else { return }
        let active = Self.downloading(model)
        guard !active.isEmpty else {
            end(success: true, why: "nothing left to download")
            return
        }
        let wanted = active.reduce(Int64(0)) { $0 + max(1, $1.totalWanted) }
        let done = active.reduce(Int64(0)) { $0 + $1.totalWantedDone }
        task.progress.totalUnitCount = wanted
        task.progress.completedUnitCount = min(done, wanted)
        task.updateTitle(Self.title(active), subtitle: Self.summary(model))
    }

    private func end(success: Bool, why: String) {
        guard let task else { return }
        PadLog.write("background: ended (\(why))")
        // Even a successful completion can be the last tick before suspension.
        model?.enteredBackground()
        task.setTaskCompleted(success: success)
        self.task = nil
    }

    /// Unfinished torrents that are running (downloading, fetching metadata, checking or waiting for peers).
    static func downloading(_ model: PadModel) -> [TorrentStatus] {
        model.torrents.filter { !$0.isPaused && $0.activity != .seeding && $0.activity != .error && ($0.remaining > 0 || !$0.hasMetadata) }
    }

    static func title(_ active: [TorrentStatus]) -> String {
        active.count == 1 ? active[0].name : "Downloading \(active.count) torrents"
    }

    /// "3.6 % · 738 MB of 21.7 GB · ↓ 34.9 MB/s · 10m 9s left" (the system card has room for one line).
    private static func summary(_ model: PadModel) -> String {
        let active = downloading(model)
        let wanted = active.reduce(Int64(0)) { $0 + $1.totalWanted }
        let done = active.reduce(Int64(0)) { $0 + $1.totalWantedDone }
        let rate = active.reduce(0) { $0 + $1.downloadRate }
        let fraction = wanted > 0 ? Double(done) / Double(wanted) : 0
        var parts = [Fmt.percent(fraction)]
        if wanted > 0 { parts.append("\(Fmt.bytes(done)) of \(Fmt.bytes(wanted))") }
        parts.append("↓ \(Fmt.speedAlways(rate))")
        if rate > 0, wanted > done { parts.append("\(Fmt.eta(Int((wanted - done) / Int64(rate)))) left") }
        return parts.joined(separator: " · ")
    }
}
