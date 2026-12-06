import AppKit
import SwiftUI
import TorrentKit
import UniformTypeIdentifiers

struct SettingsView: View {
    @AppStorage("settingsTab") private var tab = "general"

    var body: some View {
        TabView(selection: $tab) {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }.tag("general")
            TransferSettings().tabItem { Label("Transfers", systemImage: "list.number") }.tag("transfers")
            SpeedSettings().tabItem { Label("Speed & Limits", systemImage: "speedometer") }.tag("speed")
            NetworkSettings().tabItem { Label("Network", systemImage: "network") }.tag("network")
            IdentitySettings().tabItem { Label("Identity", systemImage: "person.text.rectangle") }.tag("identity")
            // Feature modules (Features/*).
            TrackerSettingsView().tabItem { Label("Trackers", systemImage: "antenna.radiowaves.left.and.right") }.tag("trackers")
            AutomationSettingsView().tabItem { Label("Automation", systemImage: "gearshape.2") }.tag("automation")
            RSSSettingsView().tabItem { Label("RSS", systemImage: "dot.radiowaves.up.forward") }.tag("rss")
            WebAPISettingsView().tabItem { Label("Remote", systemImage: "network.badge.shield.half.filled") }.tag("remote")
            BlocklistSettingsView().tabItem { Label("Blocklist", systemImage: "hand.raised") }.tag("blocklist")
        }
        .frame(width: 860, height: 720)
    }
}

/// Integer field that commits on Enter / focus loss.
private struct NumberField: View {
    let title: String
    @Binding var value: Int
    var suffix = ""
    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 4) {
                TextField("", value: $value, format: .number.grouping(.never))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                if !suffix.isEmpty { Text(suffix).foregroundStyle(.secondary) }
            }
        }
    }
}

/// "[x] Title [ value ] suffix" — a limit that is off unless enabled.
private struct OptionalLimit: View {
    let title: String
    @Binding var enabled: Bool
    @Binding var value: Int
    var suffix = ""
    var body: some View {
        HStack {
            Toggle(title, isOn: $enabled)
            Spacer()
            TextField("", value: $value, format: .number.grouping(.never))
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .frame(width: 80)
                .disabled(!enabled)
            Text(suffix).foregroundStyle(.secondary).frame(width: 60, alignment: .leading)
        }
    }
}

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model
    @State private var defaultsMessage: String?

    var body: some View {
        @Bindable var model = model
        Form {
            AppearanceSettingsSection()
            Section("Downloads") {
                LabeledContent("Default folder") {
                    HStack {
                        Text(model.settings.defaultSavePath).lineLimit(1).truncationMode(.middle)
                        Button("Choose…") {
                            if let url = Panels.chooseFolder(title: "Default download folder", start: model.settings.defaultSavePath) {
                                model.settings.defaultSavePath = url.path
                            }
                        }
                    }
                }
                Toggle("Start transfers when added", isOn: $model.settings.startWhenAdded)
                Text("Groups can override the folder (right-click a group ▸ Edit Group).").font(.caption).foregroundStyle(.secondary)
            }
            MenuBarSettingsSection()
            SharingSettingsSection()
            Section("Default app") {
                Button("Open magnet links and .torrent files with Riptide") { makeDefault() }
                if let defaultsMessage { Text(defaultsMessage).font(.caption).foregroundStyle(.secondary) }
            }
            Section("Migration") {
                Button("Import from Transmission…") { model.showTransmissionImport = true }
            }
            Section("Engine") {
                LabeledContent("libtorrent", value: TorrentSession.libtorrentVersion)
                LabeledContent("Open-file limit", value: "\(model.openFileLimit)")
                LabeledContent("State folder") {
                    Button(model.stateDirectory.path) { NSWorkspace.shared.open(model.stateDirectory) }.buttonStyle(.link)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func makeDefault() {
        let app = Bundle.main.bundleURL
        guard app.pathExtension == "app" else {
            defaultsMessage = "Run the bundled Riptide.app to register it as the default."
            return
        }
        Task {
            var problems: [String] = []
            do { try await NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "magnet") }
            catch { problems.append("magnet: \(error.localizedDescription)") }
            if let type = UTType(filenameExtension: "torrent") {
                do { try await NSWorkspace.shared.setDefaultApplication(at: app, toOpen: type) }
                catch { problems.append(".torrent: \(error.localizedDescription)") }
            }
            defaultsMessage = problems.isEmpty ? "Riptide now opens magnet links and .torrent files." : problems.joined(separator: "\n")
        }
    }
}

private struct TransferSettings: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                OptionalLimit(title: "Download queue: active downloads", enabled: $model.settings.downloadQueueEnabled,
                              value: $model.settings.downloadQueueSize, suffix: "torrents")
                OptionalLimit(title: "Seed queue: active seeds", enabled: $model.settings.seedQueueEnabled,
                              value: $model.settings.seedQueueSize, suffix: "torrents")
                OptionalLimit(title: "Ignore stalled torrents after", enabled: $model.settings.ignoreStalledTorrents,
                              value: $model.settings.stalledMinutes, suffix: "minutes")
                OptionalLimit(title: "Max active torrents in total", enabled: $model.settings.maxActiveTorrentsEnabled,
                              value: $model.settings.maxActiveTorrents, suffix: "torrents")
            } header: {
                Text("Queue")
            } footer: {
                Text("Queued torrents start when a slot frees up. Stalled torrents (no traffic) don't take a slot. Force Start bypasses the queue. With the seed queue off, every finished torrent seeds.")
            }
            Section {
                Toggle("Mark torrents without the private flag as public when adding", isOn: $model.settings.publicByDefault)
            } header: {
                Text("Public torrents")
            } footer: {
                Text("A public torrent stops as soon as its download completes and never seeds. The Add sheet pre-checks it for non-private torrents when this is on; magnet links count as non-private. Change it per torrent in the inspector or the context menu.")
            }
            Section("Seeding limits") {
                HStack {
                    Toggle("Stop seeding at ratio", isOn: $model.settings.ratioLimitEnabled)
                    Spacer()
                    TextField("", value: $model.settings.ratioLimit, format: .number.precision(.fractionLength(2)))
                        .labelsHidden().multilineTextAlignment(.trailing).frame(width: 80)
                        .disabled(!model.settings.ratioLimitEnabled)
                    Text("").frame(width: 60)
                }
                OptionalLimit(title: "Stop seeding when idle for", enabled: $model.settings.idleLimitEnabled,
                              value: $model.settings.idleLimitMinutes, suffix: "minutes")
                Text("Torrents can override these in the inspector.").font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Picker("Recently Downloaded shows", selection: $model.settings.recentDownloadsHours) {
                    ForEach(RecentWindow.choices, id: \.self) { Text("the last " + RecentWindow.label($0)).tag($0) }
                }
            } header: {
                Text("Sidebar")
            } footer: {
                Text("Torrents that finished downloading in that window. Torrents imported from Transmission keep their original finish date.")
            }
        }
        .formStyle(.grouped)
    }
}

