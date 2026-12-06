# Riptide — agent handoff

Native macOS BitTorrent client (SwiftUI + libtorrent). Goals from the owner: fast seeding/downloading,
**groups**, a configurable **client identity** (look like a stable qBittorrent to trackers), Transmission-style
basics (queue, limits, ratio), **migration from Transmission** (the owner seeds ~74 torrents there), and
**incoming-port diagnostics** for their network. Keep v1 simple; performance first.

## Build, test, run

```bash
brew install libtorrent-rasterbar      # 2.1.x; pulls boost + openssl@4
swift build                             # debug
swift test                              # 29 tests: unit + real loopback swarm + importer + connectivity logic
scripts/build-app.sh                    # release build/Riptide.app → quits running Riptide, installs to /Applications, relaunches
scripts/build-app.sh --no-install       # bundle only
RIPTIDE_REAL_TRANSMISSION=1 swift test --filter realTransmissionPlan   # read-only dry run on the real Transmission data
```

- Requires macOS 27 (Homebrew's libtorrent bottle is built for 27; `Package.swift` targets `.macOS("27.0")`).
- The bundle copies `libtorrent-rasterbar.2.1.dylib`, `libssl.4`, `libcrypto.4` into `Contents/Frameworks`, rewrites
  them to `@rpath`, signs ad hoc. Icon is drawn by `scripts/make-icon.swift`.
- libtorrent's ABI defines are hard-coded in `Package.swift` (`libtorrentDefines`) because SwiftPM drops pkg-config
  `-D` flags. If Homebrew bumps libtorrent, re-check `pkg-config --cflags libtorrent-rasterbar` against them.
- A debug binary can run outside the bundle: `RIPTIDE_STATE_DIR=/tmp/x .build/out/Products/Debug/Riptide`
  (use a scratch state dir so you don't touch the owner's real data).

## Layout

```
Sources/CRiptideBridge/       C API over libtorrent (bridge.cpp) + interface/IPv6-flag enumeration (netinfo.c)
  include/riptide_bridge.h    The whole C surface. Strings passed to callbacks live only during the callback.
Sources/TorrentKit/           Swift library (testable, no SwiftUI)
  Engine/TorrentSession.swift session wrapper: add/restore/status/events/actions/details, .torrent create/read
  Engine/EngineSettings.swift every user preference → libtorrent settings_pack (performance tuning lives here)
  Engine/ClientIdentity.swift presets (qBittorrent 5.3.1 default, 5.2.4, 5.1.4, 4.6.7, 4.5.5, 4.3.9, Transmission 4.0.6, honest)
  Engine/Models.swift         TorrentStatus (activity/ratio/eta), files/trackers/peers, EngineEvent
  Library/Library.swift       groups (TorrentGroup), per-torrent meta (group, seed limits), JSONStore
  Library/TransmissionImporter.swift  read-only plan + apply; Bencode.swift parses .resume files
  Network/                    NetworkInterfaces (stable vs temporary IPv6), PortOwnership (lsof), PortChecker
                              (external TCP check bound to a source address), Connectivity (report model, pure
                              evaluator, stale-firewall detection, EdgeRouter command generation)
Sources/Riptide/              SwiftUI app
  AppModel.swift              @Observable state, 1 s polling on a background queue, settings apply (debounced),
                              seed-limit enforcement, add/import actions, riptide.log writer
  ConnectivityMonitor.swift   runs diagnostics on launch/wake/network change/address change/port change/30 min/Test Now
  ContentView, SidebarView, TorrentTable, InspectorView, Sheets (add + Transmission import), SettingsView, ConnectivityView
Tests/TorrentKitTests/        TestTracker.swift is a tiny HTTP tracker that records User-Agent + peer_id
```

State lives in `~/Library/Application Support/Riptide/`: `settings.json`, `library.json` (groups + per-torrent meta),
`connectivity.json` (last report + verified IPv6 address + last successes), `riptide.log` (event log, rotated at 2 MB),
`engine/resume/<infohash>.fastresume`, `engine/session.state` (DHT).

## Key design decisions (and why)

- **libtorrent, not a custom engine**: same engine as qBittorrent, so a qBittorrent identity matches at the protocol
  level (announce params, extension handshake), not only the strings. Identity = `user_agent` + `peer_fingerprint`
  (+ empty `handshake_client_version` so the UA is used in the handshake, like real qBittorrent). Verified by
  `EngineTests.seedAndLeechOverLoopbackWithSpoofedIdentity` (tracker sees `qBittorrent/5.3.1` and `-qB5310-`).
- **Torrent id** = hex of `info_hashes.get_best()` (v1 SHA-1 for v1/hybrid torrents) — matches Transmission's hashes.
- **Queueing** = libtorrent auto-management. Start → auto-managed (queue decides); Pause → not auto-managed + paused;
  Force Start → not auto-managed + resumed. Seed queue off by default (`active_seeds = -1`), so everything seeds.
  `active_tracker/dht/lsd_limit` raised so every torrent announces.
- **Limits off by default** (global/per-torrent connections, upload slots, speed). "Unlimited" connections are capped
  at 80 % of RLIMIT_NOFILE, which `ProcessLimits.raiseOpenFileLimit()` raises at launch (GUI apps start at 256).
- **Peer port must never move silently**: `max_retry_port_bind = 0` and `listen_system_port_fallback = false` are forced
  in `apply_required()` (bridge.cpp). Without the latter libtorrent quietly bound OS-chosen ports when qBittorrent held
  15927 — found in end-to-end testing; regression test `occupiedPortFailsInsteadOfFallingBack`.
- **IPv6 listen mode "stable only" (default)**: `listen_interfaces` lists the current stable global IPv6 addresses
  literally (plus `0.0.0.0`), so trackers learn the address the owner's firewall allows (macOS would otherwise source
  traffic from temporary addresses). `AppModel.networkChanged` re-applies when the set changes; the monitor watches
  configd `State:/Network/Interface/*/IPv6` keys plus NWPathMonitor plus wake.
