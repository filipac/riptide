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
    private(set) var status = "Off"
    var receiveEnabled = UserDefaults.standard.object(forKey: "sharingReceive") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(receiveEnabled, forKey: "sharingReceive")
            receiveEnabled ? startListener() : stopListener()
        }
    }
    /// How this iPad appears in the Mac's Send to menu (iPadOS doesn't give apps the device's own name).
    var deviceName = UserDefaults.standard.string(forKey: "sharingName") ?? "iPad" {
        didSet {
            UserDefaults.standard.set(deviceName, forKey: "sharingName")
            if receiveEnabled { stopListener(); startListener() }
        }
    }

    @ObservationIgnored private weak var model: PadModel?
    @ObservationIgnored private var listener: NWListener?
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
            : "From \(message.from). Once added, it copies straight from that Mac over your network.", peers: Array(peers))
        return entries.count
    }
}