private struct SpeedSettings: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var model = model
        Form {
            Section("Bandwidth") {
                OptionalLimit(title: "Download limit", enabled: $model.settings.downloadLimitEnabled,
                              value: $model.settings.downloadLimitKBps, suffix: "KB/s")
                OptionalLimit(title: "Upload limit", enabled: $model.settings.uploadLimitEnabled,
                              value: $model.settings.uploadLimitKBps, suffix: "KB/s")
            }
            Section {
                Toggle("Prioritize downloads", isOn: $model.settings.prioritizeDownloads)
                NumberField(title: "Upload cap while downloading", value: $model.settings.prioritizedUploadKBps, suffix: "KB/s")
                    .disabled(!model.settings.prioritizeDownloads)
            } header: {
                Text("Prioritize downloads")
            } footer: {
                Text("On a shared or asymmetric connection a saturated upload slows downloads. While a torrent is downloading (data in the last 30 s), uploads are capped; full upload speed returns when downloads finish or stall.\(model.downloadPriorityActive ? " Active now." : "")")
            }
            Section {
                NumberField(title: "Other torrents share", value: $model.settings.priorityUploadOthersKBps, suffix: "KB/s")
            } header: {
                Text("Priority upload")
            } footer: {
                Text("Mark a torrent Priority Upload (right-click or inspector), e.g. to copy it to another computer. While it uploads (data in the last 30 s), all other torrents share this upload budget, and it isn't held back by Prioritize downloads. Peers on your local network (private IPv4 and local IPv6 addresses) are never rate limited; private torrents can't discover them, so use Add Peer… with the other computer's address.\(model.uploadPriorityActive ? " Active now." : "")")
            }
            Section {
                Toggle("Cap internet uploads while uploading on the local network", isOn: $model.settings.lanUploadFirst)
                NumberField(title: "Internet upload cap", value: $model.settings.lanInternetUploadKBps, suffix: "KB/s")
                    .disabled(!model.settings.lanUploadFirst)
            } header: {
                Text("Local network first")
            } footer: {
                Text("While any torrent uploads to a computer on your network (private IPv4 such as 192.168.x.x, or local IPv6), uploads to internet peers are capped so the local copy gets the bandwidth and the disk. Local peers are never rate limited. The cap lifts 30 s after the local upload stops.\(model.lanUploadActive ? " Active now." : "")")
            }
            Section("Alternative speed (turtle)") {
                Toggle("Use alternative limits now", isOn: $model.settings.altSpeedEnabled)
                NumberField(title: "Download", value: $model.settings.altDownloadKBps, suffix: "KB/s")
                NumberField(title: "Upload", value: $model.settings.altUploadKBps, suffix: "KB/s")
            }
            Section {
                OptionalLimit(title: "Maximum connections (global)", enabled: $model.settings.globalMaxConnectionsEnabled,
                              value: $model.settings.globalMaxConnections, suffix: "peers")
                OptionalLimit(title: "Maximum connections per torrent", enabled: $model.settings.perTorrentMaxConnectionsEnabled,
                              value: $model.settings.perTorrentMaxConnections, suffix: "peers")
                OptionalLimit(title: "Upload slots (global)", enabled: $model.settings.globalUploadSlotsEnabled,
                              value: $model.settings.globalUploadSlots, suffix: "slots")
                OptionalLimit(title: "Upload slots per torrent", enabled: $model.settings.perTorrentUploadSlotsEnabled,
                              value: $model.settings.perTorrentUploadSlots, suffix: "slots")
            } header: {
                Text("Connections")
            } footer: {
                Text("Off means unlimited. Without a global upload-slot limit, libtorrent's rate-based choker opens as many slots as your upload can feed. Effective ceiling: \(max(200, model.openFileLimit * 8 / 10)) connections (open-file limit \(model.openFileLimit)).")
            }
            Section {
                Picker("Performance profile", selection: $model.settings.performance) {
                    ForEach(PerformanceProfile.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            } footer: {
                Text("Maximum throughput: large send buffers, more disk and hashing threads, faster connection ramp-up, fastest-upload seed choking, announce every torrent to all trackers, DHT and LSD.")
            }
        }
        .formStyle(.grouped)
    }
}

