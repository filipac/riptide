import AppKit
import SwiftUI
import TorrentKit
import UniformTypeIdentifiers

/// Copy magnet links, export .torrent files, create torrents (Create Torrent window).
@MainActor
@Observable
final class CreatorTools: AppFeature {
    /// State of the Create Torrent window, kept here so a running job survives closing the window.
    let form = CreateTorrentModel()

    func start(model: AppModel) { form.load(stateDirectory: model.stateDirectory) }

    /// Context menu: Copy Magnet Link(s). One link per line, in name order.
    func copyMagnets(_ ids: Set<String>, model: AppModel) {
        guard let session = model.session else { return }
        let torrents = Self.byName(ids, model: model)
        let links = torrents.compactMap { t in session.magnetURI(t.id).flatMap { $0.isEmpty ? nil : $0 } }
        guard !links.isEmpty else {
            model.errorMessage = "Couldn't make a magnet link for the selected torrent\(ids.count == 1 ? "" : "s")."
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(links.joined(separator: "\n"), forType: .string)
        // Never the links themselves: a private torrent's link carries the passkey.
        let missing = torrents.count - links.count
        model.log(torrents.count == 1 ? "Copied the magnet link of \(torrents[0].name)"
                  : "Copied \(links.count) magnet links" + (missing > 0 ? " (\(missing) unavailable)" : ""))
    }

    /// Context menu: Export .torrent…. One torrent → Save panel; several → a folder, one file each.
    func export(_ ids: Set<String>, model: AppModel) {
        guard let session = model.session else { return }
        let torrents = Self.byName(ids, model: model)
        let ready = torrents.filter(\.hasMetadata)
        let waiting = torrents.filter { !$0.hasMetadata }.map(\.name)
        guard !ready.isEmpty else {
            model.errorMessage = waiting.count == 1
                ? "“\(waiting[0])” can't be exported yet: its metadata is still being downloaded."
                : "None of the selected torrents can be exported yet: their metadata is still being downloaded."
            return
        }
        let targets: [(id: String, name: String, url: URL)]
        if ready.count == 1 {
            let panel = NSSavePanel()
            panel.title = "Export Torrent File"
            panel.nameFieldStringValue = TorrentFileNaming.fileName(for: ready[0].name)
            panel.allowedContentTypes = [Self.torrentType]
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return }
            targets = [(ready[0].id, ready[0].name, url)]
        } else {
            let panel = NSOpenPanel()
            panel.title = "Export \(ready.count) Torrent Files"
            panel.prompt = "Export"
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let folder = panel.url else { return }
            let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            let names = TorrentFileNaming.uniqueFileNames(for: ready.map(\.name), existing: existing)
            targets = zip(ready, names).map { ($0.id, $0.name, folder.appendingPathComponent($1, isDirectory: false)) }
        }
        Task {
            let failures = await Task.detached {
                targets.compactMap { t -> String? in
                    do {
                        try session.saveTorrentFile(t.id, to: t.url)
                        return nil
                    } catch {
                        return "\(t.name): \(error.localizedDescription)"
                    }
                }
            }.value
            let written = targets.count - failures.count
            if written == 1, targets.count == 1 {
                model.log("Exported \(targets[0].url.lastPathComponent) to \(targets[0].url.deletingLastPathComponent().path)")
            } else if written > 0 {
                model.log("Exported \(written) .torrent files to \(targets[0].url.deletingLastPathComponent().path)")
            }
            var problems: [String] = []
            if !failures.isEmpty { problems.append("Couldn't export:\n" + failures.joined(separator: "\n")) }
            if !waiting.isEmpty {
                problems.append("Skipped \(waiting.count) without metadata yet (still being downloaded):\n"
                                + waiting.joined(separator: "\n"))
            }
            if !problems.isEmpty {
                model.log("Export: \(failures.count) failed, \(waiting.count) skipped without metadata")
                model.errorMessage = problems.joined(separator: "\n\n")
            }
        }
    }

    static let torrentType = UTType(filenameExtension: "torrent") ?? .data

    private static func byName(_ ids: Set<String>, model: AppModel) -> [TorrentStatus] {
        ids.compactMap { model.status($0) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
