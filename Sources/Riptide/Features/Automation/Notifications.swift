import AppKit
import SwiftUI
import TorrentKit
@preconcurrency import UserNotifications

/// macOS notifications (UNUserNotificationCenter). Posts its own (finished downloads, tracker rejections,
/// port trouble) and whatever other features send through `post(_:_:)`. Permission is asked on first
/// use or from Settings ▸ Automation.
@MainActor
@Observable
final class Notifications: AppFeature {
    private(set) var state = NotificationState()
    private(set) var authorization: UNAuthorizationStatus = .notDetermined
    /// UNUserNotificationCenter needs an app bundle (it traps in a bare `swift build` binary).
    let available = Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"

    @ObservationIgnored private var store: JSONStore<NotificationState>?
    @ObservationIgnored private var completions = CompletionTracker()
    @ObservationIgnored private var newRejections: [TrackerRejection.Item] = []
    @ObservationIgnored private var lastReport: Date?
    @ObservationIgnored private var portWasBad = false
    /// The permission request of this launch; posts wait for it so the first one isn't dropped.
    @ObservationIgnored private var permission: Task<Void, Never>?
    @ObservationIgnored private var dirty = false
    @ObservationIgnored private let delegate = NotificationDelegate()

    var enabled: Bool {
        get { state.enabled }
        set {
            state.enabled = newValue
            save()
            if newValue { requestPermission() }
        }
    }

    func isOn(_ category: NotificationCategory) -> Bool { !state.disabled.contains(category) }

    func set(_ category: NotificationCategory, on: Bool) {
        if on { state.disabled.remove(category) } else { state.disabled.insert(category) }
        save()
    }

    // MARK: Posting

    /// For other features. A no-op when notifications are off.
    func post(_ title: String, _ body: String) { post(title, body, category: .other) }

