import AppKit
import Foundation
import Network
import Observation
import SystemConfiguration
import TorrentKit

/// Runs the reachability diagnostics: who owns the peer port, which addresses Riptide
/// listens on, router mapping, and external TCP checks per address. Rechecks on launch,
/// wake, network changes, port changes and on demand.
@MainActor
@Observable
final class ConnectivityMonitor {
    enum Reason: String {
        case launch, wake, networkChange, portChange, listenFailure, mappingChanged, manual, periodic
    }

    private(set) var report: ConnectivityReport?
    private(set) var isChecking = false
    private(set) var lastReason: Reason?
    private(set) var snapshot: NetworkSnapshot?
    private(set) var memory: ConnectivityMemory

    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var periodic: Timer?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var lastPathSignature = ""
    @ObservationIgnored private let checker: PortChecking = TransmissionPortChecker()
    @ObservationIgnored private var store: JSONStore<ConnectivityMemory>?
    @ObservationIgnored private var addressWatcher: SCDynamicStore?
    @ObservationIgnored private var lastAddressSignature = ""
    @ObservationIgnored private var lastRemapRetry = Date.distantPast

    init() {
        memory = ConnectivityMemory()
    }

    func start(model: AppModel) {
        self.model = model
        let store = JSONStore<ConnectivityMemory>(url: model.stateDirectory.appendingPathComponent("connectivity.json"))
        self.store = store
        memory = store.load() ?? ConnectivityMemory()
        report = memory.lastReport
        snapshot = NetworkInspector.snapshot()

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let signature = path.availableInterfaces.map(\.name).joined(separator: ",") + "|\(path.status)"
            Task { @MainActor in AppModel.shared.connectivity.pathChanged(signature) }
        }
        monitor.start(queue: DispatchQueue(label: "riptide.path"))
        pathMonitor = monitor

