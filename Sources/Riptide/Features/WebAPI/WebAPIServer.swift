import AppKit
import SwiftUI
import TorrentKit

/// What webapi.json holds.
struct WebAPIStoredState: Codable {
    var config = WebAPIConfig()
    /// Per-torrent speed limits set through the API. libtorrent keeps them in resume data but the bridge
    /// can't read them back, so they're remembered here to report dl_limit/up_limit.
    var speedLimits: [String: WebAPISpeedLimit] = [:]

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        config = (try? c.decodeIfPresent(WebAPIConfig.self, forKey: .config)) ?? WebAPIConfig()
        speedLimits = (try? c.decodeIfPresent([String: WebAPISpeedLimit].self, forKey: .speedLimits)) ?? [:]
    }
}

/// Bytes/s, 0 = unlimited.
struct WebAPISpeedLimit: Codable, Equatable {
    var download = 0
    var upload = 0
}

/// qBittorrent-compatible Web API (WebUI API v2) for Sonarr/Radarr/Prowlarr and remote apps.
/// The HTTP server, auth and qBittorrent mapping live in TorrentKit (WebAPIRouter/WebAPIListener);
/// this class owns the settings, the listener's lifecycle and the app-side backend.
@MainActor
@Observable
final class WebAPIServer: AppFeature {
    enum Status: Equatable {
        case off
        case starting
        case running(port: Int)
        case failed(String)
    }

    private(set) var config = WebAPIConfig()
    private(set) var status: Status = .off

    @ObservationIgnored private(set) weak var model: AppModel?
    @ObservationIgnored private(set) var speedLimits: [String: WebAPISpeedLimit] = [:]
    /// Last time each torrent moved data (qBittorrent's last_activity; Sonarr's inactive-seeding check).
    @ObservationIgnored private(set) var lastActivity: [String: Date] = [:]
    @ObservationIgnored private(set) var freeSpace: Int64 = -1
    @ObservationIgnored private var store: JSONStore<WebAPIStoredState>?
    @ObservationIgnored private var listener: WebAPIListener?
    @ObservationIgnored private var router: WebAPIRouter?
    @ObservationIgnored private var listening: (port: Int, bindAll: Bool)?
    @ObservationIgnored private var reconfiguring: Task<Void, Never>?
    @ObservationIgnored private var ticks = 0

    func start(model: AppModel) {
        self.model = model
        store = JSONStore(url: model.stateDirectory.appendingPathComponent("webapi.json"))
        let saved = store?.load() ?? WebAPIStoredState()
        config = saved.config
        speedLimits = saved.speedLimits
        refreshFreeSpace()
        reconfigure()
    }

    func tick(model: AppModel) {
        let now = Date()
        for t in model.torrents where t.downloadRate > 0 || t.uploadRate > 0 { lastActivity[t.id] = now }
        ticks += 1
        if ticks % 30 == 0 { refreshFreeSpace() }
    }

    func handle(_ event: EngineEvent, model: AppModel) {
        guard case .torrentRemoved(let id) = event else { return }
        lastActivity[id] = nil
        if speedLimits.removeValue(forKey: id) != nil { save() }
    }

    func stop(model: AppModel) {
        save()
        let l = listener
        listener = nil
        Task { await l?.stop() }
    }

    // MARK: Settings

    func update(_ change: (inout WebAPIConfig) -> Void) {
        var c = config
        change(&c)
        guard c != config else { return }
        config = c
        save()
        reconfigure()
    }

    /// Hashing takes ~50 ms (PBKDF2), so it runs off the main actor.
    func setPassword(_ password: String) {
        Task {
            let hash = await Task.detached { WebAPIPasswordHash(password: password) }.value
            update { $0.password = hash }
            model?.log("Web API password changed")
        }
    }

    func clearPassword() { update { $0.password = nil } }

    func setSpeedLimits(_ ids: [String], download: Int?, upload: Int?) {
        for id in ids {
            var l = speedLimits[id] ?? WebAPISpeedLimit()
            if let download { l.download = max(0, download) }
            if let upload { l.upload = max(0, upload) }
            speedLimits[id] = l == WebAPISpeedLimit() ? nil : l
            model?.session?.setLimits(id, downloadBps: l.download, uploadBps: l.upload)
        }
        save()
    }

