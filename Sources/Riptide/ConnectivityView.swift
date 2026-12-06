import SwiftUI
import TorrentKit

/// The incoming-port diagnostics panel (Settings ▸ Network).
struct ConnectivityView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let monitor = model.connectivity
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Reachability").font(.headline)
                Spacer()
                if monitor.isChecking { ProgressView().controlSize(.small) }
                if let r = monitor.report {
                    Text("Checked \(Fmt.relative(r.generated))").font(.caption).foregroundStyle(.secondary)
                }
                Button("Test Now") { monitor.testNow() }.disabled(monitor.isChecking)
            }

            if let report = monitor.report {
                if let conflict = report.conflict { ConflictBox(conflict: conflict) }
                ListenersBox(report: report)
                if let v4 = report.ipv4 { EndpointBox(title: "IPv4", endpoint: v4, mapping: report.mapping, report: report) }
                if let v6 = report.ipv6Stable {
                    EndpointBox(title: "IPv6 — stable address (primary test)", endpoint: v6, mapping: nil, report: report)
                } else if model.settings.ipv6Mode != .disabled {
                    Label("No stable global IPv6 address on \(report.interfaceName ?? report.interface ?? "this interface").",
                          systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if let stale = report.staleFirewall { StaleBox(stale: stale) }
                if let suggestion = report.ipv6RuleSuggestion {
                    Card(title: "Allow the stable address in the IPv6 firewall") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Riptide is listening on \(report.ipv6Stable?.localAddress ?? "") but the check couldn't connect. If no rule allows it yet, this EdgeRouter rule would:")
                                .font(.caption)
                            CommandBlock(text: suggestion)
                        }
                    }
                }
                if !report.ipv6Temporary.isEmpty {
                    DisclosureGroup("Temporary IPv6 addresses (\(report.ipv6Temporary.count))") {
                        ForEach(report.ipv6Temporary) { e in
                            EndpointBox(title: "Temporary", endpoint: e, mapping: nil, report: report)
                        }
                    }
                }
                if let forward = report.manualForward {
                    Card(title: "IPv4 port forward") {
                        CommandBlock(text: forward)
                    }
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("TCP is tested by \(report.checkerName), which connects back to the exact address each request comes from. No public service probes UDP, so UDP stays “unverified”.")
                    if let last = report.lastSuccessfulCheck { Text("Last successful external check: \(last.formatted()) (\(Fmt.relative(last)))") }
                    ForEach(report.notes, id: \.self) { Text($0) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                Text("Waiting for the first check…").foregroundStyle(.secondary)
            }
        }
    }
}