private struct NetworkSettings: View {
    @Environment(AppModel.self) private var model
    @State private var portText = ""

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Peer port") {
                HStack {
                    TextField("Port", text: $portText)
                        .frame(width: 90)
                        .onSubmit(applyPort)
                    Button("Apply", action: applyPort).disabled(Int(portText) == model.settings.peerPort || !validPort)
                    Button("Random Free Port") {
                        let p = PortPicker.freePort()
                        portText = String(p)
                        model.settings.peerPort = p
                    }
                    Spacer()
                    Button("Retry Listening") { model.retryListening() }
                }
                if !validPort { Text("Enter a port between 1024 and 65535.").font(.caption).foregroundStyle(.red) }
                Toggle("Map the port on the router automatically (UPnP / NAT-PMP)", isOn: $model.settings.portMappingEnabled)
                Picker("IPv6", selection: $model.settings.ipv6Mode) {
                    ForEach(IPv6ListenMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker("Network interface", selection: $model.settings.networkInterface) {
                    Text("Automatic (\(primaryName))").tag(String?.none)
                    Text("All interfaces").tag(String?.some(EngineSettings.allInterfaces))
                    ForEach(model.connectivity.snapshot?.candidateInterfaces ?? [], id: \.self) { iface in
                        Text(model.connectivity.snapshot?.displayName(iface) ?? iface).tag(String?.some(iface))
                    }
                }
                Text("Bind to: \(model.appliedListen.replacingOccurrences(of: ",", with: ", ")). Follows address and prefix changes automatically. With all interfaces, libtorrent announces to trackers once per local address.")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            RouterSection()
            Section {
                ConnectivityView()
            }
            Section("Protocol") {
                Toggle("DHT (trackerless peer discovery)", isOn: $model.settings.dhtEnabled)
                Toggle("Local peer discovery", isOn: $model.settings.lsdEnabled)
                Toggle("µTP", isOn: $model.settings.utpEnabled)
                Picker("Encryption", selection: $model.settings.encryption) {
                    ForEach(EncryptionMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(item: Binding(get: { model.router.pending }, set: { model.router.pending = $0 })) { change in
            RouterChangeSheet(change: change)
        }
        .onAppear { portText = String(model.settings.peerPort) }
        .onChange(of: model.settings.peerPort) { portText = String(model.settings.peerPort) }
    }

    private var primaryName: String {
        guard let snap = model.connectivity.snapshot, let p = snap.primaryInterface else { return "default route" }
        return snap.displayName(p)
    }

    private var validPort: Bool { Int(portText).map { (1024...65535).contains($0) } ?? false }

    private func applyPort() {
        guard validPort, let p = Int(portText), p != model.settings.peerPort else { return }
        model.settings.peerPort = p
    }
}

private struct IdentitySettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let identity = model.settings.identity
        Form {
            Section {
                Picker("Present as", selection: Binding(
                    get: { identity.presetID },
                    set: { id in
                        if let p = ClientIdentity.preset(id: id) { model.settings.identity = p.identity }
                        else { model.settings.identity.presetID = ClientIdentity.customID }
                    })) {
                    ForEach(ClientIdentity.presets) { p in Text(p.title).tag(p.id) }
                    Divider()
                    Text("Custom").tag(ClientIdentity.customID)
                }
                if let p = ClientIdentity.preset(id: identity.presetID), !p.note.isEmpty {
                    Label(p.note, systemImage: p.sameEngine ? "checkmark.seal" : "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(p.sameEngine ? Color.secondary : Color.orange)
                }
                TextField("User agent", text: Binding(
                    get: { identity.userAgent },
                    set: { model.settings.identity.userAgent = $0; model.settings.identity.presetID = ClientIdentity.customID }))
                TextField("Peer ID prefix", text: Binding(
                    get: { identity.peerFingerprint },
                    set: { model.settings.identity.peerFingerprint = $0; model.settings.identity.presetID = ClientIdentity.customID }))
                ForEach(identity.validationErrors, id: \.self) { Text($0).foregroundStyle(.red).font(.caption) }
                Toggle("Show as Riptide to devices on your network", isOn: $model.settings.riptideOnLAN)
            } header: {
                Text("Client identity")
            } footer: {
                Text("Peers on your local network (your other Macs and iPad) see Riptide and its version as the client name. Trackers and internet peers still see the identity above; the peer ID keeps its prefix either way.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("What trackers and peers see") {
                LabeledContent("HTTP User-Agent") { Text(identity.userAgent).font(.system(.body, design: .monospaced)).textSelection(.enabled) }
                LabeledContent("Peer ID") { Text(identity.samplePeerID).font(.system(.body, design: .monospaced)).textSelection(.enabled) }
                LabeledContent("Handshake client") { Text(identity.userAgent).font(.system(.body, design: .monospaced)) }
                if let lan = model.settings.lanClientName(appVersion: AppModel.appVersion) {
                    LabeledContent("Handshake client (local network)") { Text(lan).font(.system(.body, design: .monospaced)) }
                }
                LabeledContent("Engine") { Text("libtorrent \(TorrentSession.libtorrentVersion)") }
                Text("qBittorrent is itself built on libtorrent, so with a qBittorrent preset the announce parameters and protocol behaviour match too — not just the strings. Check your tracker's rules: some private trackers ban client spoofing.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// Settings ▸ Network ▸ Router: SSH access to an EdgeRouter to keep the IPv6 rule and IPv4 forward right.
private struct RouterSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let router = model.router
        Section {
            LabeledContent("Router") {
                HStack {
                    TextField("", text: Binding(get: { model.settings.routerHost ?? "" },
                                                set: { model.settings.routerHost = $0.isEmpty ? nil : $0 }),
                              prompt: Text(NetworkInspector.defaultGateway() ?? "192.168.1.1"))
                        .frame(width: 140)
                    TextField("", text: $model.settings.routerUser, prompt: Text("user")).frame(width: 80)
                    TextField("", value: $model.settings.routerPort, format: .number.grouping(.never)).frame(width: 50)
                    Button("Test Connection") { Task { await router.testConnection(model) } }
                        .disabled(router.isBusy)
                }
            }
            if let text = router.statusText {
                HStack(spacing: 6) {
                    if router.isBusy { ProgressView().controlSize(.small) }
                    Text(text).font(.caption).foregroundStyle(statusColor(router.status)).textSelection(.enabled)
                }
            }
            LabeledContent("IPv6 ruleset") {
                TextField("", text: $model.settings.edgeRouterRuleset).frame(width: 140)
            }
            if router.config != nil {
                LabeledContent("IPv6 rule for port \(String(model.settings.peerPort))") {
                    HStack {
                        Text(ipv6Summary).font(.caption).foregroundStyle(router.ipv6RuleIsCurrent(model) ? .green : .orange)
                            .multilineTextAlignment(.trailing)
                        Button(router.peerRule(model) == nil ? "Create…" : "Update…") {
                            Task { await router.prepare(.ipv6, model) }
                        }
                        .disabled(router.isBusy)
                    }
                }
                LabeledContent("IPv4 port forward") {
                    HStack {
                        Text(forwardSummary).font(.caption).foregroundStyle(forwardIsCurrent ? .green : .orange)
                            .multilineTextAlignment(.trailing)
                        if !forwardIsCurrent {
                            Button(router.config?.peerForward(port: model.settings.peerPort) == nil ? "Add…" : "Update…") {
                                Task { await router.prepare(.forward, model) }
                            }
                            .disabled(router.isBusy)
                        }
                    }
                }
            }
            Toggle("Update the IPv6 rule automatically when the stable address changes", isOn: $model.settings.routerAutoFixIPv6)
        } header: {
            Text("Router (EdgeRouter over SSH)")
        } footer: {
            Text("Uses your SSH key and ~/.ssh/config (the router's host key is trusted on first connection). Changes are previewed and only applied after you confirm, then committed and saved on the router.")
        }
    }

    private var ipv6Summary: String {
        let r = model.router
        guard let rule = r.peerRule(model) else { return "No rule allows this port" }
        let name = "Rule \(rule.number)" + (rule.description.map { " (\($0))" } ?? "")
        guard let dest = rule.destinationAddress else { return "\(name): any address ✓" }
        return r.ipv6RuleIsCurrent(model) ? "\(name) → current address ✓" : "\(name) → \(dest) (old address)"
    }

    private var forwardIsCurrent: Bool {
        guard let f = model.router.config?.peerForward(port: model.settings.peerPort) else { return false }
        return f.forwardAddress == model.router.currentLANv4(model)
    }

    private var forwardSummary: String {
        guard let f = model.router.config?.peerForward(port: model.settings.peerPort) else { return "None (relies on UPnP / NAT-PMP)" }
        let name = "Rule \(f.number)" + (f.description.map { " (\($0))" } ?? "")
        return forwardIsCurrent ? "\(name) → this Mac ✓" : "\(name) → \(f.forwardAddress ?? "?")"
    }

    private func statusColor(_ s: RouterManager.Status) -> Color {
        switch s {
        case .failed: .red
        case .ok: .green
        default: .secondary
        }
    }
}

/// Preview of the EdgeOS commands; nothing runs until Apply.
struct RouterChangeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let change: RouterManager.Change

    var body: some View {
        @Bindable var router = model.router
        VStack(alignment: .leading, spacing: 12) {
            Text(change.title).font(.headline)
            Text(change.explanation).fixedSize(horizontal: false, vertical: true)
            if change.kind == .ipv6 {
                Picker("", selection: $router.ipv6Mode) {
                    ForEach(RouterManager.IPv6Mode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .onChange(of: router.ipv6Mode) { router.replan(model) }
                if router.ipv6Mode == .pointAtCurrent {
                    Toggle("Also update other rules that pointed at the same old address", isOn: $router.includeLinkedRules)
                        .onChange(of: router.includeLinkedRules) { router.replan(model) }
                }
            }
            Text("Commands to run on \(router.host(model)) (then commit and save):").font(.caption)
            CommandBlock(text: (router.pending ?? change).commands.joined(separator: "\n"))
            if let text = router.statusText, !router.isBusy, case .failed = router.status {
                Text(text).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                if router.isBusy { ProgressView().controlSize(.small); Text(router.statusText ?? "").font(.caption) }
                Spacer()
                Button("Cancel", role: .cancel) { router.pending = nil; dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Apply on Router") {
                    let current = router.pending ?? change
                    Task { if await router.apply(current, model) { dismiss() } }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(router.isBusy)
            }
        }
        .padding(20)
        .frame(width: 600)
    }
}

/// Choices for the "Recently Downloaded" window, in hours.
enum RecentWindow {
    static let choices = [6, 12, 24, 48, 72, 168, 336, 720]
    static func label(_ hours: Int) -> String {
        switch hours {
        case ..<24: "\(hours) hours"
        case 24: "24 hours"
        case 168: "week"
        case 336: "2 weeks"
        case 720: "30 days"
        default: hours % 24 == 0 ? "\(hours / 24) days" : "\(hours) hours"
        }
    }
}