    /// `torrentID`: clicking the notification selects that torrent.
    func post(_ title: String, _ body: String, category: NotificationCategory, torrentID: String? = nil) {
        guard state.allows(category), available else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.threadIdentifier = category.rawValue
        if let torrentID { content.userInfo = ["torrent": torrentID] }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        let asked = self.permission ?? requestPermission()
        Task {
            await asked.value
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    /// On first use, from Settings and when notifications are switched on. The system prompt appears only
    /// while undecided; afterwards this returns the stored answer.
    @discardableResult
    func requestPermission() -> Task<Void, Never> {
        let task = Task {
            guard available else { return }
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            refreshAuthorization()
        }
        permission = task
        return task
    }

    func refreshAuthorization() {
        guard available else { return }
        Task {
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            if status != authorization { authorization = status }
        }
    }

    /// System Settings ▸ Notifications ▸ Riptide.
    func openSystemSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: AppFeature

    func start(model: AppModel) {
        let store = JSONStore<NotificationState>(url: model.stateDirectory.appendingPathComponent("notifications.json"))
        self.store = store
        state = store.load() ?? NotificationState()
        // The report loaded from the last session is history; only fresh checks can notify.
        lastReport = model.connectivity.report?.generated
        guard available else {
            model.log("Notifications unavailable (not running from an app bundle)")
            return
        }
        UNUserNotificationCenter.current().delegate = delegate
        refreshAuthorization()
    }

    func handle(_ event: EngineEvent, model: AppModel) {
        switch event {
        case .torrentFinished(let id) where completions.isRealCompletion(id):
            post("Download finished", model.status(id)?.name ?? id, category: .downloadFinished, torrentID: id)
        case .trackerError(let id, let url, let message):
            guard TrackerRejection.isRejection(message), state.firstRejection(of: id, reason: message) else { return }
            dirty = true
            newRejections.append(.init(torrentID: id, name: model.status(id)?.name ?? String(id.prefix(8)),
                                       host: URL(string: url)?.host ?? url, reason: message))
        case .torrentRemoved(let id):
            if state.notifiedRejections.removeValue(forKey: id) != nil { dirty = true }
        default:
            break
        }
    }

    func tick(model: AppModel) {
        completions.update(model.torrents)
        if !newRejections.isEmpty {
            for s in TrackerRejection.summarize(newRejections) {
                post(s.title, s.body, category: .trackerRejected, torrentID: s.torrentID)
            }
            newRejections = []
        }
        checkPort(model)
        if dirty { save() }
    }

    func stop(model: AppModel) {
        // Forget rejections of torrents that are gone.
        let ids = Set(model.torrents.map(\.id))
        state.notifiedRejections = state.notifiedRejections.filter { ids.contains($0.key) }
        save()
    }

    /// Notifies when a fresh connectivity check turns bad (port taken by another app, not listening),
    /// once per bad spell.
    private func checkPort(_ model: AppModel) {
        guard let generated = model.connectivity.report?.generated, generated != lastReport else { return }
        lastReport = generated
        let headline = model.connectivity.headline
        let bad = headline.level == .bad
        defer { portWasBad = bad }
        guard bad, !portWasBad else { return }
        let port = String(model.settings.peerPort)
        let body = headline.text.hasPrefix("in use")
            ? "Port \(port) is \(headline.text). Peers can't connect to Riptide."
            : "\(headline.text) on port \(port). Peers can't connect to Riptide."
        post("Incoming connections blocked", body, category: .portUnreachable)
    }

    private func save() {
        dirty = false
        try? store?.save(state)
    }

    /// Clicking a notification: bring the main window forward and select the torrent it's about.
    fileprivate static func open(torrent id: String?) {
        let model = AppModel.shared
        NSApp.activate()
        model.openMainWindowAction?()
        guard let id, model.status(id) != nil else { return }
        if !model.filteredTorrents.contains(where: { $0.id == id }) {
            model.sidebarSelection = .status(.all)
            model.searchText = ""
        }
        model.openInspector(for: [id])
    }
}

/// Shows banners while Riptide is frontmost too, and routes clicks back to the app.
private final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let torrent = response.notification.request.content.userInfo["torrent"] as? String
        DispatchQueue.main.async { MainActor.assumeIsolated { Notifications.open(torrent: torrent) } }
        completionHandler()
    }
}

/// Settings ▸ Automation ▸ Notifications.
struct NotificationSettingsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var notifications = model.features.notifications
        Section {
            Toggle("Show notifications", isOn: $notifications.enabled)
                .onAppear { notifications.refreshAuthorization() }
            ForEach(NotificationCategory.allCases, id: \.self) { category in
                Toggle(category.label, isOn: Binding(get: { notifications.isOn(category) },
                                                     set: { notifications.set(category, on: $0) }))
                    .padding(.leading, 16)
                    .disabled(!notifications.enabled)
            }
            LabeledContent("Permission") {
                HStack {
                    Text(permissionText).foregroundStyle(.secondary)
                    switch notifications.authorization {
                    case .notDetermined:
                        Button("Allow Notifications…") { notifications.requestPermission() }
                    case .denied:
                        Button("Open System Settings…") { notifications.openSystemSettings() }
                    default:
                        Button("Send Test") {
                            notifications.post("Riptide", "Notifications are working.", category: .other)
                        }
                        .disabled(!notifications.enabled)
                    }
                }
                .disabled(!notifications.available)
            }
        } header: {
            Text("Notifications")
        } footer: {
            if !notifications.available {
                Text("Notifications need the bundled Riptide.app.")
            } else {
                Text("Tracker rejections are announced once per torrent and reason; several at once are combined into one notification.")
            }
        }
    }

    private var permissionText: String {
        guard model.features.notifications.available else { return "Unavailable" }
        return switch model.features.notifications.authorization {
        case .notDetermined: "Not asked yet"
        case .denied: "Denied in System Settings"
        case .authorized: "Allowed"
        case .provisional: "Allowed quietly"
        default: "Allowed"
        }
    }
}
