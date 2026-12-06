import AppKit
import Network
import SystemConfiguration
import TorrentKit

/// Sends torrents to other Macs running Riptide on the local network and receives theirs (Bonjour
/// `_riptide._tcp`). A received torrent goes through the normal Add sheet, so nothing is added without the user;
/// once it is added (and running), it connects straight to the sender's addresses. That's how private torrents,
/// which never use local discovery, copy between your own computers at LAN speed.
@MainActor
@Observable
final class LocalSharing: AppFeature {
    struct Device: Identifiable, Hashable {
        /// The Bonjour service name: the other Mac's computer name, unique on the network.
        let id: String
        var name: String { id }
        let endpoint: NWEndpoint
    }

    static let receiveKey = "sharingReceive"  // default true
    static var receiveEnabled: Bool { UserDefaults.standard.object(forKey: receiveKey) as? Bool ?? true }

    /// Other Riptides on the network (this Mac excluded).
    private(set) var devices: [Device] = []
    private(set) var listenerStatus = "Off"
    /// Shown while sending ("Sending to …").
    private(set) var sending: String?
    /// The last successful send, for the popover's "Sent" checkmark (no alert: success needs no OK button).
    private(set) var lastSent: (device: String, at: Date)?

    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private weak var model: AppModel?
    /// Received torrents waiting to be added: id → the sender's addresses.
    @ObservationIgnored private var hints: [String: (peers: [PeerAddress], from: String, expires: Date)] = [:]
    @ObservationIgnored private let queue = DispatchQueue(label: "app.riptide.sharing")

