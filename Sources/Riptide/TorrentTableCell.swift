import AppKit
import SwiftUI

/// A reusable native label with just the two decorations used by the compact list.
/// The percent is text too, so the progress bar does not need a second accessibility element.
final class TorrentTableCell: NSTableCellView {
    let column: TorrentColumn
    private let label = NSTextField(labelWithString: "")
    private var dot: NSColor?
    private var progress: (value: Double, tint: NSColor)?

    init(column: TorrentColumn) {
        self.column = column
        super.init(frame: .zero)
        identifier = .init(column.id)
        label.lineBreakMode = column.key == .name ? .byTruncatingMiddle : .byTruncatingTail
        label.maximumNumberOfLines = 1
        if ![.name, .status, .group].contains(column.key) {
            label.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        }
        if column.key == .progress { label.alignment = .right }
        addSubview(label)
        textField = label
    }

    required init?(coder: NSCoder) { nil }

    func configure(_ row: TorrentRow) {
        column.configure(label, with: row)
        switch column.key {
        case .name:
            dot = row.groupColor.map { NSColor(Color(hex: $0)) }
            needsLayout = true
            needsDisplay = true
        case .progress:
            progress = (row.progress, NSColor(activityTint(row.activity)))
            needsDisplay = true
        case .status:
            label.textColor = row.activity == .error ? .systemRed : row.trackerError.isEmpty ? .labelColor : .systemOrange
        case .group:
            label.textColor = .secondaryLabelColor
        case .queue:
            label.textColor = row.queuePosition == Int.max ? .secondaryLabelColor : .labelColor
        default: break
        }
    }

    override func layout() {
        super.layout()
        let height = label.intrinsicContentSize.height
        let leading = progress != nil ? max(0, bounds.width - 46) : (dot == nil ? 0 : 14)
        label.frame = NSRect(x: leading, y: floor((bounds.height - height) / 2),
                             width: max(0, bounds.width - leading), height: height)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if let dot {
            dot.setFill()
            NSBezierPath(ovalIn: NSRect(x: 0, y: bounds.midY - 4, width: 8, height: 8)).fill()
        }
        if let progress, bounds.width > 52 {
            let track = NSRect(x: 0, y: bounds.midY - 2.5, width: bounds.width - 52, height: 5)
            let path = NSBezierPath(roundedRect: track, xRadius: 2.5, yRadius: 2.5)
            NSColor.secondaryLabelColor.withAlphaComponent(0.18).setFill()
            path.fill()
            var fill = track
            fill.size.width *= max(0, min(progress.value, 1))
            progress.tint.setFill()
            NSBezierPath(roundedRect: fill, xRadius: 2.5, yRadius: 2.5).fill()
        }
    }
}

/// Only used for AppKit's makeIfNecessary requests outside the visible rows. These
/// views are never attached to the table or put into its reuse pool.
final class TemporaryTorrentRow: NSTableRowView {
    private(set) weak var table: TorrentTableView?
    let index: Int
    private var labels: [Int: TorrentCellText] = [:]

    init(table: TorrentTableView, index: Int) {
        self.index = index
        super.init(frame: table.rect(ofRow: index))
        self.table = table
    }

    required init?(coder: NSCoder) { nil }

    override var numberOfColumns: Int { table?.numberOfColumns ?? 0 }
    override func view(atColumn column: Int) -> Any? { label(at: column) }

    func label(at column: Int) -> NSTextField? {
        if let label = labels[column] { return label }
        guard let table, table.rows.indices.contains(index), table.tableColumns.indices.contains(column),
              let spec = TorrentColumn.named(table.tableColumns[column].identifier.rawValue) else { return nil }
        let label = TorrentCellText(labelWithString: "")
        label.owner = self
        label.column = column
        spec.configure(label, with: table.rows[index])
        label.setAccessibilityWindow(table.window)
        label.setAccessibilityTopLevelUIElement(table.window)
        labels[column] = label
        return label
    }

    func refresh(_ row: TorrentRow) {
        guard let table else { return }
        for (column, label) in labels where table.tableColumns.indices.contains(column) {
            TorrentColumn.named(table.tableColumns[column].identifier.rawValue)?.configure(label, with: row)
        }
    }
}

private final class TorrentCellText: NSTextField {
    weak var owner: TemporaryTorrentRow?
    var column = 0

    override func accessibilityParent() -> Any? {
        guard let owner, let table = owner.table, table.rows.indices.contains(owner.index),
              table.tableColumns.indices.contains(column), !table.tableColumns[column].isHidden else { return nil }
        // AppKit indexes views by physical columns, accessibility by visible columns.
        let visibleIndex = table.tableColumns.prefix(column).filter { !$0.isHidden }.count
        return table.accessibilityCell(forColumn: visibleIndex, row: owner.index)
    }

    override func accessibilityFrame() -> NSRect {
        guard let owner, let table = owner.table, let window = table.window, table.rows.indices.contains(owner.index),
              table.tableColumns.indices.contains(column) else { return .zero }
        let rect = table.frameOfCell(atColumn: column, row: owner.index)
        return window.convertToScreen(table.convert(rect, to: nil))
    }
}
