/// Adapt the torrent list to the space left after the sidebar and inspector.
/// Resizing never changes the user's saved choice.
public struct TorrentListLayout: Sendable {
    // A side inspector should leave at least enough room for a detailed row.
    public static let inspectorWidth = 340.0
    public static let rowWidth = 400.0
    public static let tableWidth = rowWidth + inspectorWidth

    public enum Mode: String, Sendable {
        case compact, detailed, grid

        /// Report only changes of layout, not every point of a live resize.
        public static func fitting(width: Double) -> Self {
            if width >= tableWidth { return .compact }
            if width >= rowWidth { return .detailed }
            return .grid
        }
    }

    public private(set) var preferred: Mode
    private var available: Mode = .compact
    private var manual = false

    public init(preferred: Mode = .compact) {
        self.preferred = preferred
    }

    public var mode: Mode {
        get {
            if manual || preferred == .grid { return preferred }
            if available == .grid { return .grid }
            return preferred == .detailed ? .detailed : available
        }
        set {
            // A click or keyboard shortcut always takes effect at the current width.
            preferred = newValue
            manual = true
        }
    }

    public mutating func resize(to fit: Mode) {
        guard available != fit else { return }
        available = fit
        manual = false
    }
}
