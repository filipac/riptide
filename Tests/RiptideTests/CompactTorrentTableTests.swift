import AppKit
import SwiftUI
import Testing
import TorrentKit
@testable import Riptide

/// No window, accessibility permission, running engine or user defaults required.
@MainActor @Suite struct CompactTorrentTableTests {
    private func row(_ index: Int, speed: Int = 0) -> TorrentRow {
        let status = TorrentStatus(id: "\(index)", name: "Item \(index)", progress: 0.1234,
                                   totalWanted: 1_000_000_000, uploadRate: speed,
                                   connectedSeeds: 2, connectedPeers: 5, scrapeComplete: 14, scrapeIncomplete: 7,
                                   addedDate: Date(timeIntervalSince1970: 1000), queuePosition: index)
        return TorrentRow(status, group: TorrentGroup(name: "Work"), stoppedBySeedLimit: false,
                          session: (up: 1_048_576, down: 0))
    }

    private func update(_ table: TorrentTableView, _ rows: [TorrentRow], selected: Set<String> = [],
                        parked: Bool = false, layout: TorrentColumnLayout = .init()) {
        table.update(rows: rows, selection: selected, sort: [SortKey.queue.natural], layout: layout, parked: parked)
    }

    @Test func nativeAndLegacyColumnPreferences() throws {
        let empty = Data()
        #expect(TorrentColumnLayout.restored(native: empty, legacy: empty) == TorrentColumnLayout())
        var prefs = TableColumnCustomization<TorrentRow>()
        prefs[visibility: "ratio"] = .hidden
        prefs[visibility: "sessionUploaded"] = .visible
        let legacy = try JSONEncoder().encode(prefs)
        let onlyVisibility = try #require(TorrentColumnLayout.restored(native: empty, legacy: legacy))
        #expect(onlyVisibility.hidden == ["sessionDownloaded", "ratio"])

        // A saved SwiftUI customization with columnOrder, an explicit width and a hidden column.
        let customized = Data(#"""
        {"columnOrder":[{"base":{"explicit":{"_0":"size"}}},{"base":{"explicit":{"_0":"name"}}}],
         "perColumnState":[{"base":{"explicit":{"_0":"size"}}},{"visibility":{"automatic":{}},"currentWidth":107},
                           {"base":{"explicit":{"_0":"eta"}}},{"visibility":{"hidden":{}}}]}
        """#.utf8)
        let restored = try #require(TorrentColumnLayout.restored(native: empty, legacy: customized))
        #expect(restored.columns.prefix(2).map(\.id) == ["size", "name"])
        #expect(restored.widths["size"] == 107)
        #expect(restored.hidden == ["eta", "sessionUploaded", "sessionDownloaded"])
        #expect(restored.columns.count == SortKey.allCases.count)
        let native = try JSONEncoder().encode(restored)
        #expect(TorrentColumnLayout.restored(native: native, legacy: legacy) == restored)
        #expect(TorrentColumnLayout.restored(native: empty, legacy: Data("unknown".utf8)) == nil)
        let table = TorrentTableView(layout: restored)
        #expect(table.tableColumns[0].width == 107)
        #expect(table.tableColumns[1].title == "Name")
        #expect(table.tableColumn(withIdentifier: .init("eta"))?.isHidden == true)
    }

    @Test func formatAndSortEveryCompactColumn() throws {
        let value = row(1, speed: 4096)
        let columns = TorrentColumn.all
        #expect(Set(columns.map(\.key)) == Set(SortKey.allCases))
        #expect(Set(columns.map(\.id)).count == columns.count)
        let table = TorrentTableView(layout: .init())
        let text = Dictionary(uniqueKeysWithValues: columns.map { ($0.id, $0.text(value)) })
        #expect(text["name"] == "Item 1")
        #expect(text["progress"] == "12.3%")
        #expect(text["up"] == Fmt.speed(4096))
        #expect(text["down"] == "")
        #expect(text["sessionUploaded"] == Fmt.bytes(1_048_576))
        #expect(text["sessionDownloaded"] == "")
        #expect(text["seeds"] == "2 (14)")
        #expect(text["peers"] == "3 (7)")
        #expect(text["group"] == "Work")
        #expect(text["queue"] == "2")
        #expect(text["completed"] == "")
        var order = [KeyPathComparator<TorrentRow>]()
        table.didSort = { order = $0 }
        for column in columns {
            let native = try #require(table.tableColumn(withIdentifier: .init(column.id)))
            let descriptor = try #require(native.sortDescriptorPrototype)
            table.sortDescriptors = [descriptor]
            #expect(order == [column.key.natural])
        }
        table.sortDescriptors = [NSSortDescriptor(key: "status", ascending: false),
                                 NSSortDescriptor(key: "name", ascending: true)]
        #expect(order == [SortKey.status.comparator(.reverse), SortKey.name.natural])
    }

    @Test func virtualCellsAnswerRepeatedRequestsWithoutBuildingRows() throws {
        let table = TorrentTableView(layout: .init())
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 900, height: 240))
        scroll.documentView = table
        defer { scroll.documentView = nil }
        var rows = (0..<72).map { row($0) }
        update(table, rows)
        let up = table.column(withIdentifier: .init("up"))
        let name = try #require(table.view(atColumn: 0, row: 71, makeIfNecessary: true) as? NSTextField)
        #expect(name.stringValue == "Item 71")
        let virtual = try #require(table.rowView(atRow: 71, makeIfNecessary: true))
        #expect(virtual.frame == table.rect(ofRow: 71))
        #expect(virtual.numberOfColumns == table.numberOfColumns)
        #expect(virtual.view(atColumn: 0) as? NSTextField === name)
        for _ in 0..<160 {
            #expect(table.view(atColumn: 0, row: 71, makeIfNecessary: true) === name)
            #expect(table.rowView(atRow: 71, makeIfNecessary: true) === virtual)
        }
        #expect(table.view(atColumn: 0, row: 71, makeIfNecessary: false) == nil)
        #expect(table.rowView(atRow: 71, makeIfNecessary: false) == nil)
        let speed = try #require(table.view(atColumn: up, row: 71, makeIfNecessary: true) as? NSTextField)
        #expect(speed.stringValue.isEmpty)
        update(table, rows, parked: true)
        #expect(table.view(atColumn: 0, row: 71, makeIfNecessary: true) === name)
        rows[71] = row(71, speed: 4096)
        update(table, rows)
        #expect(table.view(atColumn: up, row: 71, makeIfNecessary: true) === speed)
        #expect(speed.stringValue == Fmt.speed(4096))
        update(table, rows.reversed())
        let changed = try #require(table.view(atColumn: 0, row: 71, makeIfNecessary: true) as? NSTextField)
        #expect(changed.stringValue == "Item 0")
        #expect(table.rowView(atRow: 71, makeIfNecessary: true) !== virtual)
        update(table, [])
        #expect(table.view(atColumn: 0, row: 71, makeIfNecessary: true) == nil)
        #expect(table.rowView(atRow: 71, makeIfNecessary: true) == nil)
    }

    @Test func virtualCellsHaveVisibleColumnParentsAfterHidingAndReordering() throws {
        var layout = TorrentColumnLayout()
        layout.hidden.insert("size")
        layout.order.swapAt(0, 3)
        let table = TorrentTableView(layout: layout)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 900, height: 240))
        scroll.documentView = table
        defer { scroll.documentView = nil }
        update(table, (0..<72).map { row($0) }, layout: layout)
        var visible = 0
        for (index, column) in table.tableColumns.enumerated() where !column.isHidden {
            let label = try #require(table.view(atColumn: index, row: 70, makeIfNecessary: true) as? NSTextField)
            let parent = try #require(label.accessibilityParent() as? NSObject)
            let expected = try #require(table.accessibilityCell(forColumn: visible, row: 70) as? NSObject)
            #expect(parent.isEqual(expected))
            visible += 1
        }
        #expect(visible == 14)
    }

    @Test func sharedSelectionSurvivesFilteringReorderingAndParking() throws {
        let left = TorrentTableView(layout: .init()), right = TorrentTableView(layout: .init())
        let rows = (0..<72).map { row($0) }
        var selection: Set<String> = ["7", "23", "56"]
        var changes = 0
        left.didSelect = { selection = $0; changes += 1 }
        right.didSelect = left.didSelect
        update(left, rows, selected: selection)
        update(right, rows, selected: selection)
        update(left, rows, selected: selection, parked: true)
        update(right, rows.reversed(), selected: selection)
        #expect(left.selectedRowIndexes == [7, 23, 56])
        #expect(right.selectedRowIndexes == [15, 48, 64])
        #expect(changes == 0)
        right.selectRowIndexes([2, 4], byExtendingSelection: false)
        #expect(selection == ["67", "69"])
        #expect(changes == 1)
        update(left, Array(rows.prefix(68)), selected: selection)
        #expect(left.selectedRowIndexes == [67])
        update(left, rows, selected: selection)
        #expect(left.selectedRowIndexes == [67, 69])
        #expect(changes == 1)
        let drag = left.tableView(left, pasteboardWriterForRow: 69) as? String
        #expect(drag == "69")
        #expect(left.tableView(left, pasteboardWriterForRow: 72) == nil)
    }

    @Test func layoutChangesAreUserDrivenAndSurviveRecreation() throws {
        let table = TorrentTableView(layout: .init())
        let rows = [row(0), row(1)]
        var saves: [TorrentColumnLayout] = []
        table.saveLayout = { saves.append($0) }
        update(table, rows)
        table.tableColumns[1].width = 107
        table.moveColumn(3, toColumn: 2)
        let menu = try #require(table.headerView?.menu)
        let item = try #require(menu.items.firstIndex { $0.title == "Session Upload" })
        menu.performActionForItem(at: item)
        let saved = try #require(saves.last)
        #expect(saved.widths["size"] == 107)
        #expect(saved.order[2] == "status")
        #expect(!saved.hidden.contains("sessionUploaded"))
        let other = TorrentTableView(layout: .init())
        other.saveLayout = table.saveLayout
        let count = saves.count
        update(other, rows, layout: saved)
        update(other, rows, parked: true, layout: saved)
        update(other, rows.reversed(), layout: saved)
        #expect(saves.count == count)
        let recreated = TorrentTableView(layout: saved)
        for view in [other, recreated] {
            #expect(view.tableColumns[1].width == 107)
            #expect(view.tableColumns[2].title == "Status")
            #expect(view.tableColumn(withIdentifier: .init("sessionUploaded"))?.isHidden == false)
            #expect(view.tableColumn(withIdentifier: .init("name"))?.isHidden == false)
        }
    }

    @Test func keyboardActionsUseDisplayedIDsAfterSorting() throws {
        let table = TorrentTableView(layout: .init())
        var opened = Set<String>(), removed = Set<String>()
        table.open = { opened = $0 }
        table.remove = { removed = $0 }
        func key(_ code: UInt16, _ text: String) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                isARepeat: false, keyCode: code))
            table.keyDown(with: event)
        }
        let rows = [row(0), row(1), row(2)]
        update(table, rows, selected: ["0", "1"])
        update(table, rows.reversed(), selected: ["0", "1"])
        try key(36, "\r")
        #expect(opened == ["0", "1"])
        update(table, [rows[0], rows[2]], selected: ["0", "1"])
        try key(51, "\u{7f}")
        #expect(removed == ["0"])
    }
}
