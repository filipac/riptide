import SwiftUI
import TorrentKit

/// Seeding goals per tracker (hit-and-run protection): a minimum seeding time and/or ratio. Until a torrent
/// meets its tracker's goal, AppModel's ratio/idle limits don't stop it (`allowsStopping`).
/// Rules live in seedGoals.json.
@MainActor
@Observable
final class SeedGoals: AppFeature {
    static let pendingKey = "seedGoals.pending"

    var rules: [SeedGoalRule] = [] {
        didSet {
            guard rules != oldValue else { return }
            save()
            // A changed rule isn't progress: don't announce the torrents it now lets through.
            baseline = nil
        }
    }
    var notifyWhenMet = true { didSet { if notifyWhenMet != oldValue { save() } } }
    /// Torrents whose goal isn't met yet, refreshed every tick.
    private(set) var pending: Set<String> = []

    @ObservationIgnored private var store: JSONStore<Stored>?
    @ObservationIgnored private var loading = false
    /// `pending` at the previous tick; nil = don't notify on the next one (launch, rule edits).
    @ObservationIgnored private var baseline: Set<String>?

    private struct Stored: Codable {
        var rules: [SeedGoalRule] = []
        var notifyWhenMet = true

        init(rules: [SeedGoalRule], notifyWhenMet: Bool) {
            self.rules = rules
            self.notifyWhenMet = notifyWhenMet
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            rules = (try? c.decodeIfPresent([SeedGoalRule].self, forKey: .rules)) ?? []
            notifyWhenMet = (try? c.decodeIfPresent(Bool.self, forKey: .notifyWhenMet)) ?? true
        }
    }

    // MARK: AppFeature

    func start(model: AppModel) {
        store = JSONStore(url: model.stateDirectory.appendingPathComponent("seedGoals.json"))
        guard let stored = store?.load() else { return }
        loading = true
        rules = stored.rules
        notifyWhenMet = stored.notifyWhenMet
        loading = false
    }

    func tick(model: AppModel) {
        let active = rules.filter(\.isActive)
        var next = Set<String>()
        if !active.isEmpty {
            for t in model.torrents {
                if let g = goal(for: t, rules: active, model: model), !g.progress.isMet { next.insert(t.id) }
            }
        }
        if let baseline, notifyWhenMet {
            for id in baseline.subtracting(next) {
                guard let t = model.status(id), let g = goal(for: t, rules: active, model: model), g.progress.isMet else { continue }
                model.features.notifications.post("Seeding goal met",
                                                  "\(t.name) — \(model.features.trackers.displayName(model.features.trackers.key(forHost: g.rule.tracker))): \(g.progress.summary)")
                model.log("Seeding goal met: \(t.name) (\(g.progress.summary))")
            }
        }
        baseline = next
        if next != pending { pending = next }
    }

    func sidebarFilter(_ key: String, matches torrent: TorrentStatus, model: AppModel) -> Bool? {
        key == Self.pendingKey ? pending.contains(torrent.id) : nil
    }

    /// AppModel asks before its ratio/idle limits stop a torrent: a tracker's seeding goal comes first.
    func allowsStopping(_ t: TorrentStatus, model: AppModel) -> Bool {
        if pending.contains(t.id) { return false }
        // Its trackers aren't known yet (just launched or added): wait rather than stop a torrent that owes a goal.
        if rules.contains(where: \.isActive), model.features.trackers.keys(of: t) == nil { return false }
        return true
    }

    // MARK: Evaluation

    /// The goal that applies to a torrent and its progress; nil when no goal applies, the torrent's trackers
    /// aren't known yet, or the tracker deleted it (nothing left to seed for).
    func goal(for t: TorrentStatus, model: AppModel) -> (rule: SeedGoalRule, progress: SeedGoalProgress)? {
        goal(for: t, rules: rules.filter(\.isActive), model: model)
    }

    private func goal(for t: TorrentStatus, rules active: [SeedGoalRule],
                      model: AppModel) -> (rule: SeedGoalRule, progress: SeedGoalProgress)? {
        let tools = model.features.trackers
        guard !active.isEmpty, let keys = tools.keys(of: t), !keys.isEmpty,
              !tools.isUnregistered(t.id, model: model) else { return nil }
        let matching = active.filter { keys.contains(tools.key(forHost: $0.tracker)) }
        return SeedGoalEvaluator.evaluate(matching, seedingSeconds: t.seedingSeconds, ratio: t.ratio)
    }

    /// Torrents a rule applies to, and how many of them are still pending.
    func counts(for rule: SeedGoalRule, model: AppModel) -> (torrents: Int, pending: Int) {
        let tools = model.features.trackers
        let key = tools.key(forHost: rule.tracker)
        let ids = model.torrents.filter { tools.keys(of: $0)?.contains(key) == true }.map(\.id)
        return (ids.count, ids.filter(pending.contains).count)
    }

    private func save() {
        guard !loading, let store else { return }
        try? store.save(Stored(rules: rules, notifyWhenMet: notifyWhenMet))
    }
}

/// Row in the sidebar's Transfers section: torrents that still owe their tracker seeding time or ratio.
struct SeedGoalSidebarRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let n = model.features.seedGoals.pending.count
        if n > 0 || model.sidebarSelection == .feature(SeedGoals.pendingKey) {
            Label("Seeding goal not met", systemImage: "hourglass")
                .badge(n)
                .tag(SidebarItem.feature(SeedGoals.pendingKey))
                .help("Torrents that haven't met their tracker's seeding goal yet (Settings ▸ Trackers)")
        }
    }
}

/// Row in the inspector's Transfer section showing the torrent's goal progress.
struct SeedGoalInspectorRow: View {
    @Environment(AppModel.self) private var model
    let torrent: TorrentStatus

