import AppKit
import Foundation
import TorrentKit

/// riptide:// commands for automation (Shortcuts "Open URL" / "Open X-Callback URL", scripts, launchers).
/// Parsing lives in TorrentKit (`URLCommandParser`); this runs them through `ShortcutActions`.
///
///     riptide://pause-all[?group=<name>]          riptide://resume-all[?group=<name>]
///     riptide://pause?hash=<id>[,<id>…]           riptide://resume?hash=<id>[,<id>…][&force=1]
///     riptide://turtle?on=1|0|toggle              riptide://prioritize-downloads?on=1|0|toggle
///     riptide://add?url=<magnet or http(s) .torrent URL>[&group=<name>][&paused=1|0]
///     riptide://open   riptide://stats   riptide://speeds
///
/// Every command also accepts the x-callback-url form (`riptide://x-callback-url/<command>`) and
/// `x-success` / `x-error` targets; results (rates, added torrent id, new state) go to x-success as parameters.
@MainActor
enum URLCommands {
    /// Returns true when the URL was one of these commands (valid or not).
    static func handle(_ url: URL, model: AppModel) -> Bool {
        guard let parsed = URLCommandParser.parse(url) else { return false }
        switch parsed.result {
        case .failure(let error):
            model.log("URL command \(parsed.name) rejected: \(error.message)")
            report(.failure(error), to: parsed.callback)
        case .success(let command):
            Task { @MainActor in
                do {
                    let results = try await run(command, model: model)
                    report(.success(results), to: parsed.callback)
                } catch {
                    model.log("URL command \(parsed.name) failed: \(error.localizedDescription)")
                    report(.failure(error), to: parsed.callback)
                }
            }
        }
        return true
    }

    /// Runs one command; returns the parameters for an x-success callback.
    static func run(_ command: URLCommand, model: AppModel) async throws -> [(String, String)] {
        switch command {
        case .pauseAll(let group):
            return [("count", String(try await ShortcutActions.pauseAll(group: group, model: model, via: .url)))]
        case .resumeAll(let group):
            return [("count", String(try await ShortcutActions.resumeAll(group: group, model: model, via: .url)))]
        case .pause(let ids):
            return [("count", String(try await ShortcutActions.pause(ids: ids, model: model, via: .url)))]
        case .resume(let ids, let force):
            return [("count", String(try await ShortcutActions.resume(ids: ids, force: force, model: model, via: .url)))]
        case .speedLimit(let action):
            return [("on", ShortcutActions.setSpeedLimit(action, model: model, via: .url) ? "1" : "0")]
        case .prioritizeDownloads(let action):
            return [("on", ShortcutActions.setPrioritizeDownloads(action, model: model, via: .url) ? "1" : "0")]
        case .add(let add):
            let added = try await ShortcutActions.add(add, model: model, via: .url)
            return [("id", added.id), ("name", added.name), ("duplicate", added.duplicate ? "1" : "0")]
        case .open:
            ShortcutActions.openMainWindow(model: model, via: .url)
            return []
        case .stats:
            ShortcutActions.openStats(model: model, via: .url)
            return []
        case .speeds:
            let speeds = await ShortcutActions.speeds(model: model)
            model.log("URL command: speeds \(speeds.summary)")
            return speeds.callbackItems
        }
    }

    private static func report(_ outcome: Result<[(String, String)], any Error>, to callback: XCallback) {
        let target: URL? = switch outcome {
        case .success(let results): callback.successURL(results)
        case .failure(let error): callback.errorURL(message: error.localizedDescription)
        }
        if let target { NSWorkspace.shared.open(target) }
    }
}
