import AppKit
import SwiftUI

@available(macOS 14.4, *)
struct CompactTorrentTable: NSViewRepresentable {
    @Environment(AppModel.self) private var model
    let list: TorrentListPresentation
    let parked: Bool
    let layout: TorrentColumnLayout
    @Binding var savedLayout: Data
    @Binding var confirmRemove: (ids: Set<String>, deleteData: Bool)?

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let table = TorrentTableView(layout: layout)
        scroll.documentView = table
        table.didSelect = { [model] ids in model.selection = ids }
        table.didSort = { [model] order in model.sortOrder = order }
        table.open = { [model] ids in model.openInspector(for: ids) }
        table.remove = { [binding = $confirmRemove] ids in binding.wrappedValue = (ids, false) }
        table.makeMenu = { [model, binding = $confirmRemove] ids in
            NSHostingMenu(rootView: TorrentContextMenu(ids: ids, confirmRemove: binding).environment(model))
        }
        table.saveLayout = { [binding = $savedLayout] value in
            if let data = try? JSONEncoder().encode(value) { binding.wrappedValue = data }
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? TorrentTableView else { return }
        table.update(rows: list.rows, selection: model.selection, sort: model.sortOrder, layout: layout, parked: parked)
    }
}

/// Keep AppKit's native multi-selection, column headers, keyboard and accessibility table.
/// A request for one virtual cell must not construct and tear down a whole row of hosting views.
final class TorrentTableView: NSTableView, NSTableViewDataSource, NSTableViewDelegate {
    private(set) var rows: [TorrentRow] = []
    private var columnLayout: TorrentColumnLayout
    private var updating = false
    private var parked = false
    private var needsInitialScroll = true
    private let temporary = NSCache<NSNumber, TemporaryTorrentRow>()
    var didSelect: ((Set<String>) -> Void)?
    var didSort: (([KeyPathComparator<TorrentRow>]) -> Void)?
    var open: ((Set<String>) -> Void)?
    var remove: ((Set<String>) -> Void)?
    var makeMenu: ((Set<String>) -> NSMenu)?
    var saveLayout: ((TorrentColumnLayout) -> Void)?

    init(layout: TorrentColumnLayout) {
        columnLayout = layout
        super.init(frame: .zero)
        style = .inset
        rowHeight = 24
        intercellSpacing = NSSize(width: 17, height: 0)
        usesAlternatingRowBackgroundColors = true
        allowsMultipleSelection = true
        allowsColumnReordering = true
        allowsColumnResizing = true
        columnAutoresizingStyle = .noColumnAutoresizing
        for spec in layout.columns {
            let column = NSTableColumn(identifier: .init(spec.id))
            column.title = spec.title
            column.minWidth = spec.minimum
            column.width = max(spec.minimum, layout.widths[spec.id] ?? spec.width)
            column.isHidden = spec.key != .name && layout.hidden.contains(spec.id)
            column.isEditable = false
            column.sortDescriptorPrototype = NSSortDescriptor(key: spec.id, ascending: spec.key.defaultOrder == .forward)
            addTableColumn(column)
        }
        headerView?.menu = columnMenu()
        temporary.countLimit = 48
        delegate = self
        dataSource = self
        target = self
        doubleAction = #selector(openSelection)
        setDraggingSourceOperationMask(.copy, forLocal: true)
    }

    required init?(coder: NSCoder) { nil }

    func update(rows next: [TorrentRow], selection: Set<String>, sort: [KeyPathComparator<TorrentRow>],
                layout: TorrentColumnLayout, parked: Bool) {
        self.parked = parked
        guard !parked else { return }
        updating = true
        defer { updating = false }
        if columnLayout != layout { apply(layout) }
        let descriptors = sort.compactMap { comparator -> NSSortDescriptor? in
            guard let key = SortKey.matching(comparator), let column = TorrentColumn.all.first(where: { $0.key == key })
            else { return nil }
            return NSSortDescriptor(key: column.id, ascending: comparator.order == .forward)
        }
        if descriptors != sortDescriptors { sortDescriptors = descriptors }
        if rows != next { display(next) }
        let selected = IndexSet(rows.indices.filter { selection.contains(rows[$0].id) })
        if selected != selectedRowIndexes { selectRowIndexes(selected, byExtendingSelection: false) }
        if needsInitialScroll, !rows.isEmpty {
            needsInitialScroll = false
            if let index = selected.first { scrollRowToVisible(index) }
        }
    }

    private func display(_ next: [TorrentRow]) {
        let old = rows
        rows = next
        if old.count != next.count {
            temporary.removeAllObjects()
            noteNumberOfRowsChanged()
        } else {
            // Keep labels that an accessibility reader is using live across speed ticks.
            for index in next.indices where old[index] != next[index] {
                let key = NSNumber(value: index)
                if old[index].id == next[index].id {
                    temporary.object(forKey: key)?.refresh(next[index])
                } else {
                    temporary.removeObject(forKey: key)
                }
            }
        }
        // A live sort can move many rows in one tick. Reuse the visible cells in place.
        enumerateAvailableRowViews { view, index in
            guard next.indices.contains(index), !old.indices.contains(index) || old[index] != next[index] else { return }
            for case let cell as TorrentTableCell in view.subviews { cell.configure(next[index]) }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row), let column, let spec = TorrentColumn.named(column.identifier.rawValue)
        else { return nil }
        let cell = makeView(withIdentifier: column.identifier, owner: self) as? TorrentTableCell ?? TorrentTableCell(column: spec)
        cell.configure(rows[row])
        return cell
    }