    /// URLs a client should use (the LAN address too when listening on all interfaces).
    var clientURLs: [String] {
        let port = String(config.port)
        var urls = ["http://127.0.0.1:\(port)"]
        if config.bindAllInterfaces {
            let snapshot = NetworkInspector.snapshot()
            if let lan = snapshot.primaryInterface.flatMap({ snapshot.ipv4(on: $0)?.address }) { urls.insert("http://\(lan):\(port)", at: 0) }
        }
        return urls
    }

    // MARK: Listener

    private func save() {
        var s = WebAPIStoredState()
        s.config = config
        s.speedLimits = speedLimits
        do { try store?.save(s) } catch { model?.log("Couldn't save Web API settings: \(error.localizedDescription)") }
    }

    private func refreshFreeSpace() {
        guard let path = model?.settings.defaultSavePath else { return }
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        freeSpace = values?.volumeAvailableCapacityForImportantUsage ?? -1
    }

    /// Applies `config`; runs serially so quick edits can't race two listeners onto one port.
    private func reconfigure() {
        let previous = reconfiguring
        reconfiguring = Task { [weak self] in
            await previous?.value
            await self?.applyConfig()
        }
    }

    private func applyConfig() async {
        let c = config
        guard c.enabled else {
            await stopListener()
            status = .off
            return
        }
        if let problem = c.listenProblem {
            await stopListener()
            status = .failed(problem)
            return
        }
        if let router, let listening, listening.port == c.port, listening.bindAll == c.bindAllInterfaces {
            await router.update(config: c)
            return
        }
        await stopListener()
        status = .starting
        let router = WebAPIRouter(config: c, backend: AppWebAPIBackend(server: self))
        let listener = WebAPIListener(onFailure: { [weak self] message in
            Task { @MainActor in self?.listenerDied(message) }
        }, handler: { await router.handle($0) })
        do {
            let port = try await listener.start(port: c.port, bind: c.bindAllInterfaces ? .allInterfaces : .loopback)
            self.listener = listener
            self.router = router
            listening = (c.port, c.bindAllInterfaces)
            status = .running(port: port)
            model?.log("Web API listening on \(c.bindAllInterfaces ? "all interfaces" : "127.0.0.1"), port \(String(port))")
        } catch {
            let message = await Self.explain(error, port: c.port)
            status = .failed(message)
            model?.log("Web API: \(message)")
        }
    }

    private func stopListener() async {
        let l = listener
        listener = nil
        router = nil
        listening = nil
        await l?.stop()
    }

    private func listenerDied(_ message: String) {
        guard case .running = status else { return }
        listener = nil
        router = nil
        listening = nil
        status = .failed(message)
        model?.log("Web API stopped: \(message)")
    }

    /// "Port 8080 is already in use by qBittorrent." (qBittorrent's WebUI defaults to 8080 too).
    private static func explain(_ error: Error, port: Int) async -> String {
        let message = WebAPIListener.describe(error, port: port)
        guard message.contains("already in use") else { return message }
        let holders = await Task.detached {
            PortOwnership.otherHolders(PortOwnership.listeners(port: port), excluding: getpid()).map(\.name)
        }.value
        guard let name = holders.first else { return message }
        return "Port \(String(port)) is already in use by \(name)."
    }
}

