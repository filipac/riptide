import ActivityKit
import SwiftUI
import WidgetKit

@main
struct RiptideWidgets: WidgetBundle {
    var body: some Widget {
        DownloadLiveActivity()
    }
}

/// iPad shows Live Activities on the Lock Screen (no Dynamic Island); the island layouts are for completeness.
struct DownloadLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
            LockScreenView(state: context.state, stale: context.isStale)
                .activityBackgroundTint(nil)
                .activitySystemActionForegroundColor(.primary)
        } dynamicIsland: { context in
            let s = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { StateIcon(state: s).font(.title2) }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(Fmt.percent(s.fraction)).font(.title3.monospacedDigit().weight(.semibold))
                }
                DynamicIslandExpandedRegion(.center) { Text(s.title).font(.headline).lineLimit(1) }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: s.fraction).tint(s.finished ? .green : .blue)
                        DetailLine(state: s, stale: context.isStale)
                    }
                }
            } compactLeading: {
                StateIcon(state: s)
            } compactTrailing: {
                Text(Fmt.percent(s.fraction)).monospacedDigit()
            } minimal: {
                ProgressView(value: s.fraction) { StateIcon(state: s).font(.caption2) }
                    .progressViewStyle(.circular)
                    .tint(s.finished ? .green : .blue)
            }
            .keylineTint(.blue)
        }
    }
}

private struct LockScreenView: View {
    let state: DownloadActivityAttributes.ContentState
    let stale: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            StateIcon(state: state)
                .font(.title2)
                .frame(width: 44, height: 44)
                .background(Circle().fill((state.finished ? Color.green : Color.blue).opacity(0.18)))
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline) {
                    Text(state.finished ? "Downloaded" : "Downloading")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(state.finished ? .green : .blue)
                    Spacer(minLength: 8)
                    Text("Riptide").font(.caption).foregroundStyle(.secondary)
                }
                HStack(alignment: .firstTextBaseline) {
                    Text(state.title).font(.headline).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(Fmt.percent(state.fraction)).font(.headline.monospacedDigit())
                }
                ProgressView(value: state.fraction).tint(state.finished ? .green : .blue)
                DetailLine(state: state, stale: stale)
            }
        }
        .padding(16)
    }
}

private struct StateIcon: View {
    let state: DownloadActivityAttributes.ContentState
    var body: some View {
        Image(systemName: state.finished ? "checkmark.circle.fill" : "arrow.down.circle.fill")
            .foregroundStyle(state.finished ? .green : .blue)
    }
}

private struct DetailLine: View {
    let state: DownloadActivityAttributes.ContentState
    let stale: Bool

    var body: some View {
        HStack(spacing: 10) {
            if state.finished {
                Text(Fmt.bytes(state.total))
                if state.count > 1 { Text("\(state.count) torrents") }
            } else if stale {
                // iPadOS suspended Riptide: the numbers stopped updating.
                Text("\(Fmt.bytes(state.done)) of \(Fmt.bytes(state.total))")
                Text("Paused until Riptide is open").foregroundStyle(.orange)
            } else {
                Text("\(Fmt.bytes(state.done)) of \(Fmt.bytes(state.total))")
                Text("↓ \(Fmt.speedAlways(state.downRate))")
                if state.upRate > 0 { Text("↑ \(Fmt.speedAlways(state.upRate))") }
                if state.peers > 0 { Text("\(state.peers) peers") }
                Spacer(minLength: 4)
                if let end = state.finishes, end > .now {
                    Text(timerInterval: Date.now...end, countsDown: true)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 80, alignment: .trailing)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}
