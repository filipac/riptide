import SwiftUI
import TorrentKit

/// "Send to ▸ <Mac>" in the torrent context menu.
struct SendToMenu: View {
    @Environment(AppModel.self) private var model
    let ids: Set<String>

    var body: some View {
        let sharing = model.features.sharing
        Menu("Send to") {
            if sharing.devices.isEmpty {
                Text("No other Mac running Riptide found")
            } else {
                ForEach(sharing.devices) { device in
                    Button(device.name) { sharing.send(Array(ids), to: device) }
                }
            }
        }
        .disabled(sharing.sending != nil)
    }
}

/// Toolbar "Send": a popover of the other Macs running Riptide, as round tiles like Finder's AirDrop window.
struct SendToToolbarButton: View {
    @Environment(AppModel.self) private var model
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            Label("Send to Mac", systemImage: "laptopcomputer.and.arrow.down")
        }
        .help("Send the selected torrents to another Mac running Riptide")
        .disabled(model.selection.isEmpty)
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            SendToPopover(ids: model.selection) { showing = false }
        }
    }
}

private struct SendToPopover: View {
    @Environment(AppModel.self) private var model
    let ids: Set<String>
    let done: () -> Void

    var body: some View {
        let sharing = model.features.sharing
        VStack(spacing: 14) {
            Text(ids.count == 1 ? "Send “\(model.status(ids.first!)?.name ?? "torrent")”" : "Send \(ids.count) torrents")
                .font(.headline)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            if sharing.devices.isEmpty {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking for Macs running Riptide on this network…")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(minHeight: 90)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 12)], spacing: 12) {
                    ForEach(sharing.devices) { device in
                        DeviceTile(name: device.name, sending: sharing.sending == device.name,
                                   sent: sentAt != nil && sharing.lastSent?.device == device.name) {
                            sentAt = nil
                            sharing.send(Array(ids), to: device)
                        }
                        .disabled(sharing.sending != nil)
                    }
                }
            }
            Text("The other Mac shows its Add sheet, then connects straight to this one.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(16)
        .frame(width: 320)
        // Like AirDrop: a checkmark under the tile, then the popover closes by itself.
        .onChange(of: sharing.lastSent?.at) { _, at in
            guard let at else { return }
            sentAt = at
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { done() }
        }
    }

    @State private var sentAt: Date?
}

private struct DeviceTile: View {
    let name: String
    let sending: Bool
    let sent: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    Circle().fill(LinearGradient(colors: [.blue, .teal], startPoint: .topLeading, endPoint: .bottomTrailing))
                    if sending { ProgressView().controlSize(.small).tint(.white) }
                    else { Image(systemName: "laptopcomputer").font(.system(size: 26)).foregroundStyle(.white) }
                    if sent {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 22))
                            .symbolRenderingMode(.palette).foregroundStyle(.white, .green)
                            .offset(x: 24, y: 24)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .frame(width: 64, height: 64)
                .scaleEffect(hovering ? 1.06 : 1)
                .shadow(color: .black.opacity(hovering ? 0.25 : 0.12), radius: hovering ? 6 : 3, y: 2)
                Text(sent ? "Sent" : (sending ? "Sending…" : name))
                    .font(.callout).foregroundStyle(sent ? Color.green : Color.primary)
                    .lineLimit(2).multilineTextAlignment(.center)
            }
            .frame(width: 96)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hovering = h } }
        .help("Send to \(name)")
    }
}

/// Settings ▸ General.
struct SharingSettingsSection: View {
    @Environment(AppModel.self) private var model
    @State private var receive = LocalSharing.receiveEnabled

    var body: some View {
        let sharing = model.features.sharing
        Section {
            Toggle("Receive torrents from other Macs running Riptide", isOn: $receive)
                .onChange(of: receive) { _, on in sharing.setReceiveEnabled(on) }
            LabeledContent("This Mac", value: receive ? "\(sharing.deviceName) · \(sharing.listenerStatus)" : sharing.deviceName)
            LabeledContent("Found on this network") {
                Text(sharing.devices.isEmpty ? "None" : sharing.devices.map(\.name).joined(separator: ", "))
                    .multilineTextAlignment(.trailing)
            }
        } header: {
            Text("Send to other Macs")
        } footer: {
            Text("Right-click torrents ▸ Send to. The other Mac shows its Add sheet (nothing is added without you) and then connects straight to this one, so private torrents copy at local network speed too.")
        }
    }
}
