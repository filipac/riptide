import AppKit
import SwiftUI
import TorrentKit

/// Both on-screen views and temporary accessibility cells read the same formatted values.
struct TorrentColumn {
    let key: SortKey
    let title: String
    let minimum: CGFloat
    let width: CGFloat

    init(_ key: SortKey, _ title: String, _ minimum: CGFloat, _ width: CGFloat) {
        self.key = key
        self.title = title
        self.minimum = minimum
        self.width = width
    }

    static let all: [Self] = [
        .init(.name, "Name", 180, 340), .init(.size, "Size", 60, 80),
        .init(.progress, "Progress", 110, 150), .init(.status, "Status", 80, 110),
        .init(.download, "Down", 60, 80), .init(.upload, "Up", 60, 80),
        .init(.eta, "ETA", 50, 70), .init(.ratio, "Ratio", 40, 55), .init(.uploaded, "Uploaded", 60, 80),
        .init(.sessionDownloaded, "Session Download", 60, 90), .init(.sessionUploaded, "Session Upload", 60, 90),
        .init(.seeds, "Seeds", 55, 85), .init(.peers, "Peers", 55, 85), .init(.group, "Group", 50, 90),
        .init(.queue, "#", 24, 32), .init(.added, "Added", 70, 90), .init(.completed, "Completed", 80, 120)
    ]

    var id: String {
        switch key {
        case .download: "down"
        case .upload: "up"
        default: key.rawValue
        }
    }

    static func named(_ id: String) -> Self? { all.first { $0.id == id } }

    @MainActor func configure(_ label: NSTextField, with row: TorrentRow) {
        let value = text(row)
        if label.stringValue != value { label.stringValue = value }
        let tip = help(row)
        if label.toolTip != tip { label.toolTip = tip }
    }

    func text(_ row: TorrentRow) -> String {
        switch key {
        case .name: row.name
        case .size: Fmt.bytes(row.size)
        case .progress: Fmt.percent(row.progress)
        case .status: row.statusText
        case .download: Fmt.speed(row.downloadRate)
        case .upload: Fmt.speed(row.uploadRate)
        case .eta: Fmt.eta(row.eta)
        case .ratio: Fmt.ratio(row.ratio)
        case .uploaded: Fmt.bytes(row.uploaded)
        case .sessionDownloaded: row.sessionDownloaded > 0 ? Fmt.bytes(row.sessionDownloaded) : ""
        case .sessionUploaded: row.sessionUploaded > 0 ? Fmt.bytes(row.sessionUploaded) : ""
        case .seeds: "\(row.seeds)" + (row.swarmSeeds >= 0 ? " (\(row.swarmSeeds))" : "")
        case .peers: "\(row.peers)" + (row.swarmPeers >= 0 ? " (\(row.swarmPeers))" : "")
        case .group: row.groupName
        case .queue: row.queuePosition == Int.max ? (row.isComplete ? "–" : "") : "\(row.queuePosition + 1)"
        case .added: row.added.formatted(.dateTime.year().month().day())
        case .completed: row.completed == .distantPast ? "" : row.completed.formatted(date: .numeric, time: .shortened)
        }
    }

    private func help(_ row: TorrentRow) -> String? {
        switch key {
        case .name: row.name
        case .status: !row.error.isEmpty ? row.error : (!row.trackerError.isEmpty ? row.trackerError : row.statusText)
        case .queue: row.isComplete ? "Finished torrents leave the download queue; all seeds run unless the seed queue is on."
                                    : "Position in the download queue"
        default: nil
        }
    }
}

struct TorrentColumnLayout: Codable, Equatable {
    var order = TorrentColumn.all.map(\.id)
    var hidden: Set<String> = ["sessionDownloaded", "sessionUploaded"]
    var widths: [String: CGFloat] = [:]

    /// SwiftUI's public API exposes visibility but not order or widths. Read those once from
    /// a recognized legacy encoding. Never rewrite that data. Fall back to SwiftUI if it changes.
    static func restored(native: Data, legacy: Data) -> Self? {
        if let saved = try? JSONDecoder().decode(Self.self, from: native) { return saved }
        var layout = Self()
        guard !legacy.isEmpty else { return layout }
        guard let customization = try? JSONDecoder().decode(TableColumnCustomization<TorrentRow>.self, from: legacy),
              let json = try? JSONSerialization.jsonObject(with: legacy) as? [String: Any],
              let order = (json["columnOrder"] ?? []) as? [Any], let states = json["perColumnState"] as? [Any],
              states.count.isMultiple(of: 2) else { return nil }
        func id(_ item: Any) -> String? {
            let object = item as? [String: [String: [String: String]]]
            return object?["base"]?["explicit"]?["_0"]
        }
        let ids = order.compactMap(id)
        guard ids.count == order.count else { return nil }
        if !ids.isEmpty { layout.order = ids }
        for i in stride(from: 0, to: states.count, by: 2) {
            guard let key = id(states[i]), let state = states[i + 1] as? [String: Any] else { return nil }
            if let width = state["currentWidth"] as? Double { layout.widths[key] = width }
        }
        for column in TorrentColumn.all {
            switch customization[visibility: column.id] {
            case .hidden: layout.hidden.insert(column.id)
            case .visible: layout.hidden.remove(column.id)
            default: break
            }
        }
        return layout
    }

    /// Account for columns added or removed across releases.
    var columns: [TorrentColumn] {
        var seen = Set<String>()
        return (order + TorrentColumn.all.map(\.id)).filter { seen.insert($0).inserted }.compactMap(TorrentColumn.named)
    }
}
