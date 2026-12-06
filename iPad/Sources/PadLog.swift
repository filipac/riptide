import Foundation

/// A small event log in the app's state folder (Library/Application Support/Riptide/riptide.log), for things that
/// happen while nobody is looking: background tasks and the Live Activity. Read it from the Mac with
/// `xcrun devicectl device copy from --domain-type appDataContainer --domain-identifier app.riptide.RiptidePad
///  --source "Library/Application Support/Riptide/riptide.log" --destination /tmp/riptide-ipad.log --device <udid>`.
enum PadLog {
    private static let queue = DispatchQueue(label: "app.riptide.pad.log")
    private static let url: URL = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Riptide/riptide.log")
    }()
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func write(_ message: String) {
        let line = "\(stamp.string(from: Date())) \(message)\n"
        queue.async {
            let fm = FileManager.default
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 1_000_000 {
                try? fm.removeItem(at: url.deletingPathExtension().appendingPathExtension("old.log"))
                try? fm.moveItem(at: url, to: url.deletingPathExtension().appendingPathExtension("old.log"))
            }
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }
}