private struct ConflictBox: View {
    @Environment(AppModel.self) private var model
    let conflict: PortConflict
    @State private var newPort = ""

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                Label(conflict.message, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                if !conflict.failedAddresses.isEmpty {
                    Text("Couldn't bind: " + conflict.failedAddresses.joined(separator: ", ")).font(.caption)
                }
                HStack {
                    Button("Retry") { model.retryListening() }
                    Text("after quitting \(conflict.holders.first?.name ?? "the other app"), or")
                        .foregroundStyle(.secondary)
                    Button("Use a Free Port") { model.settings.peerPort = PortPicker.freePort() }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct ListenersBox: View {
    let report: ConnectivityReport
    var body: some View {
        Card(title: String("Listening on port \(report.port)")) {
            if report.listeners.isEmpty {
                Text("Riptide has no socket on this port.").foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(groupedListeners, id: \.address) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(item.address)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(item.protos).font(.caption).foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            Text(item.interface).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var groupedListeners: [(interface: String, address: String, protos: String)] {
        var order: [String] = []
        var protos: [String: Set<String>] = [:]
        for l in report.listeners {
            let key = l.isWildcard ? (l.family == .v6 ? "[::] (all IPv6)" : "0.0.0.0 (all IPv4)") : l.address
            if protos[key] == nil { order.append(key) }
            protos[key, default: []].insert(l.proto.rawValue)
        }
        let snapshot = AppModel.shared.connectivity.snapshot
        return order.map { key in
            let iface = snapshot.flatMap { s in s.interface(of: key).map { s.displayName($0) } } ?? (key.hasPrefix("127.") || key == "::1" ? "loopback" : "")
            return (iface, key, protos[key]!.sorted().joined(separator: "+"))
        }
    }
}

private struct EndpointBox: View {
    let title: String
    let endpoint: EndpointCheck
    let mapping: MappingStatus?
    let report: ConnectivityReport

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(title).bold()
                    Spacer()
                    VerdictBadge(verdict: endpoint.verdict)
                }
                row("Interface", AppModel.shared.connectivity.snapshot?.displayName(endpoint.interface) ?? endpoint.interface)
                row("Local", endpoint.family == .v6 ? "[\(endpoint.localAddress)]:\(endpoint.localPort)" : "\(endpoint.localAddress):\(endpoint.localPort)")
                row("Listening locally", endpoint.tcpListener.label)
                if let mapping {
                    row("Router mapping", mapping.summary(for: endpoint.localAddress))
                    row("Externally verified", endpoint.verifiedForRiptide ? "yes" : "no")
                }
                row("Probed from internet", endpoint.probedEndpoint)
                if let tcp = endpoint.tcp {
                    row("TCP", "\(verdictText) — \(tcp.detail)")
                }
                row("UDP", endpoint.udpLabel)
                if endpoint.verdict == .couldNotVerify || endpoint.verdict == .notReachable {
                    row("Last success", endpoint.lastSuccess.map { "\($0.formatted()) (\(Fmt.relative($0)))" } ?? "never")
                }
            }
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var verdictText: String {
        switch endpoint.verdict {
        case .reachable: "reachable from the internet"
        case .reachableByOtherApp: "reachable, but another app owns the listener — doesn't count for Riptide"
        case .notReachable: "listening locally, not reachable from the internet"
        case .notListening: "Riptide isn't listening here"
        case .couldNotVerify: "couldn't verify"
        case .untested: "not tested"
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary).frame(width: 130, alignment: .leading)
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

struct VerdictBadge: View {
    let verdict: EndpointCheck.Verdict
    var body: some View {
        let (text, color): (String, Color) = switch verdict {
        case .reachable: ("Reachable", .green)
        case .reachableByOtherApp: ("Other app", .orange)
        case .notReachable: ("Not reachable", .red)
        case .notListening: ("Not listening", .red)
        case .couldNotVerify: ("Couldn't verify", .orange)
        case .untested: ("Untested", .gray)
        }
        Text(text)
            .font(.caption.bold())
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }
}

private struct StaleBox: View {
    let stale: StaleFirewallWarning
    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 6) {
                Label("The IPv6 firewall rule may be stale", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).bold()
                Text(stale.explanation)
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 2) {
                    GridRow { Text("Previous").foregroundStyle(.secondary); Text("\(stale.previous.address) (\(stale.previous.interface), verified \(stale.previous.date.formatted(date: .abbreviated, time: .shortened)))") }
                    GridRow { Text("Current").foregroundStyle(.secondary); Text(stale.current.map { "\($0.address) (\($0.interface))" } ?? "none") }
                }
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                HStack {
                    Text("Review and apply on the EdgeRouter:").font(.caption)
                    Spacer()
                    Button("Fix on Router…") { Task { await AppModel.shared.router.prepare(.ipv6, AppModel.shared) } }
                        .help("Connect over SSH, preview the change, and apply it after you confirm")
                }
                CommandBlock(text: stale.commands)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

enum PortPicker {
    /// A port nothing is bound to right now (TCP and UDP), in the dynamic range.
    static func freePort() -> Int {
        for _ in 0..<50 {
            let p = Int.random(in: 20000...60000)
            if PortOwnership.listeners(port: p).isEmpty { return p }
        }
        return Int.random(in: 20000...60000)
    }
}

/// A rounded card. GroupBox overflows its row inside a grouped Form on macOS, clipping the edges.
struct Card<Content: View>: View {
    var title: String?
    @ViewBuilder var content: Content

    init(title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title { Text(title).font(.subheadline.bold()) }
            content
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }
}
