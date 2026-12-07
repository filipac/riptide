import Foundation
import Network
import Observation
import TorrentKit

/// Receives torrents from Macs (and other iPads) running Riptide: the same Bonjour `_riptide._tcp` service and
/// wire format as the Mac app (TorrentKit ShareMessage / ShareTransport). Received torrents go through the Add
/// sheet; when the sender has the data, the iPad connects straight to it once the torrent is added.
@MainActor
@Observable
final class PadSharing {
    struct Device: Identifiable, Hashable {
        let id: String  // Bonjour service name: the Mac's computer name
        var name: String { id }
        let endpoint: NWEndpoint
    }

    private(set) var status = "Off"
    /// Macs (and other iPads) running Riptide on this network.
    private(set) var devices: [Device] = []
    private(set) var sending: String?
    var receiveEnabled = UserDefaults.standard.object(forKey: "sharingReceive") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(receiveEnabled, forKey: "sharingReceive")
            receiveEnabled ? startListener() : stopListener()
        }
    }
    /// How this iPad / iPhone appears in the Mac's Send to menu (iOS doesn't give apps the device's own name).
    var deviceName = UserDefaults.standard.string(forKey: "sharingName") ?? ThisDevice.model {
        didSet {
            UserDefaults.standard.set(deviceName, forKey: "sharingName")
            if receiveEnabled { stopListener(); startListener() }
        }
    }

    @ObservationIgnored private weak var model: PadModel?
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private let queue = DispatchQueue(label: "app.riptide.pad.sharing")
    let instanceID: String = {
        let key = "sharingInstanceID"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: key)
        return id
    }()

    func start(model: PadModel) {
        self.model = model
        if receiveEnabled { startListener() }
        startBrowser()
    }

    private func startBrowser() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: ShareMessage.serviceType, domain: nil), using: .tcp)
        let own = instanceID
        b.browseResultsChangedHandler = { [weak self] results, _ in
            var seen = Set<String>()
            var found: [Device] = []
            for r in results {
                guard case .service(let name, _, _, _) = r.endpoint else { continue }
                if case .bonjour(let txt) = r.metadata, txt["id"] == own { continue }
                if seen.insert(name).inserted { found.append(Device(id: name, endpoint: r.endpoint)) }
            }
            found.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            Task { @MainActor in self?.devices = found }
        }
        b.start(queue: queue)
        browser = b
    }

    // MARK: Sending

    /// Torrents in the list: their .torrent files plus this iPad's address, so the Mac copies from it.
    func send(_ ids: [String], to device: Device) {
        guard let model, let session = model.session else { return }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("send-\(UUID().uuidString)")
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
        deliver(items, peers: localPeerAddresses(), skipped: skipped, to: device)
    }

    /// From the Add sheet ("Download on ▸ a Mac"): torrents this iPad doesn't have.
    func send(files: [(name: String, url: URL)], magnets: [String], to device: Device) {
        var items: [ShareMessage.Item] = []
        for f in files { if let data = try? Data(contentsOf: f.url) { items.append(.init(name: f.name, torrent: data)) } }
        for link in magnets {
            let name = URLComponents(string: link)?.queryItems?.first { $0.name == "dn" }?.value ?? "Magnet link"
            items.append(.init(name: name, magnet: link))
        }
        deliver(items, peers: [], skipped: [], to: device)
    }

    /// Where the Mac can reach this iPad's peer port (Wi-Fi IPv4 first).
    private func localPeerAddresses() -> [String] {
        guard let model else { return [] }
        let port = String(model.settings.peerPort)
        let addresses = NetworkInspector.snapshot().addresses.filter { $0.interface == "en0" }
        let v4 = addresses.filter(\.isUsableIPv4).map { "\($0.address):\(port)" }
        let v6 = addresses.filter(\.isGlobalIPv6).map { "[\($0.address)]:\(port)" }
        return v4.isEmpty ? Array(v6.prefix(1)) : v4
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
                model.showToast("Sent to \(device.name)")
                if !skipped.isEmpty { model.errorMessage = "Sent to \(device.name), except: \(skipped.joined(separator: "; "))." }
            case .success(let reply):
                model.errorMessage = "\(device.name) didn't accept it: \(reply.error ?? "unknown error")"
            case .failure(let error):
                model.errorMessage = "Couldn't send to \(device.name): \(error.localizedDescription)"
            }
        }
    }

    private func startListener() {
        guard listener == nil else { return }
        do {
            let l = try NWListener(using: .tcp)
            l.service = NWListener.Service(name: deviceName, type: ShareMessage.serviceType, txtRecord: NWTXTRecord(["id": instanceID]))
            l.stateUpdateHandler = { [weak self] state in
                let text: String = switch state {
                case .ready: "Receiving"
                case .failed(let e): "Failed: \(e.localizedDescription)"
                case .waiting(let e): "Waiting: \(e.localizedDescription)"
                default: "Starting"
                }
                Task { @MainActor in self?.status = text }
            }
            l.newConnectionHandler = { [weak self] c in Task { @MainActor in self?.accept(c) } }
            l.start(queue: queue)
            listener = l
        } catch {
            status = "Failed: \(error.localizedDescription)"
        }
    }

    private func stopListener() {
        listener?.cancel()
        listener = nil
        status = "Off"
    }

    private func accept(_ connection: NWConnection) {
        guard let remote = ShareTransport.host(of: connection.endpoint),
              LocalNetwork.isOnLink(remote, addresses: NetworkInspector.snapshot().addresses) else {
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

    private func receive(_ message: ShareMessage) -> Int {
        guard let model, message.instance != instanceID else { return 0 }
        let dir = model.stateDirectory.appendingPathComponent("Incoming/\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let peers = message.peers.prefix(6).compactMap { PeerAddress($0, defaultPort: model.settings.peerPort) }.filter(\.isIP)
        var entries: [PadPendingAdd.Entry] = []
        for (i, item) in message.torrents.enumerated() {
            if let link = item.magnet, link.hasPrefix("magnet:") {
                entries.append(model.magnetEntry(link))
                continue
            }
            let url = dir.appendingPathComponent("\(i)-\(ShareTransport.fileName(item.name)).torrent")
            guard let data = item.torrent, (try? data.write(to: url)) != nil, let entry = try? model.fileEntry(url) else { continue }
            entries.append(entry)
        }
        guard !entries.isEmpty else { return 0 }
        model.queueAdd(entries, note: peers.isEmpty
            ? "Sent from \(message.from)."
            : "From \(message.from). Once added, it copies straight from that Mac over your network.", peers: Array(peers),
            from: message.from)
        return entries.count
    }
}