    /// Identifies this Mac's service in the TXT record, so it doesn't list itself.
    let instanceID: String = {
        let key = "sharingInstanceID"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: key)
        return id
    }()

    var deviceName: String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? ProcessInfo.processInfo.hostName
    }

    // MARK: Lifecycle

    func start(model: AppModel) {
        self.model = model
        startBrowser()
        if Self.receiveEnabled { startListener() }
    }

    func stop(model: AppModel) {
        listener?.cancel()
        browser?.cancel()
        listener = nil
        browser = nil
    }

    func setReceiveEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.receiveKey)
        if on {
            startListener()
        } else {
            listener?.cancel()
            listener = nil
            listenerStatus = "Off"
        }
    }

    /// Received torrents connect to their sender once they're in the list and running.
    func tick(model: AppModel) {
        guard !hints.isEmpty else { return }
        let now = Date()
        let running = Dictionary(uniqueKeysWithValues: model.torrents.map { ($0.id, $0) })
        for (id, hint) in hints {
            if hint.expires < now { hints[id] = nil; continue }
            guard let t = running[id], !t.isPaused else { continue }
            for p in hint.peers { model.session?.connectPeer(id, ip: p.host, port: p.port) }
            model.rememberPeers(hint.peers.map { PeerAddress.format(ip: $0.host, port: $0.port) }, for: [id])
            model.log("Connecting \(t.name) to \(hint.from) (\(hint.peers.map(\.host).joined(separator: ", ")))")
            hints[id] = nil
        }
    }

    // MARK: Discovery

    private func startBrowser() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: ShareMessage.serviceType, domain: nil), using: .tcp)
        let own = instanceID
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            var seen = Set<String>()
            var found: [Device] = []
            for result in results {
                guard case .service(let name, _, _, _) = result.endpoint else { continue }
                if case .bonjour(let txt) = result.metadata, txt["id"] == own { continue }
                if seen.insert(name).inserted { found.append(Device(id: name, endpoint: result.endpoint)) }
            }
            found.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            Task { @MainActor in self?.devices = found }
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    private func startListener() {
        guard listener == nil else { return }
        do {
            let listener = try NWListener(using: .tcp)
            listener.service = NWListener.Service(name: deviceName, type: ShareMessage.serviceType,
                                                  txtRecord: NWTXTRecord(["id": instanceID]))
            listener.stateUpdateHandler = { [weak self] state in
                let text: String = switch state {
                case .ready: "Receiving"
                case .failed(let e): "Failed: \(e.localizedDescription)"
                case .waiting(let e): "Waiting: \(e.localizedDescription)"
                default: "Starting"
                }
                Task { @MainActor in self?.listenerStatus = text }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            listenerStatus = "Failed: \(error.localizedDescription)"
        }
    }

    // MARK: Receiving

    private func accept(_ connection: NWConnection) {
        // Only computers on this network (private / link-local addresses, or our own subnets).
        guard let remote = ShareTransport.host(of: connection.endpoint),
              LocalNetwork.isOnLink(remote, addresses: NetworkInspector.snapshot().addresses) else {
            model?.log("Refused a share connection from \(ShareTransport.host(of: connection.endpoint) ?? "?"): not on the local network")
            connection.cancel()
            return
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 30) { connection.cancel() }
        ShareTransport.readFrame(connection) { [weak self] result in
            Task { @MainActor in
                var reply = ShareReply(received: 0)
                switch result.flatMap({ body in Result { try ShareMessage.decode(body) } }) {
                case .success(let message): reply.received = self?.receive(message) ?? 0
                case .failure(let error): reply.error = error.localizedDescription
                }
                ShareTransport.reply(reply, on: connection)
            }
        }
    }

    /// Saves the .torrent files and shows them in the Add sheet; remembers the sender's addresses for each.
    private func receive(_ message: ShareMessage) -> Int {
        guard let model, message.instance != instanceID else { return 0 }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Riptide/Received/\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Addresses only (no host names: a received message shouldn't make us look anything up), at most a few.
        let peers = message.peers.prefix(6).compactMap { PeerAddress($0, defaultPort: model.settings.peerPort) }.filter(\.isIP)
        var urls: [URL] = []
        for (i, item) in message.torrents.enumerated() {
            if let magnet = item.magnet, magnet.hasPrefix("magnet:"), let url = URL(string: magnet) {
                urls.append(url)
                continue
            }
            let url = dir.appendingPathComponent("\(i)-\(ShareTransport.fileName(item.name)).torrent")
            guard let data = item.torrent, (try? data.write(to: url)) != nil, let info = try? TorrentSession.readTorrentInfo(url) else { continue }
            urls.append(url)
            if !peers.isEmpty { hints[info.id] = (peers, message.from, Date().addingTimeInterval(3600)) }
        }
        guard !urls.isEmpty else { return 0 }
        model.log("Received \(urls.count) torrent(s) from \(message.from)")
        DockVisibility.showApp()
        model.openMainWindowAction?()
        model.open(urls, note: peers.isEmpty
            ? "Sent from \(message.from), to download on this Mac."
            : "From \(message.from). Once added, Riptide connects straight to that Mac, so it copies at local network speed.")
        return urls.count
    }

    // MARK: Sending

    /// Torrents in the list: their .torrent files plus this Mac's addresses, so the receiver copies from us.
    func send(_ ids: [String], to device: Device) {
        guard let model, let session = model.session else { return }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("riptide-send-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        var items: [ShareMessage.Item] = []
        var skipped: [String] = []
        for id in ids {
            let name = model.status(id)?.name ?? id
            let url = tmp.appendingPathComponent("\(id).torrent")
            do {
                try session.saveTorrentFile(id, to: url)
                items.append(.init(name: name, torrent: try Data(contentsOf: url)))
            } catch {
                skipped.append("\(name) (\(error.localizedDescription))")
            }
        }
        deliver(items, peers: model.localPeerAddresses(), skipped: skipped, to: device)
    }

    /// From the Add sheet ("Download on ▸ another Mac"): .torrent files and magnet links that aren't in this
    /// Mac's list. No peer addresses: this Mac doesn't have the data, the other one downloads from the swarm.
    func send(files: [(name: String, url: URL)], magnets: [String], to device: Device) {
        var items: [ShareMessage.Item] = []
        var skipped: [String] = []
        for f in files {
            if let data = try? Data(contentsOf: f.url) { items.append(.init(name: f.name, torrent: data)) } else { skipped.append(f.name) }
        }
        for link in magnets {
            let name = URLComponents(string: link)?.queryItems?.first { $0.name == "dn" }?.value ?? "Magnet link"
            items.append(.init(name: name, magnet: link))
        }
        deliver(items, peers: [], skipped: skipped, to: device)
    }

    private func deliver(_ items: [ShareMessage.Item], peers: [String], skipped: [String], to device: Device) {
        guard let model, sending == nil else { return }
        guard !items.isEmpty else {
            model.errorMessage = "Nothing to send: \(skipped.joined(separator: "; "))."
            return
        }
        let message = ShareMessage(from: deviceName, instance: instanceID, peers: peers, torrents: items)
        sending = device.name
        let queue = queue
        Task {
            let result = await ShareTransport.deliver(message, to: device.endpoint, queue: queue)
            sending = nil
            switch result {
            case .success(let reply) where reply.error == nil:
                model.log("Sent \(items.count) torrent(s) to \(device.name)" + (skipped.isEmpty ? "" : "; skipped \(skipped.joined(separator: "; "))"))
                lastSent = (device.name, Date())
                if !skipped.isEmpty { model.errorMessage = "Sent to \(device.name), except: \(skipped.joined(separator: "; "))." }
            case .success(let reply):
                model.errorMessage = "\(device.name) didn't accept the torrents: \(reply.error ?? "unknown error")"
            case .failure(let error):
                model.errorMessage = "Couldn't send to \(device.name): \(error.localizedDescription)"
            }
        }
    }
}
