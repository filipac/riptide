import SwiftUI
import TorrentKit

/// macOS notifications. Other features call `post(_:_:)`. STUB — owned by the Automation agent.
@MainActor
@Observable
final class Notifications: AppFeature {
    func post(_ title: String, _ body: String) {}
}

struct NotificationSettingsSection: View {
    var body: some View { EmptyView() }
}
