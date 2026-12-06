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
