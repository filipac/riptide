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
            if phase == .background { model.enteredBackground() }
        }
    }
}
