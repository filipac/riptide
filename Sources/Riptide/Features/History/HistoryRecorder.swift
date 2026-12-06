import SwiftUI
import TorrentKit

/// Daily transfer history (overall, per tracker, per group) for charts. STUB — owned by the History/Media agent.
@MainActor
@Observable
final class HistoryRecorder: AppFeature {}

/// Section in the Statistics window.
struct HistoryChartsSection: View {
    var body: some View { EmptyView() }
}
