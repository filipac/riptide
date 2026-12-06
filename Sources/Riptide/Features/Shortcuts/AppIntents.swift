import AppIntents
import Foundation
import TorrentKit

// Shortcuts / Siri / Spotlight actions. They run inside the Riptide process (launched in the background
// when needed) and call the same `ShortcutActions` as the riptide:// commands.
// Shortcuts only lists them when the bundle has Contents/Resources/Metadata.appintents, which
// scripts/bundle-steps/20-appintents.sh generates (SwiftPM doesn't run Xcode's metadata extraction).

enum SwitchMode: String, AppEnum {
    case on, off, toggle

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Mode"
    static let caseDisplayRepresentations: [SwitchMode: DisplayRepresentation] = [
        .on: "On",
        .off: "Off",
        .toggle: "Toggle",
    ]

    var action: SwitchAction {
        switch self {
        case .on: .on
        case .off: .off
        case .toggle: .toggle
        }
    }
}

enum TransferDirection: String, AppEnum {
    case download, upload

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Direction"
    static let caseDisplayRepresentations: [TransferDirection: DisplayRepresentation] = [
        .download: "Download",
        .upload: "Upload",
    ]
}

/// Offers the existing group names in the Group pickers.
struct GroupNameOptions: DynamicOptionsProvider {
    @MainActor
    func results() async throws -> [String] {
        AppModel.shared.library.groups.map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

struct PauseAllIntent: AppIntent {
    static let title: LocalizedStringResource = "Pause All Torrents"
    static let description = IntentDescription("Pauses every torrent in Riptide, or only the torrents in one group.")

    @Parameter(title: "Group", description: "Only pause torrents in this group.", optionsProvider: GroupNameOptions())
    var group: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Pause all torrents") { \.$group }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Int> & ProvidesDialog {
        let count = try await ShortcutActions.pauseAll(group: group, model: .shared, via: .shortcuts)
        return .result(value: count, dialog: "Paused \(count) torrents.")
    }
}

struct ResumeAllIntent: AppIntent {
    static let title: LocalizedStringResource = "Resume All Torrents"
    static let description = IntentDescription("Starts every torrent in Riptide (like Start All), or only the torrents in one group.")

    @Parameter(title: "Group", description: "Only start torrents in this group.", optionsProvider: GroupNameOptions())
    var group: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Resume all torrents") { \.$group }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Int> & ProvidesDialog {
        let count = try await ShortcutActions.resumeAll(group: group, model: .shared, via: .shortcuts)
        return .result(value: count, dialog: "Started \(count) torrents.")
    }
}

struct SetSpeedLimitIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Speed Limit"
    static let description = IntentDescription("Turns Riptide's alternative speed limits (turtle mode) on or off.")

    @Parameter(title: "Speed Limit", default: .toggle)
    var mode: SwitchMode

    static var parameterSummary: some ParameterSummary {
        Summary("Set speed limit to \(\.$mode)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
        let on = ShortcutActions.setSpeedLimit(mode.action, model: .shared, via: .shortcuts)
        return .result(value: on, dialog: on ? "Speed limit is on." : "Speed limit is off.")
    }
}

struct SetPrioritizeDownloadsIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Prioritize Downloads"
    static let description = IntentDescription("Caps uploads while something is downloading, or lifts the cap.")

    @Parameter(title: "Prioritize Downloads", default: .toggle)
    var mode: SwitchMode

    static var parameterSummary: some ParameterSummary {
        Summary("Set prioritize downloads to \(\.$mode)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
        let on = ShortcutActions.setPrioritizeDownloads(mode.action, model: .shared, via: .shortcuts)
        return .result(value: on, dialog: on ? "Prioritize downloads is on." : "Prioritize downloads is off.")
    }
}

