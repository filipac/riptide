import Foundation
import Observation
import TorrentKit

/// Talks to an EdgeRouter (EdgeOS) over SSH with the user's own key: reads the config, and — only after
/// the user confirms a preview, or with the opt-in auto-fix — points the IPv6 firewall rule for the peer
/// port at the current stable address and manages a static IPv4 port forward.
@MainActor
@Observable
final class RouterManager {
    enum Status: Equatable {
        case idle
        case working(String)
        case ok(String)
        case failed(String)
    }

    /// A previewed change waiting for confirmation (presented as a sheet).
    struct Change: Identifiable {
        enum Kind { case ipv6, forward }
        let id = UUID()
        let kind: Kind
        var title: String
        var explanation: String
        var commands: [String]
    }

    enum IPv6Mode: String, CaseIterable, Identifiable {
        case pointAtCurrent, anyAddress
        var id: String { rawValue }
        var label: String {
            switch self {
            case .pointAtCurrent: "Point the rule at the current stable address"
            case .anyAddress: "Remove the address match (port only; survives prefix changes)"
            }
        }
    }

    private(set) var status: Status = .idle
    private(set) var info: String?
    private(set) var config: EdgeRouterConfig?
    private(set) var lastRead: Date?
    var pending: Change?
    var ipv6Mode: IPv6Mode = .pointAtCurrent
    var includeLinkedRules = true
    @ObservationIgnored private var lastAutoFix = Date.distantPast

    var isBusy: Bool { if case .working = status { true } else { false } }

    func host(_ model: AppModel) -> String {
        let h = model.settings.routerHost?.trimmingCharacters(in: .whitespaces) ?? ""
        return h.isEmpty ? (NetworkInspector.defaultGateway() ?? "192.168.1.1") : h
    }

    private func ssh(_ model: AppModel, _ command: String) async throws -> String {
        let s = model.settings
        return try await RouterSSH.run(host: host(model), user: s.routerUser, port: s.routerPort, command: command)
    }

    // MARK: Reading

