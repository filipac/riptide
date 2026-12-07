import UIKit

/// The same app runs on iPad and iPhone; user-facing text names the device it's on.
@MainActor
enum ThisDevice {
    /// "iPad" or "iPhone".
    static let model = UIDevice.current.model
    static let isPhone = UIDevice.current.userInterfaceIdiom == .phone
    static let system = isPhone ? "iOS" : "iPadOS"
    static let symbol = isPhone ? "iphone" : "ipad"
}