struct AddTorrentIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Magnet or Torrent URL"
    static let description = IntentDescription(
        "Adds a magnet link or the http(s) URL of a .torrent file to Riptide, optionally into a group. Returns the torrent's info hash.")

    @Parameter(title: "Magnet or URL", description: "A magnet link, or an http(s) link to a .torrent file.")
    var link: String

    @Parameter(title: "Group", description: "Created when it doesn't exist.", optionsProvider: GroupNameOptions())
    var group: String?

    @Parameter(title: "Add Paused", description: "Off uses the \"Start when added\" preference.", default: false)
    var paused: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Add \(\.$link) to Riptide") {
            \.$group
            \.$paused
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let command = AddTorrentCommand(source: try URLCommandParser.torrentSource(link),
                                        group: try URLCommandParser.group(group),
                                        paused: paused ? true : nil)
        let added = try await ShortcutActions.add(command, model: .shared, via: .shortcuts)
        return .result(value: added.id, dialog: added.duplicate ? "\(added.name) was already in Riptide." : "Added \(added.name).")
    }
}

struct GetTransferSpeedsIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Transfer Speeds"
    static let description = IntentDescription("Returns Riptide's current download and upload speed as text, e.g. \"↓ 1.2 MB/s · ↑ 350 KB/s · 3 of 74 torrents active\".")

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let summary = await ShortcutActions.speeds(model: .shared).summary
        return .result(value: summary, dialog: "\(summary)")
    }
}

struct GetTransferRateIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Transfer Rate"
    static let description = IntentDescription("Returns the current download or upload rate in bytes per second, for comparisons in shortcuts.")

    @Parameter(title: "Direction", default: .download)
    var direction: TransferDirection

    static var parameterSummary: some ParameterSummary {
        Summary("Get the \(\.$direction) rate")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Int> {
        let speeds = await ShortcutActions.speeds(model: .shared)
        return .result(value: direction == .download ? speeds.download : speeds.upload)
    }
}

struct OpenRiptideIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Riptide"
    static let description = IntentDescription("Shows Riptide's main window.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        ShortcutActions.openMainWindow(model: .shared, via: .shortcuts)
        return .result()
    }
}

/// Ready-made shortcuts (Shortcuts app, Spotlight, Siri) with no setup.
struct RiptideShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: PauseAllIntent(), phrases: [
            "Pause all torrents in \(.applicationName)",
            "Pause \(.applicationName)",
        ], shortTitle: "Pause All", systemImageName: "pause.circle")
        AppShortcut(intent: ResumeAllIntent(), phrases: [
            "Resume all torrents in \(.applicationName)",
            "Resume \(.applicationName)",
        ], shortTitle: "Resume All", systemImageName: "play.circle")
        AppShortcut(intent: SetSpeedLimitIntent(), phrases: [
            "Toggle the speed limit in \(.applicationName)",
            "Set \(.applicationName) speed limit to \(\.$mode)",
        ], shortTitle: "Speed Limit", systemImageName: "tortoise")
        AppShortcut(intent: SetPrioritizeDownloadsIntent(), phrases: [
            "Toggle prioritize downloads in \(.applicationName)",
            "Set \(.applicationName) prioritize downloads to \(\.$mode)",
        ], shortTitle: "Prioritize Downloads", systemImageName: "arrow.down.circle")
        AppShortcut(intent: AddTorrentIntent(), phrases: [
            "Add a torrent to \(.applicationName)",
            "Add a magnet link to \(.applicationName)",
        ], shortTitle: "Add Torrent", systemImageName: "plus.circle")
        AppShortcut(intent: GetTransferSpeedsIntent(), phrases: [
            "Get \(.applicationName) speeds",
            "How fast is \(.applicationName)",
        ], shortTitle: "Transfer Speeds", systemImageName: "speedometer")
        AppShortcut(intent: OpenRiptideIntent(), phrases: [
            "Open \(.applicationName)",
            "Show \(.applicationName)",
        ], shortTitle: "Open Riptide", systemImageName: "water.waves")
    }
}