    func testConnection(_ model: AppModel) async {
        status = .working("Connecting to \(host(model))…")
        do {
            let out = try await ssh(model, EdgeRouterPlan.versionCommand)
            let field = { (key: String) in
                out.split(separator: "\n").first { $0.hasPrefix(key) }
                    .map { $0.dropFirst(key.count).trimmingCharacters(in: .whitespaces) }
            }
            info = [field("HW model:"), field("Version:")].compactMap { $0 }.joined(separator: " · ")
            try await readConfig(model)
            status = .ok("Connected" + (info.map { ": \($0)" } ?? ""))
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    func readConfig(_ model: AppModel) async throws {
        config = EdgeRouterConfig.parse(try await ssh(model, EdgeRouterPlan.readConfigCommand))
        lastRead = Date()
    }

    // MARK: State

    /// The stable IPv6 address peers should reach (on the interface Riptide listens on).
    func currentIPv6(_ model: AppModel) -> String? {
        model.connectivity.report?.ipv6Stable?.localAddress
            ?? model.connectivity.snapshot.flatMap { s in model.connectivity.selectedInterface.flatMap { s.stableIPv6(on: $0)?.address } }
    }

    func currentLANv4(_ model: AppModel) -> String? { model.connectivity.report?.ipv4?.localAddress }

    func peerRule(_ model: AppModel) -> EdgeRouterConfig.FirewallRule? {
        config?.peerRule(ruleset: model.settings.edgeRouterRuleset, port: model.settings.peerPort)
    }

    /// True when the peer rule exists and doesn't need changing.
    func ipv6RuleIsCurrent(_ model: AppModel) -> Bool {
        guard let rule = peerRule(model) else { return false }
        guard let dest = rule.destinationAddress else { return true }   // port-only rule
        return currentIPv6(model).map { IPv6.same(dest, $0) } ?? false
    }

    // MARK: Planning

    func planIPv6(_ model: AppModel) throws -> Change {
        guard let config else { throw EdgeRouterPlan.Invalid(message: "Read the router configuration first.") }
        let ruleset = model.settings.edgeRouterRuleset
        let port = model.settings.peerPort
        let address = ipv6Mode == .pointAtCurrent ? currentIPv6(model) : nil
        if ipv6Mode == .pointAtCurrent && address == nil {
            throw EdgeRouterPlan.Invalid(message: "There's no stable IPv6 address on this interface right now.")
        }
        if let rule = config.peerRule(ruleset: ruleset, port: port) {
            var numbers = [rule.number]
            var extra = ""
            if ipv6Mode == .pointAtCurrent, includeLinkedRules, let old = rule.destinationAddress {
                let linked = config.rules(ruleset: ruleset, targeting: old, excluding: rule.number)
                numbers += linked.map(\.number)
                if !linked.isEmpty {
                    extra = " Also updates " + linked.map { "rule \($0.number)" + ($0.description.map { " (\($0))" } ?? "") }
                        .joined(separator: ", ") + ", which pointed at the same old address."
                }
            }
            let what = address.map { "point it at \($0)" } ?? "remove its address match (any host behind the router on port \(port))"
            return Change(kind: .ipv6, title: "Update IPv6 rule \(rule.number)",
                          explanation: "Rule \(rule.number)\(rule.description.map { " (\($0))" } ?? "") in \(ruleset) allows port \(port)"
                              + (rule.destinationAddress.map { " to \($0)" } ?? "") + ". This will \(what).\(extra)",
                          commands: try EdgeRouterPlan.updateIPv6(ruleset: ruleset, rules: numbers, address: address))
        }
        let used = config.ipv6Rulesets[ruleset].map { Array($0.keys) } ?? []
        let number = EdgeRouterConfig.nextFreeNumber(used, after: used.filter { $0 < 1000 }.max() ?? 40)
        return Change(kind: .ipv6, title: "Create IPv6 rule \(number)",
                      explanation: "No rule in \(ruleset) allows port \(port) yet. This adds rule \(number) accepting TCP and UDP on port \(port)"
                          + (address.map { " to \($0)" } ?? " to any host") + ".",
                      commands: try EdgeRouterPlan.createIPv6(ruleset: ruleset, rule: number, address: address, port: port))
    }

    func planForward(_ model: AppModel) throws -> Change {
        guard let config else { throw EdgeRouterPlan.Invalid(message: "Read the router configuration first.") }
        guard let lan = currentLANv4(model) else { throw EdgeRouterPlan.Invalid(message: "No IPv4 address on this interface.") }
        let port = model.settings.peerPort
        if let f = config.peerForward(port: port) {
            return Change(kind: .forward, title: "Update port forward \(f.number)",
                          explanation: "Port forward \(f.number)\(f.description.map { " (\($0))" } ?? "") sends port \(port) to \(f.forwardAddress ?? "?"). This points it at this Mac (\(lan)).",
                          commands: try EdgeRouterPlan.updateForward(rule: f.number, lanAddress: lan))
        }
        let number = EdgeRouterConfig.nextFreeNumber(config.portForwards.keys, after: config.portForwards.keys.max() ?? 0)
        let note = config.portForwardEnabled ? "" : " Port forwarding isn't set up on the router yet (wan/lan interface, auto-firewall); set that up in the EdgeRouter UI first."
        return Change(kind: .forward, title: "Add port forward \(number)",
                      explanation: "Forwards TCP and UDP port \(port) from the internet to this Mac (\(lan):\(port)), so IPv4 doesn't depend on UPnP after a router restart.\(note)",
                      commands: try EdgeRouterPlan.createForward(rule: number, lanAddress: lan, port: port))
    }

    /// Prepares a preview (shown as a sheet); nothing runs until `apply`.
    func prepare(_ kind: Change.Kind, _ model: AppModel) async {
        if config == nil { await testConnection(model) }
        guard config != nil else { return }
        do {
            pending = try kind == .ipv6 ? planIPv6(model) : planForward(model)
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    func replan(_ model: AppModel) {
        guard let p = pending else { return }
        do { pending = try p.kind == .ipv6 ? planIPv6(model) : planForward(model) } catch { status = .failed(error.localizedDescription) }
    }

    // MARK: Applying

    @discardableResult
    func apply(_ change: Change, _ model: AppModel) async -> Bool {
        status = .working("Applying on \(host(model))…")
        model.log("Router: \(change.title): " + change.commands.joined(separator: " ; "))
        do {
            _ = try await ssh(model, EdgeRouterPlan.script(change.commands))
            try await readConfig(model)
            status = .ok("\(change.title): committed and saved")
            model.log("Router: \(change.title) committed and saved")
            pending = nil
            model.connectivity.schedule(.manual, after: 2)
            return true
        } catch {
            status = .failed("\(change.title) failed: \(error.localizedDescription)")
            model.log("Router: \(change.title) failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Opt-in: when the stable address changed and the rule is stale, update it without asking
    /// (at most every 10 minutes); notifies either way.
    func autoFixIfEnabled(_ model: AppModel) {
        guard model.settings.routerAutoFixIPv6, !isBusy, Date().timeIntervalSince(lastAutoFix) > 600 else { return }
        lastAutoFix = Date()
        Task {
            do {
                try await readConfig(model)
                guard !ipv6RuleIsCurrent(model) else { return }
                let saved = (ipv6Mode, includeLinkedRules)
                ipv6Mode = .pointAtCurrent
                includeLinkedRules = true
                let change = try planIPv6(model)
                (ipv6Mode, includeLinkedRules) = saved
                let ok = await apply(change, model)
                model.features.notifications.post(ok ? "Router rule updated" : "Couldn't update the router rule",
                                                  ok ? "\(change.title) for the new IPv6 address." : (statusText ?? ""))
            } catch {
                status = .failed(error.localizedDescription)
            }
        }
    }

    var statusText: String? {
        switch status {
        case .idle: nil
        case .working(let s), .ok(let s), .failed(let s): s
        }
    }
}
