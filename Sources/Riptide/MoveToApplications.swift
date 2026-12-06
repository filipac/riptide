import AppKit

/// "Move to Applications folder?" when Riptide runs from somewhere else (Downloads after AirDrop), like many Mac
/// apps offer. Moves the bundle (replacing an older copy, which goes to the Trash), clears the quarantine flag so
/// macOS doesn't ask again, quits normally (resume data saved) and opens the moved copy.
@MainActor
enum MoveToApplications {
    static let suppressKey = "moveToApplicationsSuppressed"

    static func offerIfNeeded() {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app", !isInApplications(bundle), !isDevelopmentBuild(bundle),
              !UserDefaults.standard.bool(forKey: suppressKey) else { return }

        let alert = NSAlert()
        alert.messageText = "Move Riptide to the Applications folder?"
        alert.informativeText = "Riptide is running from \(displayLocation(original(of: bundle) ?? bundle)). "
            + "From Applications it opens without security prompts and updates replace it in place."
        alert.addButton(withTitle: "Move to Applications Folder")
        alert.addButton(withTitle: "Do Not Move")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Do not ask again"
        NSApp.activate()
        let response = alert.runModal()
        if alert.suppressionButton?.state == .on { UserDefaults.standard.set(true, forKey: suppressKey) }
        guard response == .alertFirstButtonReturn else { return }
        do {
            try move(bundle)
        } catch {
            let failure = NSAlert(error: error)
            failure.messageText = "Couldn't move Riptide to the Applications folder"
            failure.runModal()
        }
    }

    private static func move(_ bundle: URL) throws {
        let fm = FileManager.default
        let destination = URL(fileURLWithPath: "/Applications").appendingPathComponent(bundle.lastPathComponent)
        // Another copy there: if it's running, it has to quit first (two Riptides would share the same torrents).
        if NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .contains(where: { $0.bundleURL?.standardizedFileURL == destination.standardizedFileURL }) {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSLocalizedDescriptionKey:
                "Riptide is already running from the Applications folder. Quit it and try again."])
        }
        if fm.fileExists(atPath: destination.path) { try fm.trashItem(at: destination, resultingItemURL: nil) }
        // Copy from the running bundle (readable even when macOS translocated it), then drop the original: the
        // real location when translocated, otherwise the bundle itself (a running app's bundle can be trashed).
        try fm.copyItem(at: bundle, to: destination)
        clearQuarantine(destination)
        let source = original(of: bundle) ?? bundle
        if source.standardizedFileURL != destination.standardizedFileURL { try? fm.trashItem(at: source, resultingItemURL: nil) }
        relaunch(from: destination)
    }

    /// Opens the moved copy once this process has exited, then quits normally.
    private static func relaunch(from app: URL) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "while /bin/kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$0\"", app.path]
        try? task.run()
        NSApp.terminate(nil)
    }

    private static func clearQuarantine(_ app: URL) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        task.arguments = ["-dr", "com.apple.quarantine", app.path]
        try? task.run()
        task.waitUntilExit()
    }

    private static func isInApplications(_ url: URL) -> Bool {
        let path = (original(of: url) ?? url).standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix("/Applications/") || path.hasPrefix(home + "/Applications/")
    }

    /// build-app.sh --no-install output and SwiftPM products: never offer to move those.
    private static func isDevelopmentBuild(_ url: URL) -> Bool {
        let path = url.path
        return path.contains("/.build/") || url.deletingLastPathComponent().lastPathComponent == "build"
    }

    private static func displayLocation(_ url: URL) -> String {
        let folder = url.deletingLastPathComponent()
        return FileManager.default.displayName(atPath: folder.path)
    }

    /// Where the bundle really is when macOS runs it translocated (a quarantined app opened from Downloads runs
    /// from a random read-only path). SecTranslocateCreateOriginalPathForURL isn't public API; looked up at run
    /// time like the LetsMove library does, and nil if it's unavailable.
    private static func original(of url: URL) -> URL? {
        guard url.path.contains("/AppTranslocation/"),
              let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
              let symbol = dlsym(handle, "SecTranslocateCreateOriginalPathForURL") else { return nil }
        typealias Function = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
        let function = unsafeBitCast(symbol, to: Function.self)
        return function(url as CFURL, nil)?.takeRetainedValue() as URL?
    }
}