- **External check**: `https://portcheck.transmissionbt.com/<port>` answers 1/0 by connecting back to the request's
  source address. Each request is an NWConnection bound to the tested local address + interface. IPv4 uses the
  router-granted external port **for that LAN address** (mappings are tracked per local address). A success counts
  only when `lsof` shows Riptide owns the receiving listener (exact bind beats wildcard). UDP is always "unverified".
- **Stale firewall warning**: the last stable IPv6 that passed the external check is remembered as "the address the
  rule covers"; a different current stable address yields a warning (prefix changed / interface changed / address
  changed / missing) with exact `set firewall ipv6-name WAN6_IN rule <n> destination address …` commands.
- **Transmission import** reads `~/Library/Application Support/Transmission/{Torrents,Resume,Transfers.plist}` and the
  `org.m0k.transmission` prefs (`GroupDicts` keyed archive). Complete torrents with all files present (size check,
  renamed files honoured) are added in `seed_mode` → seed instantly, pieces verified on request. Historic
  uploaded/downloaded, dates, paused state, file priorities, per-torrent ratio/idle modes and group membership carry
  over; Transmission's port is deliberately not imported. Never writes to Transmission's files.
- **SwiftUI layout gotchas**: no `.frame(minWidth:minHeight:)` on the window root — it fought NSSplitView's column
  minimums and AppKit aborted ("more Update Constraints in Window passes than there are views"). Status bar/banners
  have fixed heights and zero min width. `Table` takes ≤10 columns per builder block (split with `Group`).
  `GroupBox` inside a grouped `Form` clips; use `Card` (ConnectivityView.swift).
- Text interpolation of ports must use `String(port)`/`verbatim:` or the locale prints "15.927".

## Owner's environment (relevant for testing)

Mac behind a Ubiquiti EdgeRouter X, dual-stack. Ethernet `en8` (USB 2.5G LAN, default route), Wi-Fi `en0`. Peer port
15927. `WAN6_IN` allows TCP+UDP 15927 to the stable Ethernet IPv6. Router does NAT-PMP + UPnP. qBittorrent is installed
(also uses 15927). Transmission (macOS app) is running with 74 complete torrents in groups "Seriale" (~/Media/TV) and
"Filme" (~/Media/Movies). **The real import has not been run** — it is the owner's call (their trackers will see the
qBittorrent identity). Wi-Fi gets a new stable IPv6 + IPv4 after reconnecting.

## Verification hooks

- `open riptide://connectivity/test` (Test Now), `riptide://connectivity/retry` (Retry listening),
  `riptide://settings/<general|transfers|speed|network|identity>`.
- `RIPTIDE_PORTCHECK_HOST=portcheck.invalid` (e.g. `open --env …`) simulates the checker being down.
- Screenshots: `swift scripts/window-id.swift Riptide` prints window IDs (id, width, height, title) for
  `screencapture -x -o -l <id> out.png`. Needs Screen Recording permission for the terminal (granted on the owner's Mac).
- `~/Library/Application Support/Riptide/riptide.log` and `connectivity.json` show what the UI shows.

## Verified end to end on the owner's Mac (2026-12-06)

Launch + listen on 15927 (stable IPv6 only, IPv4 per interface); NAT-PMP/UPnP mapping 15927→en8 LAN address;
external TCP reachable on IPv4 and on the stable Ethernet IPv6; temporary IPv6 listening locally but blocked by the
firewall (in all-addresses mode); startup while qBittorrent holds 15927 → banner names qBittorrent (pid), external
success attributed to qBittorrent, then Retry after quitting it → recovered; status after app restarts; Wi-Fi
off/on → re-bind to the new stable address and recheck; checker unavailable → "Couldn't verify" + reason + last
success; Test Now. Simulated only: ISP prefix change (unit tests) and interface switch via the diagnostics
interface picker (stale warning + EdgeRouter command shown); wake from sleep was not exercised.

## Ideas / next steps

- Per-group bandwidth limits (libtorrent has no per-torrent peer class API; distribute a group budget across its torrents).
- Menu bar extra with speeds; completion notifications; watch folder; RSS.
- "Copy magnet link" (needs `make_magnet_uri` in the bridge); create-torrent UI (`rt_create_torrent` exists).
- Move data when changing group; per-torrent speed limits in the inspector (bridge has `rt_torrent_set_limits`).
- The Wi-Fi IPv4 mapping (external 15928 → .188) was "mapping created, not verified" on this router — worth a look
  if Wi-Fi seeding matters (EdgeRouter upnp2 port translation / firewall).
