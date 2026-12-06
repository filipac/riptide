import SwiftUI
import TorrentKit

/// IP blocklists (incl. Transmission's), banned peers, peer country lookup. STUB — owned by the Blocklist agent.
/// The inspector's Peers tab (InspectorView.swift, PeersTab) is also this agent's to change.
@MainActor
@Observable
final class Blocklist: AppFeature {}

/// Settings ▸ Blocklist tab.
struct BlocklistSettingsView: View {
    var body: some View { Form { Text("Blocklist settings") }.formStyle(.grouped) }
}
