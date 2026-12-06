import BackgroundTasks
import Foundation
import TorrentKit

/// Keeps downloads going after Riptide leaves the screen, with iPadOS 26's continued processing tasks: requested
/// when the user starts downloads (it must be requested from the foreground), shown by the system with the progress
/// Riptide reports, and finished when nothing is downloading any more. iPadOS may still end it early (or the user
/// can stop it from the progress UI); then the app is suspended as before.
@MainActor
final class DownloadContinuation {
    /// Wildcard identifier (Info.plist BGTaskSchedulerPermittedIdentifiers); each request adds a unique suffix.
    static let identifierPrefix = "app.riptide.RiptidePad.downloads"
    static let enabledKey = "backgroundDownloads"
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    private var registered = false
    private var pending = false
    private var task: BGContinuedProcessingTask?
    private weak var model: PadModel?

    var isRunning: Bool { task != nil }

    func register(model: PadModel) {
        self.model = model
        guard !registered else { return }
        registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.identifierPrefix + ".*", using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGContinuedProcessingTask else { task.setTaskCompleted(success: false); return }
                PadModel.shared.continuation.run(task)
            }
        }
    }

    /// After a user action that starts or resumes downloads.
    func beginIfNeeded() {
        guard Self.enabled, registered, task == nil, !pending, let model, !downloading(model).isEmpty else { return }
        let request = BGContinuedProcessingTaskRequest(identifier: Self.identifierPrefix + "." + UUID().uuidString,
                                                       title: "Riptide", subtitle: summary(model))
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
            pending = true
        } catch {
            // Not allowed right now (e.g. not in the foreground): downloads simply run while the app is open.
        }
    }

    private func run(_ task: BGContinuedProcessingTask) {
        pending = false
        self.task = task
        task.expirationHandler = {
            Task { @MainActor in PadModel.shared.continuation.end(success: false) }
        }
        tick()
    }

    /// Every polling tick: report progress (stalled tasks get expired) or finish when nothing downloads.
    func tick() {
        guard let task, let model else { return }
        let active = downloading(model)
        guard !active.isEmpty else {
            end(success: true)
            return
        }
        let wanted = active.reduce(Int64(0)) { $0 + max(1, $1.totalWanted) }
        let done = active.reduce(Int64(0)) { $0 + $1.totalWantedDone }
        task.progress.totalUnitCount = wanted
        task.progress.completedUnitCount = min(done, wanted)
        task.updateTitle(active.count == 1 ? active[0].name : "Downloading \(active.count) torrents", subtitle: summary(model))
    }

    private func end(success: Bool) {
        if !success { model?.enteredBackground() }  // save resume data before iPadOS suspends the app
        task?.setTaskCompleted(success: success)
        task = nil
    }

    private func downloading(_ model: PadModel) -> [TorrentStatus] {
        model.torrents.filter { !$0.isPaused && $0.remaining > 0 && ($0.activity == .downloading || $0.activity == .downloadingMetadata) }
    }

    private func summary(_ model: PadModel) -> String {
        let active = downloading(model)
        let wanted = active.reduce(Int64(0)) { $0 + $1.totalWanted }
        let done = active.reduce(Int64(0)) { $0 + $1.totalWantedDone }
        let fraction = wanted > 0 ? Double(done) / Double(wanted) : 0
        return "\(Fmt.percent(fraction)) · ↓ \(Fmt.speedAlways(model.totalDownloadRate))"
    }
}
