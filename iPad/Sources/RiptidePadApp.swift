import SwiftUI
import TorrentKit

@main
struct RiptidePadApp: App {
    @State private var model = PadModel.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            PadContentView()
                .environment(model)
                .onAppear { model.start() }
                // .torrent files from Files / AirDrop / Safari, and magnet links.
                .onOpenURL { model.open($0) }
        }
        .onChange(of: scenePhase) { _, phase in
            // Leaving the screen: downloads that were already running at launch get the background task too
            // (it can only be requested while the app is still in front; .inactive is the last moment).
            if phase == .inactive { model.continuation.beginIfNeeded("leaving the screen") }
            if phase == .background { model.enteredBackground() }
        }
    }
}
