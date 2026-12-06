import SwiftUI
import TorrentKit

/// Watch folder, group auto-assign rules, move-on-complete per group, speed schedule.
/// STUB — owned by the Automation agent.
@MainActor
@Observable
final class Automation: AppFeature {}

/// Settings ▸ Automation tab (also hosts NotificationSettingsSection).
struct AutomationSettingsView: View {
    var body: some View { Form { Text("Automation settings"); NotificationSettingsSection() }.formStyle(.grouped) }
}
