import AppKit
import SwiftUI

/// Light / dark / follow the system (Settings ▸ General). Applied app-wide through `NSApp.appearance`, so it
/// covers the main window, the mini window, Settings and sheets alike.
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark
    static let key = "appearance"
    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    @MainActor
    func apply() {
        NSApp.appearance = switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    @MainActor
    static func applySaved() {
        (UserDefaults.standard.string(forKey: key).flatMap(AppearanceMode.init) ?? .system).apply()
    }
}

struct AppearanceSettingsSection: View {
    @AppStorage(AppearanceMode.key) private var mode: AppearanceMode = .system

    var body: some View {
        Section("Appearance") {
            Picker("Appearance", selection: $mode) {
                ForEach(AppearanceMode.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
        }
        .onChange(of: mode) { _, new in new.apply() }
    }
}
