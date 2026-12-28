import AppKit
import SwiftUI

enum TorrentWindowVisibility {
    case visible, covered, parked, closed

    /// A window manager may leave a one-point strip in view. Test each screen separately,
    /// so a gap between displays doesn't count as visible and a second display can reveal it.
    static func evaluate(frame: CGRect, screens: [CGRect], exposed: Bool, resizing: Bool = false,
                         accessibilityActive: Bool = false) -> Self {
        if !resizing, !accessibilityActive, !screens.isEmpty, !screens.contains(where: { screen in
            let overlap = frame.intersection(screen)
            return overlap.width > 1 && overlap.height > 1
        }) {
            return .parked
        }
        return exposed ? .visible : .covered
    }
}

/// Track this window independently of panels, other main windows and application focus.
/// Moving a parked window back need not change its occlusion state.
struct TorrentWindowReader: NSViewRepresentable {
    let list: TorrentListPresentation
    let model: AppModel
    let showingList: Bool
    let accessibilityActive: Bool

    func makeNSView(context: Context) -> Reader {
        let view = Reader()
        view.onChange = { [list, model] state, showing in
            list.updateWindow(state, showingList: showing, source: model)
        }
        view.onDetach = { [list] in list.suspend() }
        return view
    }

    func updateNSView(_ view: Reader, context: Context) {
        view.showingList = showingList
        view.accessibilityActive = accessibilityActive
    }

    static func dismantleNSView(_ view: Reader, coordinator: ()) {
        view.stop()
    }

    final class Reader: NSView {
        var onChange: ((TorrentWindowVisibility, Bool) -> Void)?
        var onDetach: (() -> Void)?
        var showingList = false {
            didSet { if showingList != oldValue { scheduleCheck() } }
        }
        var accessibilityActive = false {
            didSet { if accessibilityActive != oldValue { scheduleCheck() } }
        }
        private var scheduled = false
        private var closed = false
        private weak var observedWindow: NSWindow?
        private static let windowEvents = [
            NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
            NSWindow.didChangeScreenNotification, NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
            NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification
        ]
        private static let appEvents = [
            NSApplication.didHideNotification, NSApplication.didUnhideNotification,
            NSApplication.didChangeScreenParametersNotification
        ]

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            observedWindow = window
            closed = false
            let center = NotificationCenter.default
            for name in Self.windowEvents {
                center.addObserver(self, selector: #selector(changed(_:)), name: name, object: window)
            }
            for name in Self.appEvents {
                center.addObserver(self, selector: #selector(changed(_:)), name: name, object: NSApp)
            }
            scheduleCheck()
        }

        func stop() {
            observedWindow = nil
            for name in Self.windowEvents + Self.appEvents {
                NotificationCenter.default.removeObserver(self, name: name, object: nil)
            }
            onDetach?()
        }

        @objc private func changed(_ note: Notification) {
            if note.name == NSWindow.willCloseNotification {
                // A SwiftUI Window may keep its NSWindow and view hierarchy after close.
                // Stop synchronously, including any refresh already queued by this poll.
                closed = true
                onChange?(.closed, showingList)
            } else {
                if note.name == NSWindow.didBecomeKeyNotification ||
                    (note.name == NSWindow.didChangeOcclusionStateNotification && window?.occlusionState.contains(.visible) == true) {
                    closed = false
                }
                scheduleCheck()
            }
        }

        // Outside SwiftUI's layout pass, coalescing bursts of move and resize notifications.
        private func scheduleCheck() {
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduled = false
                guard let window = self.observedWindow, !self.closed else { return }
                let exposed = window.isVisible && !window.isMiniaturized && !NSApp.isHidden
                    && window.occlusionState.contains(.visible)
                let state = TorrentWindowVisibility.evaluate(frame: window.frame, screens: NSScreen.screens.map(\.frame),
                                                            exposed: exposed, resizing: window.inLiveResize,
                                                            accessibilityActive: self.accessibilityActive)
                self.onChange?(state, self.showingList)
            }
        }
    }
}
