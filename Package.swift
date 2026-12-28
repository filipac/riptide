// swift-tools-version: 6.0
import PackageDescription

// libtorrent-rasterbar, OpenSSL and boost headers come from one of two places:
// - vendor/ (static libraries built by scripts/build-libtorrent.sh for macOS 14+): a self-contained app;
// - Homebrew (libtorrent-rasterbar, boost, openssl@4): links Homebrew's dylibs, which are built for macOS 27,
//   so a bundle built this way still needs macOS 27 (build-app.sh sets LSMinimumSystemVersion accordingly).
// Both are on the header and library search paths, vendor/ first, so whichever exists wins. This is
// deliberately not an `if` here: SwiftPM caches the evaluated manifest by its contents, so a check for vendor/
// would keep a stale answer after vendor/ is built or deleted.
let brew = Context.environment["HOMEBREW_PREFIX"] ?? "/opt/homebrew"
let vendor = Context.packageDirectory + "/vendor"

// Oldest macOS the app runs on (with vendor/). Swift code must stay within its APIs or use `if #available`.
let minimumMacOS = "14.0"

// Swift Build links without telling the linker which SDK it used, so binaries would record the deployment target
// as their SDK version (`vtool -show-build`: sdk 14.0) and AppKit/SwiftUI would run them in compatibility mode
// (pre-macOS 26 look) on newer systems. Pass the real SDK version, taken from SDKROOT (set by the /usr/bin/swift
// shim, e.g. .../MacOSX27.2.sdk). Only a version number, so a stale manifest cache can't break the link.
let sdkVersion: String? = Context.environment["SDKROOT"].flatMap { path in
    let name = path.split(separator: "/").last ?? ""
    guard name.hasPrefix("MacOSX"), name.hasSuffix(".sdk") else { return nil }
    let version = name.dropFirst("MacOSX".count).dropLast(".sdk".count)
    return !version.isEmpty && version.allSatisfy({ $0.isNumber || $0 == "." }) ? String(version) : nil
}
let sdkVersionFlags: [LinkerSetting] = sdkVersion.map { sdk in
    [.unsafeFlags(["-Xlinker", "-platform_version", "-Xlinker", "macos", "-Xlinker", minimumMacOS, "-Xlinker", sdk])]
} ?? []

// libtorrent's public ABI defines (Cflags of libtorrent-rasterbar.pc; vendor/libtorrent-defines.txt lists the
// vendored build's, and build-libtorrent.sh checks them against its copy of this list). SwiftPM drops
// pkg-config -D flags, so they're hard-coded; the bridge must see exactly these or the C++ ABI won't match.
// Homebrew's .pc also adds TORRENT_LINKING_SHARED, which only selects dllimport on Windows (no effect on macOS),
// so one list serves both the static and the shared library. If libtorrent is bumped, re-check both .pc files.
let libtorrentDefines: [CXXSetting] = [
    "BOOST_ASIO_NO_DEPRECATED", "BOOST_SYSTEM_USE_UTF8",
    "TORRENT_USE_OPENSSL", "TORRENT_USE_LIBCRYPTO", "TORRENT_SSL_PEERS",
    "OPENSSL_NO_SSL2", "OPENSSL_NO_SSL3", "OPENSSL_NO_TLS1", "OPENSSL_NO_TLS1_1", "OPENSSL_NO_DTLS1",
].map { .define($0) } + [.define("TORRENT_ABI_VERSION", to: "2")]

let package = Package(
    name: "Riptide",
    platforms: [.macOS(minimumMacOS)],
    products: [
        .executable(name: "Riptide", targets: ["Riptide"]),
        .library(name: "TorrentKit", targets: ["TorrentKit"]),
    ],
    targets: [
        // Thin C API over libtorrent (the engine qBittorrent uses) plus macOS network-interface helpers.
        .target(
            name: "CRiptideBridge",
            path: "Sources/CRiptideBridge",
            cxxSettings: libtorrentDefines + [
                .unsafeFlags([
                    "-fexceptions", "-Wno-deprecated-declarations",
                    "-isystem", "\(vendor)/include",
                    "-isystem", "\(brew)/opt/libtorrent-rasterbar/include",
                    "-isystem", "\(brew)/opt/boost/include",
                    "-isystem", "\(brew)/opt/openssl@4/include",
                ]),
            ],
            linkerSettings: [
                // vendor/lib has only static archives, so -l picks them before any Homebrew dylib.
                .unsafeFlags([
                    "-L\(vendor)/lib",
                    "-L\(brew)/opt/libtorrent-rasterbar/lib",
                    "-L\(brew)/opt/openssl@4/lib",
                ]),
                .linkedLibrary("torrent-rasterbar"),
                .linkedLibrary("ssl"),
                .linkedLibrary("crypto"),
                // What static libtorrent needs from the system (ip_notifier, default route lookup).
                .linkedFramework("CoreFoundation"),
                .linkedFramework("SystemConfiguration"),
            ] + sdkVersionFlags
        ),
        .target(
            name: "TorrentKit",
            dependencies: ["CRiptideBridge"],
            path: "Sources/TorrentKit"
        ),
        .executableTarget(
            name: "Riptide",
            dependencies: ["TorrentKit"],
            path: "Sources/Riptide"
        ),
        .testTarget(
            name: "TorrentKitTests",
            dependencies: ["TorrentKit"],
            path: "Tests/TorrentKitTests"
        ),
        .testTarget(
            name: "RiptideTests",
            dependencies: ["Riptide", "TorrentKit"]
        ),
    ],
    cxxLanguageStandard: .cxx17
)
