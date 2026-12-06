import Foundation
import TorrentKit

/// Extra riptide:// commands for automation (Shortcuts "Open URL", scripts). STUB — owned by the Shortcuts agent.
/// Return true when the URL was handled.
@MainActor
enum URLCommands {
    static func handle(_ url: URL, model: AppModel) -> Bool { false }
}
