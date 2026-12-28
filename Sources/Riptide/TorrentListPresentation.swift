import Foundation
import Observation
import SwiftUI

/// Inputs are in stable engine-ID order. Compare before sorting, including every active sort key.
struct TorrentListInput: Equatable {
    let rows: [TorrentRow]
    let sortOrder: [KeyPathComparator<TorrentRow>]
    var filter: SidebarItem?
    var search = ""

    func hasSameControls(as other: Self) -> Bool {
        sortOrder == other.sortOrder && filter == other.filter && search == other.search
    }

    var sortedRows: [TorrentRow] {
        // Equal keys (often dozens of "Seeding" rows) must keep a stable relative order.
        rows.sorted(using: sortOrder + [KeyPathComparator(\TorrentRow.id)])
    }
}

@MainActor
protocol TorrentListSource: AnyObject, Sendable {
    var listPoll: UInt64 { get }
    var listInput: TorrentListInput { get }
    func log(_ line: String)
}

/// One per window. Only the displayed array is a dependency of the SwiftUI list.
@MainActor
@Observable
final class TorrentListPresentation {
    private(set) var rows: [TorrentRow] = []
    private(set) var windowState = TorrentWindowVisibility.covered
    @ObservationIgnored private var visible = false
    @ObservationIgnored private var observing = false
    @ObservationIgnored private var previous: TorrentListInput?
    @ObservationIgnored private var lastPoll: UInt64?
    @ObservationIgnored private var diagnostics: RowDiagnostics?

    init(debug: Bool = ProcessInfo.processInfo.environment["RIPTIDE_DEBUG_ROWS"] == "1") {
        if debug { diagnostics = RowDiagnostics() }
    }

    func suspend() {
        visible = false
    }

    func updateWindow(_ state: TorrentWindowVisibility, showingList: Bool = true, source: any TorrentListSource) {
        if windowState != state { windowState = state }
        let value = state == .visible && showingList
        guard visible != value else { return }
        visible = value
        if value { refresh(source, revealing: true) }
    }

    private func refresh(_ source: any TorrentListSource, revealing: Bool = false) {
        guard visible, !observing else { return }
        observing = true
        let (poll, input) = withObservationTracking {
            (source.listPoll, source.listInput)
        } onChange: { [weak self, weak source] in
            // The source and its feature filters are main-actor isolated. Observation fires
            // before the first write. Let the entire poll (including events and limits) finish.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.observing = false
                guard self.visible else { return }
                DispatchQueue.main.async { [weak self, weak source] in
                    if let source { self?.refresh(source) }
                }
            }
        }

        // A new filter or sort may land in the same run-loop turn as a poll.
        let automatic = revealing || (lastPoll != poll && previous.map(input.hasSameControls) == true)
        let next = input == previous ? rows : input.sortedRows
        if let line = diagnostics?.record(old: rows, new: next, input: input, poll: poll,
                                          lastPoll: lastPoll, revealing: revealing) {
            source.log(line)
        }
        lastPoll = poll
        previous = input
        guard next != rows else { return }
        if automatic {
            // Suppress only snapshot updates. Header clicks, selection, filtering and dragging
            // keep their normal transactions, as do the rest of the window and the menu bar.
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { rows = next }
        } else {
            rows = next
        }
    }
}

/// Debug only. A single insertion or a move across 60 rows must not count as 60 moves.
struct TorrentRowChanges: Equatable {
    var added = 0
    var removed = 0
    var updated = 0
    var moved = 0

    mutating func include(from old: [TorrentRow], to new: [TorrentRow]) {
        let byID = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0) })
        for row in new {
            if let before = byID[row.id] {
                if row != before { updated += 1 }
            } else {
                added += 1
            }
        }
        let diff = new.map(\.id).difference(from: old.map(\.id)).inferringMoves()
        for case .remove(_, _, let destination) in diff.removals {
            if destination == nil { removed += 1 } else { moved += 1 }
        }
    }
}

private struct RowDiagnostics {
    private var samples = 0
    private var published = 0
    private var changes = TorrentRowChanges()

    mutating func record(old: [TorrentRow], new: [TorrentRow], input: TorrentListInput,
                         poll: UInt64, lastPoll: UInt64?, revealing: Bool) -> String? {
        samples += 1
        if new != old {
            published += 1
            changes.include(from: old, to: new)
        }
        guard revealing || samples >= 30 else { return nil }
        let order = input.sortOrder.compactMap { SortKey.matching($0)?.rawValue }.joined(separator: ",")
        let event = revealing ? "reveal after \(poll &- (lastPoll ?? poll)) polls" : "visible"
        defer { self = RowDiagnostics() }
        return "Row churn (\(event), \(new.count) rows, sort \(order)): \(published)/\(samples) published, "
            + "\(changes.updated) updated, \(changes.moved) moved, \(changes.added) added, \(changes.removed) removed"
    }
}
