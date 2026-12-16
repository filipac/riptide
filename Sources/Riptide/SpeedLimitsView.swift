import SwiftUI
import TorrentKit

/// Capture the selection when the sheet opens. Search, sorting and engine ticks can change the list.
struct SpeedLimitSelection: Identifiable {
    let id = UUID()
    let ids: Set<String>
}

struct SpeedLimitsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let ids: Set<String>
    @State private var download: SpeedLimitDraft
    @State private var upload: SpeedLimitDraft

    init(selection: SpeedLimitSelection, limits: [String: SpeedLimits]) {
        ids = selection.ids
        let values = selection.ids.map { limits[$0] ?? SpeedLimits() }
        _download = State(initialValue: SpeedLimitDraft(values.map(\.download)))
        _upload = State(initialValue: SpeedLimitDraft(values.map(\.upload)))
    }

    var body: some View {
        let valid = download.isValid && upload.isValid
        let present = ids.intersection(model.torrents.lazy.map(\.id))
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Speed Limits").font(.headline)
                if ids.count == 1, let id = ids.first {
                    Text(model.status(id)?.name ?? "Torrent removed").lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Each limit applies separately to \(present.count) torrents.").foregroundStyle(.secondary)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                row("Download", icon: "arrow.down.circle", draft: $download)
                row("Upload", icon: "arrow.up.circle", draft: $upload)
            }
            if !valid {
                Label("Enter a positive rate below \(Int(Int32.max) / 1024 + 1) KB/s or choose Unlimited.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).font(.callout)
            }
            Text("These limits include local peers. Global limits and priority uploads can reduce speeds further.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply") {
                    model.setSpeedLimits(present, download: download.change, upload: upload.change)
                    dismiss()
                }
                .disabled(present.isEmpty || !valid || (download.change == nil && upload.change == nil))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func row(_ title: String, icon: String, draft: Binding<SpeedLimitDraft>) -> some View {
        GridRow {
            Label(title, systemImage: icon)
            Picker("\(title) limit", selection: draft.mode) {
                if ids.count > 1 { Text("No change").tag(SpeedLimitDraft.Mode.unchanged) }
                Text("Unlimited").tag(SpeedLimitDraft.Mode.unlimited)
                Text("Limit to").tag(SpeedLimitDraft.Mode.limited)
            }
            .labelsHidden()
            .frame(width: 125)
            TextField("\(title) rate", text: draft.wrappedValue.mode == .limited ? draft.text : .constant(""))
                .labelsHidden()
                .accessibilityLabel("\(title) rate in KB/s")
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .disabled(draft.wrappedValue.mode != .limited)
                .frame(minWidth: 90)
            Text("KB/s").foregroundStyle(.secondary)
        }
    }
}

struct InspectorSpeedLimits: View {
    @Environment(AppModel.self) private var model
    let id: String

    var body: some View {
        let own = model.features.webAPI.speedLimits[id] ?? SpeedLimits()
        let effective = own.applying(uploadCap: model.priorityCaps[id])
        Section("Speed Limits") {
            LabeledContent("Download", value: rate(own.download))
            LabeledContent("Upload", value: rate(own.upload))
            if effective.upload != own.upload {
                Text("Priority upload currently caps this torrent at \(rate(effective.upload)).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button("Edit Speed Limits…") { model.editingSpeedLimits = SpeedLimitSelection(ids: [id]) }
        }
    }

    private func rate(_ bytes: Int) -> String {
        bytes > 0 ? "\(SpeedLimitDraft.display(bytes)) KB/s" : "Unlimited"
    }
}