    /// AppKit asks for the row when reading a cell's position and the view when reading
    /// its children. The default implementation builds and then recycles every column.
    /// Always prefer real views. Even after parking a reader can hold an offscreen cell.
    override func rowView(atRow row: Int, makeIfNecessary make: Bool) -> NSTableRowView? {
        guard rows.indices.contains(row) else { return nil }
        let resident = super.rowView(atRow: row, makeIfNecessary: false)
        guard make, resident == nil else { return resident }
        let view = temporaryRow(at: row)
        view.frame = rect(ofRow: row)
        view.isSelected = selectedRowIndexes.contains(row)
        return view
    }

    override func view(atColumn column: Int, row: Int, makeIfNecessary make: Bool) -> NSView? {
        guard rows.indices.contains(row), tableColumns.indices.contains(column) else { return nil }
        let resident = super.view(atColumn: column, row: row, makeIfNecessary: false)
        guard make, resident == nil else { return resident }
        return temporaryRow(at: row).label(at: column)
    }

    private func temporaryRow(at index: Int) -> TemporaryTorrentRow {
        let key = NSNumber(value: index)
        if let row = temporary.object(forKey: key) { return row }
        let row = TemporaryTorrentRow(table: self, index: index)
        temporary.setObject(row, forKey: key)
        return row
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !updating, !parked else { return }
        didSelect?(selectedIDs)
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !updating, !parked else { return }
        let order = sortDescriptors.compactMap { descriptor -> KeyPathComparator<TorrentRow>? in
            guard let key = descriptor.key, let spec = TorrentColumn.named(key) else { return nil }
            return spec.key.comparator(descriptor.ascending ? .forward : .reverse)
        }
        if !order.isEmpty { didSort?(order) }
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        rows.indices.contains(row) ? rows[row].id as NSString : nil
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor column: NSTableColumn?, row: Int) -> String? {
        rows.indices.contains(row) ? rows[row].name : nil
    }

    private var selectedIDs: Set<String> {
        Set(selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
    }

    @objc private func openSelection() {
        if !selectedIDs.isEmpty { open?(selectedIDs) }
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            switch event.keyCode {
            case 36, 76: openSelection(); return
            case 51, 117:
                if !selectedIDs.isEmpty { remove?(selectedIDs) }
                return
            default: break
            }
        }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let index = row(at: convert(event.locationInWindow, from: nil))
        guard rows.indices.contains(index) else { return nil }
        let ids = selectedRowIndexes.contains(index) ? selectedIDs : [rows[index].id]
        return makeMenu?(ids)
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard let first = selectedRowIndexes.first, let menu = makeMenu?(selectedIDs) else { return false }
        scrollRowToVisible(first)
        let rect = rect(ofRow: first).intersection(visibleRect)
        return menu.popUp(positioning: nil, at: NSPoint(x: rect.midX, y: rect.midY), in: self)
    }

    private func columnMenu() -> NSMenu {
        let menu = NSMenu()
        for spec in TorrentColumn.all where spec.key != .name {
            let item = menu.addItem(withTitle: spec.title, action: #selector(toggleColumn(_:)), keyEquivalent: "")
            item.representedObject = spec.id
            item.target = self
            item.state = columnLayout.hidden.contains(spec.id) ? .off : .on
        }
        return menu
    }

    @objc private func toggleColumn(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, id != "name",
              let column = tableColumn(withIdentifier: .init(id)) else { return }
        column.isHidden.toggle()
        sender.state = column.isHidden ? .off : .on
        columnsChanged()
    }

    func tableViewColumnDidMove(_ notification: Notification) { columnsChanged() }
    func tableViewColumnDidResize(_ notification: Notification) { columnsChanged() }

    private func columnsChanged() {
        guard !updating, !parked else { return }
        temporary.removeAllObjects()
        var layout = TorrentColumnLayout()
        layout.order = tableColumns.map { $0.identifier.rawValue }
        layout.hidden = Set(tableColumns.filter(\.isHidden).map { $0.identifier.rawValue })
        for column in tableColumns { layout.widths[column.identifier.rawValue] = column.width }
        if layout != columnLayout {
            columnLayout = layout
            saveLayout?(layout)
        }
    }

    private func apply(_ layout: TorrentColumnLayout) {
        temporary.removeAllObjects()
        columnLayout = layout
        for (index, spec) in layout.columns.enumerated() {
            let current = column(withIdentifier: .init(spec.id))
            guard current >= 0 else { continue }
            if current != index { moveColumn(current, toColumn: index) }
            let column = tableColumns[index]
            column.width = max(spec.minimum, layout.widths[spec.id] ?? spec.width)
            column.isHidden = spec.key != .name && layout.hidden.contains(spec.id)
        }
        headerView?.menu = columnMenu()
    }
}
