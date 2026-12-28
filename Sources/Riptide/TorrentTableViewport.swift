import AppKit
import SwiftUI

/// Keep the rows already on screen, without leaving AppKit a long list of virtual cells.
/// An AX client may retain a cell or even the table itself after accessibilityHidden.
struct ParkedTableRows: Equatable {
    let range: Range<Int>

    init?(count: Int, visible: NSRange, height: CGFloat, rowHeight: CGFloat) {
        guard let indices = Range(visible), indices.lowerBound >= 0, !indices.isEmpty, indices.upperBound <= count,
              height > 0, rowHeight > 0, height / rowHeight < CGFloat(count) else { return nil }
        // rows(in:) includes partially visible rows. Once AppKit clamps the scroll offset
        // to the shorter document, every retained row must still fit in the clip view.
        let capacity = max(1, Int(height / rowHeight))
        guard count > capacity else { return nil }
        if indices.lowerBound == 0 {
            range = 0..<min(capacity, indices.upperBound)
        } else {
            range = max(indices.lowerBound, indices.upperBound - capacity)..<indices.upperBound
        }
    }

    /// Restore the leading rows first. Inserting at both ends of a scrolled SwiftUI
    /// outline in one update can re-enter its delegate and recreate the whole viewport.
    func firstExpansion(count: Int) -> Range<Int>? {
        guard range.lowerBound > 0, range.upperBound < count else { return nil }
        return 0..<range.upperBound
    }
}

@MainActor @Observable
final class TorrentTableViewport: NSObject {
    private var range: Range<Int>?

    func portion(of rows: [TorrentRow]) -> ArraySlice<TorrentRow> {
        // The model may have just published a shorter filtered result on reveal.
        rows[(range ?? rows.indices).clamped(to: rows.indices)]
    }

    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var clipped: ParkedTableRows?
    @ObservationIgnored private var origin: CGPoint?
    @ObservationIgnored private weak var table: NSTableView?
    @ObservationIgnored private weak var anchor: NSView?
    @ObservationIgnored private(set) var restoring = false

    /// Only the compact table containing this anchor. Never pick a sidebar or another window.
    private func findTable() -> NSTableView? {
        guard let anchor, let root = anchor.window?.contentView else { return nil }
        let center = anchor.convert(CGPoint(x: anchor.bounds.midX, y: anchor.bounds.midY), to: nil)
        func find(_ view: NSView) -> NSTableView? {
            guard !view.isHidden, view.bounds.contains(view.convert(center, from: nil)) else { return nil }
            if let scroll = view as? NSScrollView, let table = scroll.documentView as? NSTableView { return table }
            for child in view.subviews {
                if let match = find(child) { return match }
            }
            return nil
        }
        return find(root)
    }

    struct Anchor: NSViewRepresentable {
        let viewport: TorrentTableViewport

        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            viewport.anchor = view
            return view
        }
        func updateNSView(_ view: NSView, context: Context) {}
    }

    func update(parked: Bool, list: TorrentListPresentation, model: AppModel) {
        revision += 1
        stopObserving()
        if parked {
            // A second park can arrive before the previous reveal finished.
            restoring = false
            if let clipped, table?.window != nil {
                range = clipped.range
                return
            }
            park(count: list.rows.count)
        } else if let clipped, let table, table.window != nil {
            restoring = true
            if clipped.range.lowerBound > 0 {
                // Restore the clip offset as the document grows, before AppKit builds cells
                // at a temporary position at the top. Don't move or resize the window.
                NotificationCenter.default.addObserver(self, selector: #selector(frameChanged(_:)),
                                                        name: NSView.frameDidChangeNotification, object: table)
            }
            range = clipped.firstExpansion(count: list.rows.count)
            finishReveal(list: list, model: model, revision: revision)
        } else {
            reset()
        }
    }

    private func park(count: Int) {
        guard count > 0, let table = findTable(), table.numberOfRows == count,
              let crop = ParkedTableRows(count: count, visible: table.rows(in: table.visibleRect),
                                         height: table.visibleRect.height, rowHeight: table.rect(ofRow: 0).height)
        else { return }
        // A fast scroll can leave the entire table resident. Dropping those views is more
        // expensive than keeping them, and AX can already answer without creating a row.
        guard (0..<count).contains(where: { table.rowView(atRow: $0, makeIfNecessary: false) == nil }) else { return }
        self.table = table
        origin = table.enclosingScrollView?.contentView.bounds.origin
        clipped = crop
        range = crop.range
    }

    private func finishReveal(list: TorrentListPresentation, model: AppModel, revision: Int) {
        // Let SwiftUI commit each range before expanding again or selecting by index.
        DispatchQueue.main.async { [weak self, weak list, weak model] in
            guard let self, self.revision == revision else { return }
            self.restoreOffset()
            self.range = nil
            DispatchQueue.main.async { [weak self, weak list, weak model] in
                guard let self, self.revision == revision else { return }
                defer { self.reset() }
                guard let list, let model, let table = self.table, table.window != nil,
                      table.numberOfRows == list.rows.count else { return }
                // SwiftUI may defer reselecting a virtual row until it scrolls into view.
                // Filtering, removal or a resort may have changed the indexes while away.
                let selection = model.selection
                let indexes = IndexSet(list.rows.indices.filter { selection.contains(list.rows[$0].id) })
                if indexes != table.selectedRowIndexes {
                    table.selectRowIndexes(indexes, byExtendingSelection: false)
                }
            }
        }
    }

    @objc private func frameChanged(_ notification: Notification) { restoreOffset() }

    private func restoreOffset() {
        stopObserving()
        guard let origin, let clip = table?.enclosingScrollView?.contentView, origin != clip.bounds.origin else { return }
        var bounds = clip.bounds
        bounds.origin = origin
        clip.setBoundsOrigin(clip.constrainBoundsRect(bounds).origin)
    }

    private func stopObserving() {
        NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
    }

    func reset() {
        revision += 1
        stopObserving()
        restoring = false
        range = nil
        clipped = nil
        origin = nil
        table = nil
    }
}
