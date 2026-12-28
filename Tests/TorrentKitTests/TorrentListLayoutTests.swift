import Testing
@testable import TorrentKit

@Suite struct TorrentListLayoutTests {
    typealias Mode = TorrentListLayout.Mode

    @Test func usesTheWidthOfTheListPane() {
        #expect(Mode.fitting(width: 740) == .compact)
        #expect(Mode.fitting(width: 739.5) == .detailed)
        #expect(Mode.fitting(width: 400) == .detailed)
        #expect(Mode.fitting(width: 399.5) == .grid)
        #expect(Mode.fitting(width: 0) == .grid)
    }

    @Test func movingTheInspectorBelowTheListKeepsDetailedRows() {
        let width = TorrentListLayout.tableWidth
        #expect(Mode.fitting(width: width - TorrentListLayout.inspectorWidth) == .detailed)
        #expect(Mode.fitting(width: width - 1) == .detailed)
    }

    @Test func roundTripRestoresTheChosenMode() {
        let expected: [(Mode, [Mode])] = [
            (.compact, [.compact, .detailed, .grid, .detailed, .compact]),
            (.detailed, [.detailed, .detailed, .grid, .detailed, .detailed]),
            (.grid, [.grid, .grid, .grid, .grid, .grid])
        ]
        for (preferred, modes) in expected {
            var layout = TorrentListLayout(preferred: preferred)
            for (width, mode) in zip([1200.0, 540, 320, 540, 1200], modes) {
                layout.resize(to: .fitting(width: width))
                #expect(layout.preferred == preferred)
                #expect(layout.mode == mode)
            }
        }
    }

    @Test func keyboardChoiceWorksUntilTheNextLayoutChange() {
        var layout = TorrentListLayout(preferred: .detailed)
        layout.resize(to: .fitting(width: 300))
        layout.mode = .compact
        layout.resize(to: .fitting(width: 340))
        #expect(layout.mode == .compact)
        layout.resize(to: .fitting(width: 550))
        #expect(layout.mode == .detailed)
        layout.resize(to: .fitting(width: 900))
        #expect(layout.mode == .compact)
    }
}
