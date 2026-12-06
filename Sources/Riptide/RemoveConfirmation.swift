import AppKit
import TorrentKit

/// "Remove torrents?" with an "Also delete the downloaded data" checkbox (NSAlert's checkbox row, as Finder
/// uses for its own questions), so the toolbar's Remove can delete data too, not only the context menu.
@MainActor
enum RemoveConfirmation {
    static func present(ids: Set<String>, deleteData: Bool, model: AppModel) {
        guard !ids.isEmpty else { return }
        let names = ids.compactMap { model.status($0)?.name }.sorted()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = ids.count == 1 ? "Remove “\(names.first ?? "this torrent")”?" : "Remove \(ids.count) torrents?"
        alert.informativeText = "Downloaded files stay where they are, unless you also delete them below "
            + "(they're deleted permanently, not moved to the Trash)."
        let remove = alert.addButton(withTitle: "Remove")
        remove.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        let checkbox = alert.suppressionButton
        checkbox?.title = ids.count == 1 ? "Also delete the downloaded data" : "Also delete the downloaded data of all \(ids.count)"
        checkbox?.state = deleteData ? .on : .off
        let finish: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn else { return }
            model.remove(ids, deleteData: checkbox?.state == .on)
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            alert.beginSheetModal(for: window) { response in MainActor.assumeIsolated { finish(response) } }
        } else {
            finish(alert.runModal())
        }
    }
}