        watchAddresses()

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppModel.shared.connectivity.schedule(.wake, after: 8) }
        }
        periodic = Timer.scheduledTimer(withTimeInterval: 30 * 60, repeats: true) { _ in
            MainActor.assumeIsolated { AppModel.shared.connectivity.schedule(.periodic, after: 0) }
        }
        schedule(.launch, after: 4)
    }

    /// NWPathMonitor reports interfaces coming and going, but not a new IPv6 prefix on the same
    /// interface. configd's per-interface IPv4/IPv6 keys change for both, so watch those too.
    private func watchAddresses() {
        lastAddressSignature = Self.addressSignature()
        guard let store = SCDynamicStoreCreate(nil, "Riptide.addresses" as CFString, { _, _, _ in
            MainActor.assumeIsolated { AppModel.shared.connectivity.addressesMayHaveChanged() }
        }, nil) else { return }
        let patterns = ["State:/Network/Interface/[^/]+/IPv6", "State:/Network/Interface/[^/]+/IPv4",
                        "State:/Network/Global/IPv4", "State:/Network/Global/IPv6"] as CFArray
        SCDynamicStoreSetNotificationKeys(store, nil, patterns)
        if let source = SCDynamicStoreCreateRunLoopSource(nil, store, 0) {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
        addressWatcher = store
    }

    /// Global and LAN addresses only; link-local churn doesn't matter for reachability.
    private static func addressSignature() -> String {
        NetworkInspector.addresses()
            .filter { !$0.isLoopback && ($0.isGlobalIPv6 || $0.isUsableIPv4) && !$0.flags.contains(.tentative) }
            .map { "\($0.interface)|\($0.address)|\($0.flags.rawValue & InterfaceAddress.Flags([.temporary, .deprecated]).rawValue)" }
            .sorted().joined(separator: ",")
    }

    private func addressesMayHaveChanged() {
        let signature = Self.addressSignature()
        guard signature != lastAddressSignature else { return }
        lastAddressSignature = signature
        model?.log("Network addresses changed; rechecking")
        schedule(.networkChange, after: 4)
    }

    private func pathChanged(_ signature: String) {
        defer { lastPathSignature = signature }
        guard !lastPathSignature.isEmpty, signature != lastPathSignature else { return }
        schedule(.networkChange, after: 4)
    }

    /// Debounced: a newer request replaces a pending one.
    func schedule(_ reason: Reason, after seconds: Double) {
        pending?.cancel()
        pending = Task { [weak self] in
            if seconds > 0 { try? await Task.sleep(for: .seconds(seconds)) }
            guard !Task.isCancelled else { return }
            await self?.run(reason)
        }
    }

    func testNow() { schedule(.manual, after: 0) }

    var selectedInterface: String? {
        guard let snapshot, let model else { return nil }
        // Test the interface Riptide listens on; with "all interfaces", the default-route one.
        return model.settings.resolvedInterface(in: snapshot) ?? snapshot.primaryInterface ?? snapshot.candidateInterfaces.first
    }

    private func run(_ reason: Reason) async {
        guard let model, model.session != nil else { return }
        isChecking = true
        lastReason = reason
        defer { isChecking = false }

        let settings = model.settings
        let port = settings.peerPort
        let ourPID = getpid()
        let (snap, listeners) = await Task.detached(priority: .userInitiated) {
            (NetworkInspector.snapshot(), PortOwnership.listeners(port: port))
        }.value
        snapshot = snap
        model.networkChanged(snap)

        guard let iface = selectedInterface else {
            report = ConnectivityReport(generated: Date(), port: port, interface: nil, interfaceName: nil,
                                        listeners: listeners.filter { $0.pid == ourPID }, conflict: nil,
                                        mapping: model.mapping, ipv4: nil, ipv6Stable: nil, ipv6Temporary: [],
                                        staleFirewall: nil, manualForward: nil, ipv6RuleSuggestion: nil,
                                        checkerName: checker.serviceName, lastSuccessfulCheck: memory.lastSuccess.values.max(),
                                        notes: ["No network interface with a routable address."])
            return
        }

        func state(_ address: String, _ family: IPFamily, _ proto: SocketListener.Proto) -> LocalListenState {
            ConnectivityEvaluator.listenState(address: address, family: family, proto: proto, listeners: listeners, ourPID: ourPID)
        }

        // Endpoints to test.
        var endpoints: [EndpointCheck] = []
        let mapping = model.mapping
        // Router restarted without our addresses changing (or a request got lost): nothing came back for
        // a while, so ask again — at most every 10 minutes.
        if settings.portMappingEnabled, let v4 = snap.ipv4(on: iface), mapping.state(for: v4.address) == .requesting,
           Date().timeIntervalSince(model.mappingRequestedAt) > 120,
           Date().timeIntervalSince(lastRemapRetry) > 600 {
            lastRemapRetry = Date()
            model.remapPorts(reason: "no answer from the router for 2 minutes")
            schedule(.mappingChanged, after: 10)
        }
        if let v4 = snap.ipv4(on: iface) {
            endpoints.append(EndpointCheck(
                kind: .ipv4, interface: iface, localAddress: v4.address, localPort: port,
                publicAddress: model.externalIPv4, publicPort: mapping.tcpMapping(for: v4.address)?.externalPort ?? port,
                tcpListener: state(v4.address, .v4, .tcp), udpListener: state(v4.address, .v4, .udp)))
        }
        if settings.ipv6Mode != .disabled, let stable = snap.stableIPv6(on: iface) {
            endpoints.append(EndpointCheck(
                kind: .ipv6Stable, interface: iface, localAddress: stable.address, localPort: port,
                publicAddress: stable.address, publicPort: port,
                tcpListener: state(stable.address, .v6, .tcp), udpListener: state(stable.address, .v6, .udp)))
        }
        if settings.ipv6Mode != .disabled {
            for temp in snap.temporaryIPv6(on: iface) {
                endpoints.append(EndpointCheck(
                    kind: .ipv6Temporary, interface: iface, localAddress: temp.address, localPort: port,
                    publicAddress: temp.address, publicPort: port,
                    tcpListener: state(temp.address, .v6, .tcp), udpListener: state(temp.address, .v6, .udp)))
            }
        }

        // External TCP checks, each bound to the address it tests.
        let checker = self.checker
        let results = await withTaskGroup(of: (Int, PortCheckResult).self) { group in
            for (i, e) in endpoints.enumerated() {
                group.addTask {
                    (i, await checker.checkTCP(port: e.publicPort, sourceAddress: e.localAddress, family: e.family, interface: e.interface))
                }
            }
            var out: [Int: PortCheckResult] = [:]
            for await (i, r) in group { out[i] = r }
            return out
        }
        for i in endpoints.indices {
            endpoints[i].tcp = results[i]
            let key = ConnectivityMemory.key(endpoints[i].kind, endpoints[i].localAddress, endpoints[i].publicPort)
            if endpoints[i].verifiedForRiptide { memory.lastSuccess[key] = Date() }
            endpoints[i].lastSuccess = memory.lastSuccess[key]
        }

        let ipv4 = endpoints.first { $0.kind == .ipv4 }
        let stable = endpoints.first { $0.kind == .ipv6Stable }
        let temporary = endpoints.filter { $0.kind == .ipv6Temporary }

        // The stable address that passes the check is the one the firewall rule covers.
        let stale = ConnectivityEvaluator.staleWarning(
            verified: memory.verifiedIPv6, current: snap.stableIPv6(on: iface), currentInterface: iface,
            ruleset: settings.edgeRouterRuleset, rule: settings.edgeRouterRuleNumber, port: port)
        if let stable, stable.verifiedForRiptide {
            memory.verifiedIPv6 = AddressRecord(address: stable.localAddress, interface: iface)
        }
        let staleWarning = (stable?.verifiedForRiptide ?? false) ? nil : stale

        // Port held by someone else?
        let holders = PortOwnership.otherHolders(listeners, excluding: ourPID)
        let inUse = model.listenFailures.filter { $0.errorCode == Int(EADDRINUSE) }
        var conflict: PortConflict?
        let stolen = endpoints.contains { if case .otherProcess = $0.tcpListener { true } else { false } }
        if !inUse.isEmpty || (stolen && !holders.isEmpty) {
            let names = holders.map { "\($0.name) (pid \($0.pid))" }.joined(separator: ", ")
            conflict = PortConflict(
                port: port, holders: holders, failedAddresses: inUse.map(\.address),
                message: holders.isEmpty
                    ? "Port \(port) is in use by a process Riptide can't identify (it may belong to another user or the system)."
                    : "Port \(port) is in use by \(names). Peers connecting to it reach that app, not Riptide.")
        }

        // Suggestions.
        var manualForward: String?
        if let ipv4, !ipv4.verifiedForRiptide, ipv4.verdict != .couldNotVerify {
            let why: String = switch mapping.state(for: ipv4.localAddress) {
            case .mapped:
                "The router reports a \(mapping.tcpMapping(for: ipv4.localAddress)!.transport) mapping, but the external check still can't connect. "
                    + "The router's WAN firewall may drop forwarded traffic, or your ISP may filter the port. A static forward makes it explicit:"
            case .failed: "Automatic mapping failed. Forward the port manually:"
            case .disabled: "Automatic mapping is off. Forward the port manually:"
            case .requesting: "No router mapping yet. If it doesn't appear, forward the port manually:"
            }
            manualForward = why + "\nForward TCP and UDP port \(port) to \(ipv4.localAddress):\(port) (\(snap.displayName(iface)), the Mac's current LAN address).\n\n"
                + EdgeRouter.ipv4PortForward(lanAddress: ipv4.localAddress, port: port)
        }
        var ruleSuggestion: String?
        if staleWarning == nil, let stable, stable.verdict == .notReachable {
            ruleSuggestion = EdgeRouter.ipv6NewRule(ruleset: settings.edgeRouterRuleset, rule: settings.edgeRouterRuleNumber,
                                                    address: stable.localAddress, port: port)
        }

        var notes: [String] = []
        if settings.ipv6Mode == .stableOnly {
            notes.append("Riptide listens on stable IPv6 addresses only, so trackers learn the address your firewall allows.")
        }
        if !temporary.isEmpty {
            notes.append("Temporary IPv6 addresses rotate; a firewall rule for one stops matching within a day.")
        }

        let newReport = ConnectivityReport(
            generated: Date(), port: port, interface: iface, interfaceName: snap.displayNames[iface],
            listeners: listeners.filter { $0.pid == ourPID }.sorted { ($0.family.rawValue, $0.address, $0.proto.rawValue) < ($1.family.rawValue, $1.address, $1.proto.rawValue) },
            conflict: conflict, mapping: mapping, ipv4: ipv4, ipv6Stable: stable, ipv6Temporary: temporary,
            staleFirewall: staleWarning, manualForward: manualForward, ipv6RuleSuggestion: ruleSuggestion,
            checkerName: checker.serviceName, lastSuccessfulCheck: memory.lastSuccess.values.max(), notes: notes)
        report = newReport
        memory.lastReport = newReport
        if newReport.staleFirewall != nil { model.router.autoFixIfEnabled(model) }
        try? store?.save(memory)
        model.log("Connectivity check (\(reason.rawValue)): " + newReport.allEndpoints.map {
            "\($0.kind.rawValue) \($0.localAddress) → \($0.verdict.rawValue)"
        }.joined(separator: ", "))
    }

    /// Overall state for the status bar.
    var headline: (text: String, level: Level) {
        guard let report else { return ("Checking connectivity…", .neutral) }
        if let c = report.conflict {
            let who = c.holders.first?.name ?? "another app"
            return ("in use by \(who)", .bad)
        }
        let ok = report.allEndpoints.filter(\.verifiedForRiptide).map { $0.kind == .ipv4 ? "IPv4" : "IPv6" }
        if !ok.isEmpty { return ("Reachable on \(Array(Set(ok)).sorted().joined(separator: " + "))", .good) }
        if report.allEndpoints.contains(where: { $0.verdict == .couldNotVerify }) { return ("Couldn't verify reachability", .warn) }
        if report.listeners.isEmpty { return ("Not listening", .bad) }
        return ("Not reachable from the internet", .warn)
    }

    enum Level { case good, warn, bad, neutral }
}
