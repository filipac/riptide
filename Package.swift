// swift-tools-version: 6.0
import PackageDescription

// libtorrent-rasterbar, boost and openssl come from Homebrew.
let brew = Context.environment["HOMEBREW_PREFIX"] ?? "/opt/homebrew"

// These must match how Homebrew built libtorrent (see `pkg-config --cflags libtorrent-rasterbar`),
// otherwise the C++ ABI of the headers won't match the library.
let libtorrentDefines: [CXXSetting] = [
    "TORRENT_LINKING_SHARED", "BOOST_ASIO_NO_DEPRECATED", "BOOST_SYSTEM_USE_UTF8",
    "TORRENT_USE_OPENSSL", "TORRENT_USE_LIBCRYPTO", "TORRENT_SSL_PEERS",
    "OPENSSL_NO_SSL2", "OPENSSL_NO_SSL3", "OPENSSL_NO_TLS1", "OPENSSL_NO_TLS1_1", "OPENSSL_NO_DTLS1",
].map { .define($0) } + [.define("TORRENT_ABI_VERSION", to: "2")]

let package = Package(
    name: "Riptide",
    platforms: [.macOS("27.0")],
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
                    "-isystem", "\(brew)/opt/libtorrent-rasterbar/include",
                    "-isystem", "\(brew)/opt/boost/include",
                    "-isystem", "\(brew)/opt/openssl@4/include",
                ]),
            ],
            linkerSettings: [
                .unsafeFlags(["-L\(brew)/opt/libtorrent-rasterbar/lib"]),
                .linkedLibrary("torrent-rasterbar"),
            ]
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
    ],
    cxxLanguageStandard: .cxx17
)