/// Settings ▸ Remote tab.
struct WebAPISettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var port = 8080
    @State private var username = ""
    @State private var password = ""
    @FocusState private var focus: Field?

    private enum Field { case port, username }

    var body: some View {
        let server = model.features.webAPI
        let config = server.config
        let urls = server.clientURLs
        Form {
            Section {
                Toggle("Enable Web API", isOn: Binding(get: { config.enabled }, set: { on in
                    commitFields(server)
                    server.update { $0.enabled = on }
                }))
                LabeledContent("Status") { WebAPIStatusLine(status: server.status, config: config) }
            } footer: {
                Text("Speaks qBittorrent's Web API, so Sonarr, Radarr, Prowlarr and qBittorrent remote apps can add and manage torrents. Categories are Riptide groups.")
                    .foregroundStyle(.secondary)
            }

            Section("Listening") {
                LabeledContent("Port") {
                    TextField("", value: $port, format: .number.grouping(.never))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 80)
                        .focused($focus, equals: .port)
                        .onSubmit { commitFields(server) }
                }
                Picker("Listen on", selection: Binding(get: { config.bindAllInterfaces }, set: { all in
                    server.update { $0.bindAllInterfaces = all }
                })) {
                    Text("This Mac only (127.0.0.1)").tag(false)
                    Text("All interfaces").tag(true)
                }
                if config.bindAllInterfaces {
                    Text("Other devices on your network can reach the API. A password is required.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Authentication") {
                TextField("Username", text: $username)
                    .focused($focus, equals: .username)
                    .onSubmit { commitFields(server) }
                LabeledContent("Password") {
                    HStack {
                        SecureField("", text: $password, prompt: Text(config.password == nil ? "Not set" : "Set — type to change"))
                            .labelsHidden()
                            .onSubmit { savePassword(server) }
                        Button("Save") { savePassword(server) }.disabled(password.isEmpty)
                        if config.password != nil {
                            Button("Remove") { server.clearPassword() }
                        }
                    }
                }
                Toggle("Bypass authentication for clients on this Mac", isOn: Binding(get: { config.bypassLocalhost }, set: { on in
                    server.update { $0.bypassLocalhost = on }
                }))
                Text("Only the password's salted hash is stored. Five failed logins block an address for 10 minutes.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Connect Sonarr, Radarr or Prowlarr") {
                Text("Add a **qBittorrent** download client with these values:")
                ForEach(urls, id: \.self) { url in
                    LabeledContent("URL") {
                        HStack {
                            Text(verbatim: url).textSelection(.enabled).monospaced()
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(url, forType: .string)
                            } label: { Image(systemName: "doc.on.doc") }
                                .buttonStyle(.borderless)
                                .help("Copy URL")
                        }
                    }
                }
                LabeledContent("Host") { Text(verbatim: urls.first.flatMap { URL(string: $0)?.host } ?? "127.0.0.1").textSelection(.enabled) }
                LabeledContent("Port") { Text(verbatim: String(config.port)).textSelection(.enabled) }
                LabeledContent("Username") { Text(verbatim: config.username).textSelection(.enabled) }
                LabeledContent("Category") { Text("Any name — Riptide creates a group for it").foregroundStyle(.secondary) }
                if config.bypassLocalhost && !config.bindAllInterfaces {
                    Text("With the bypass on, apps on this Mac may leave username and password empty.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            port = config.port
            username = config.username
        }
        .onChange(of: focus) { old, _ in if old != nil { commitFields(server) } }
        .onDisappear { commitFields(server) }
    }

    private func commitFields(_ server: WebAPIServer) {
        let name = username.trimmingCharacters(in: .whitespaces)
        server.update {
            $0.port = port
            if !name.isEmpty { $0.username = name }
        }
    }

    private func savePassword(_ server: WebAPIServer) {
        guard !password.isEmpty else { return }
        commitFields(server)
        server.setPassword(password)
        password = ""
    }
}

private struct WebAPIStatusLine: View {
    let status: WebAPIServer.Status
    let config: WebAPIConfig

    var body: some View {
        switch status {
        case .off:
            Label("Off", systemImage: "circle").foregroundStyle(.secondary)
        case .starting:
            Label("Starting…", systemImage: "circle.dotted").foregroundStyle(.secondary)
        case .running(let port):
            Label {
                Text(verbatim: "Running on \(config.bindAllInterfaces ? "all interfaces" : "127.0.0.1"), port \(String(port))")
            } icon: {
                Image(systemName: "circle.fill").foregroundStyle(.green)
            }
        case .failed(let message):
            Label {
                Text(message).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
    }
}
