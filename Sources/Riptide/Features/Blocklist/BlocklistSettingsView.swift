import AppKit
import SwiftUI
import TorrentKit

/// Settings ▸ Blocklist tab: lists, banned peers, peer countries.
struct BlocklistSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var newURL = ""
    @State private var urlError: String?
    @State private var newBan = ""
    @State private var banError: String?

    var body: some View {
        let blocklist = model.features.blocklist
        Form {
            Section {
                if blocklist.state.sources.isEmpty {
                    Text("No blocklists. Peers in an enabled list can't connect to you and won't be connected to; until you add one, nothing is blocked.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(blocklist.state.sources) { SourceRow(source: $0, blocklist: blocklist) }
                HStack {
                    TextField("List URL", text: $newURL, prompt: Text("https://… (P2P, eMule DAT or CIDR list, .gz or .zip)"))
                        .labelsHidden()
                        .onSubmit(addURL)
                    Button("Add", action: addURL).disabled(newURL.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let urlError { Text(urlError).font(.caption).foregroundStyle(.red) }
                HStack {
                    Button("Add File…", action: chooseFile)
                    Button("Import from Transmission") { blocklist.importFromTransmission() }
                        .disabled(blocklist.transmissionBusy)
                    if blocklist.transmissionBusy { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Update All") { blocklist.updateAll() }
                        .disabled(!blocklist.state.sources.contains(where: \.enabled))
                }
                if let message = blocklist.transmissionMessage {
                    Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Picker("Update lists automatically", selection: Binding(
                    get: { blocklist.state.updateIntervalDays }, set: { blocklist.setUpdateInterval(days: $0) })) {
                    Text("Never").tag(0)
                    Text("Daily").tag(1)
                    Text("Weekly").tag(7)
                    Text("Monthly").tag(30)
                }
            } header: {
                Text("Blocklists")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        if blocklist.isApplying {
                            ProgressView().controlSize(.small)
                            Text("Applying the IP filter…")
                        } else if let count = blocklist.appliedCount, count > 0 {
                            Image(systemName: "hand.raised.fill").foregroundStyle(.secondary)
                            Text("\(count.formatted()) ranges in the IP filter (lists and bans merged).")
                        } else {
                            Text("The IP filter is empty.")
                        }
                    }
                    Text("Lists are fetched over HTTPS (http:// links are upgraded). Local files are re-read when they change.")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Section {
                BannedPeersList(blocklist: blocklist)
                HStack {
                    TextField("Ban address", text: $newBan, prompt: Text("IP address, CIDR block or range"))
                        .labelsHidden()
                        .onSubmit(addBan)
                    Button("Ban", action: addBan).disabled(newBan.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let banError { Text(banError).font(.caption).foregroundStyle(.red) }
            } header: {
                Text("Banned peers")
            } footer: {
                Text("Right-click a peer in the inspector's Peers tab ▸ Ban Peer. Bans apply on top of the lists.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            CountrySection(blocklist: blocklist)
        }
        .formStyle(.grouped)
    }

    private func addURL() {
        urlError = model.features.blocklist.addURL(newURL)
        if urlError == nil { newURL = "" }
    }

    private func addBan() {
        banError = model.features.blocklist.addBan(newBan)
        if banError == nil { newBan = "" }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.title = "Add Blocklist Files"
        panel.message = "P2P, eMule DAT, CIDR or Transmission .bin lists (gzip and zip are fine)."
        guard panel.runModal() == .OK else { return }
        panel.urls.forEach { model.features.blocklist.addFile($0) }
    }
}

private struct SourceRow: View {
    let source: BlocklistSource
    let blocklist: Blocklist

    var body: some View {
        let busy = blocklist.updating.contains(source.id)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Toggle("Enabled", isOn: Binding(get: { source.enabled }, set: { blocklist.setEnabled(source.id, $0) }))
                .labelsHidden()
                .toggleStyle(.checkbox)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(source.name).bold().lineLimit(1)
                    if source.fromTransmission {
                        Text("Transmission").font(.caption2).foregroundStyle(.secondary)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                    }
                }
                Text(source.location).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(source.location)
                Text(status).font(.caption).foregroundStyle(.secondary)
                if let error = source.lastError {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            if busy { ProgressView().controlSize(.small) }
            Button { blocklist.update(source.id) } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless).help(source.kind == .url ? "Download now" : "Read the file again").disabled(busy)
            Button { blocklist.remove(source.id) } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless).help("Remove this list")
        }
        .opacity(source.enabled ? 1 : 0.6)
    }

    private var status: String {
        var parts = [source.rangeCount > 0 ? "\(source.rangeCount.formatted()) ranges" : "No ranges yet"]
        if let format = source.format { parts.append(format.rawValue) }
        if let date = source.lastUpdated { parts.append("updated \(date.formatted(.relative(presentation: .named)))") }
        return parts.joined(separator: " · ")
    }
}

private struct BannedPeersList: View {
    let blocklist: Blocklist

    var body: some View {
        let bans = blocklist.state.bans.sorted { $0.date > $1.date }
        if bans.isEmpty {
            Text("No banned peers.").foregroundStyle(.secondary)
        }
        ForEach(bans) { ban in
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(ban.address).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    Text([ban.note, ban.date.formatted(date: .abbreviated, time: .shortened)].filter { !$0.isEmpty }
                        .joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if let code = blocklist.country(for: ban.address) {
                    Text("\(CountryDatabase.flag(code)) \(code)").font(.caption).foregroundStyle(.secondary)
                }
                Button { blocklist.unban([ban.address]) } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless).help("Remove this ban")
            }
        }
        if bans.count > 1 {
            HStack {
                Spacer()
                Button("Remove All Bans", role: .destructive) { blocklist.unban(Set(bans.map(\.address))) }
            }
        }
    }
}

private struct CountrySection: View {
    let blocklist: Blocklist

    var body: some View {
        Section {
            Toggle("Show peer countries", isOn: Binding(get: { blocklist.state.countriesEnabled },
                                                        set: { blocklist.setCountriesEnabled($0) }))
            Text("Downloads DB-IP's free IP-to-country database (a few MB, refreshed monthly) into Riptide's state folder. Lookups happen on this Mac.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if blocklist.state.countriesEnabled {
                LabeledContent("Database") {
                    HStack(spacing: 8) {
                        if blocklist.countryBusy { ProgressView().controlSize(.small) }
                        Text(status).foregroundStyle(.secondary)
                        Button("Update Now") { blocklist.downloadCountryDatabase() }.disabled(blocklist.countryBusy)
                    }
                }
                if let error = blocklist.state.countryError {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text("Peer countries")
        } footer: {
            HStack(spacing: 4) {
                Link(CountryDatabase.attribution, destination: CountryDatabase.attributionURL)
                Text("· licensed under").foregroundStyle(.secondary)
                Link("CC BY 4.0", destination: CountryDatabase.licenseURL)
            }
            .font(.caption)
        }
    }

    private var status: String {
        if blocklist.countryBusy && blocklist.countryDatabase == nil { return "Loading…" }
        guard let db = blocklist.countryDatabase else { return "Not downloaded" }
        var parts: [String] = []
        if let edition = blocklist.state.countryEdition { parts.append("Edition \(edition)") }
        parts.append("\(db.rangeCount.formatted()) ranges")
        if let date = blocklist.state.countryUpdated { parts.append("downloaded \(date.formatted(.relative(presentation: .named)))") }
        return parts.joined(separator: " · ")
    }
}