    var body: some View {
        if let g = model.features.seedGoals.goal(for: torrent, model: model) {
            let met = g.progress.isMet
            LabeledContent("Seeding goal") {
                HStack(spacing: 4) {
                    Image(systemName: met ? "checkmark.circle.fill" : "hourglass")
                        .foregroundStyle(met ? .green : .orange)
                    Text(g.progress.summary).monospacedDigit()
                }
            }
            .help(help(g.rule, g.progress))
        }
    }

    private func help(_ rule: SeedGoalRule, _ p: SeedGoalProgress) -> String {
        let tools = model.features.trackers
        let name = tools.displayName(tools.key(forHost: rule.tracker))
        if p.isMet { return "\(name)'s seeding goal is met." }
        return "\(name)'s seeding goal: \(p.remainingSummary). Ratio and idle limits won't stop this torrent before then."
    }
}

/// Settings ▸ Trackers ▸ Seeding goals.
struct SeedGoalSettingsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var goals = model.features.seedGoals
        let tools = model.features.trackers
        let inUse = tools.sidebarRows(model: model).filter { !$0.id.isEmpty }
        let covered = Set(goals.rules.map { tools.key(forHost: $0.tracker) })
        Section {
            if goals.rules.isEmpty {
                Text("No seeding goals yet. Add one for each tracker with hit-and-run rules.")
                    .foregroundStyle(.secondary)
            }
            ForEach($goals.rules) { $rule in
                SeedGoalRuleEditor(rule: $rule) { goals.rules.removeAll { $0.id == rule.id } }
            }
            HStack {
                Menu("Add Goal") {
                    ForEach(inUse.filter { !covered.contains($0.id) }) { row in
                        Button("\(row.name) (\(row.count) torrent\(row.count == 1 ? "" : "s"))") {
                            goals.rules.append(SeedGoalRule(tracker: row.id))
                        }
                    }
                    Divider()
                    Button("Other Tracker…") { goals.rules.append(SeedGoalRule(tracker: "")) }
                }
                .fixedSize()
                Spacer()
            }
            Toggle("Notify when a torrent meets its seeding goal", isOn: $goals.notifyWhenMet)
        } header: {
            Text("Seeding goals")
        } footer: {
            Text("Private trackers expect each torrent to be seeded for a minimum time or up to a ratio. Seeding time includes time seeded in Transmission. Ratio and idle limits don't stop a torrent before its goal is met; torrents the tracker reports as unregistered are exempt.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct SeedGoalRuleEditor: View {
    @Environment(AppModel.self) private var model
    @Binding var rule: SeedGoalRule
    let onDelete: () -> Void
    @State private var host = ""

    var body: some View {
        let tools = model.features.trackers
        let key = tools.key(forHost: rule.tracker)
        let identity = tools.grouping.identity(key)
        let counts = model.features.seedGoals.counts(for: rule, model: model)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle("", isOn: $rule.enabled).labelsHidden().toggleStyle(.switch).controlSize(.mini)
                if identity != nil {
                    Text(tools.displayName(key)).fontWeight(.semibold)
                        .help(identity?.hosts.joined(separator: ", ") ?? key)
                    Text("\(counts.torrents) torrent\(counts.torrents == 1 ? "" : "s")" + (counts.pending > 0 ? " · \(counts.pending) pending" : ""))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    TextField("Tracker", text: $host, prompt: Text("tracker host, e.g. tracker.example.org"))
                        .labelsHidden()
                        .onSubmit { commitHost() }
                        .onAppear { host = rule.tracker }
                        .onChange(of: host) { commitHost() }
                    if !rule.tracker.isEmpty {
                        Text("not in use").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(action: onDelete) { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                    .help("Remove this goal")
            }
            HStack(spacing: 6) {
                Toggle("Seed at least", isOn: Binding(
                    get: { rule.minSeedingHours != nil },
                    set: { rule.minSeedingHours = $0 ? 72 : nil })).toggleStyle(.checkbox)
                TextField("Hours", value: Binding(
                    get: { rule.minSeedingHours ?? 72 },
                    set: { rule.minSeedingHours = max(0, $0) }), format: .number.precision(.fractionLength(0...1)))
                    .labelsHidden().multilineTextAlignment(.trailing).frame(width: 56)
                    .disabled(rule.minSeedingHours == nil)
                Text("hours")
                Picker("", selection: $rule.requirement) {
                    Text("or").tag(SeedGoalRule.Requirement.either)
                    Text("and").tag(SeedGoalRule.Requirement.both)
                }
                .labelsHidden().fixedSize()
                .disabled(rule.minSeedingHours == nil || rule.minRatio == nil)
                .help("“or”: either requirement is enough. “and”: both are needed.")
                Toggle("reach ratio", isOn: Binding(
                    get: { rule.minRatio != nil },
                    set: { rule.minRatio = $0 ? 1 : nil })).toggleStyle(.checkbox)
                TextField("Ratio", value: Binding(
                    get: { rule.minRatio ?? 1 },
                    set: { rule.minRatio = max(0, $0) }), format: .number.precision(.fractionLength(2)))
                    .labelsHidden().multilineTextAlignment(.trailing).frame(width: 56)
                    .disabled(rule.minRatio == nil)
                Spacer()
            }
            .disabled(!rule.enabled)
        }
        .padding(.vertical, 2)
    }

    /// Accepts a host or a whole announce URL; mirrors are matched through the tracker grouping.
    private func commitHost() {
        let raw = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = raw.contains("://") ? TrackerURL.host(raw) : raw.lowercased()
        if normalized != rule.tracker { rule.tracker = normalized }
    }
}
