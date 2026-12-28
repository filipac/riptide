# Riptide — agent handoff

Native macOS BitTorrent client (SwiftUI + libtorrent). Goals from the owner: fast seeding/downloading,
**groups**, a configurable **client identity** (look like a stable qBittorrent to trackers), Transmission-style
basics (queue, limits, ratio), **migration from Transmission** (the owner seeds ~74 torrents there), and
**incoming-port diagnostics** for their network. Keep v1 simple; performance first.

## Build, test, run

```bash
scripts/build-libtorrent.sh             # once: static libtorrent 2.1.3 (+ scripts/patches/libtorrent) + OpenSSL 3.5 + boost headers → vendor/ (~2 min; Xcode + cmake)
brew install libtorrent-rasterbar      # only for the fallback build (no vendor/): 2.1.x; pulls boost + openssl@4
swift build                             # debug
swift test                              # unit tests, real loopback swarm, importer and connectivity checks
scripts/build-app.sh                    # release build/Riptide.app → quits running Riptide, installs to /Applications, relaunches
scripts/build-app.sh --no-install       # bundle only
RIPTIDE_SIGN_IDENTITY="Riptide Self-Signed" scripts/build-app.sh   # sign with a (self-signed) certificate, not ad-hoc
scripts/build-app.sh --remote battle-station-2.local   # also install on the owner's laptop over SSH (key auth works)
RIPTIDE_REAL_TRANSMISSION=1 swift test --filter realTransmissionPlan   # read-only dry run on the real Transmission data
```

- **Other Macs:** `--remote <host>` (repeatable) checks SSH and the CPU arch, stops Riptide there with SIGTERM
  (Riptide quits like ⌘Q on SIGTERM and saves resume data; AppleScript over SSH would need an Automation prompt),
  rsyncs the bundle to /Applications (rsync doesn't quarantine, so Gatekeeper never asks; AirDrop does), and
  relaunches it if it was running. The owner's laptop is `battle-station-2.local` (display name battle-station).
- **vendor/ build (default):** static, universal, built for macOS 14 → the app has no non-system dylibs and runs on
  macOS 14+. `vendor/BUILD-INFO.txt` lists versions, checksums and defines. `Package.swift` puts `vendor/` first on the
  search paths (SwiftPM caches manifests, so no `if exists` check); after deleting `vendor/` run `swift package clean`.
- **Homebrew fallback:** `build-app.sh` copies the Homebrew dylibs (built for macOS 27) into `Contents/Frameworks`, so
  that bundle needs macOS 27; it lacks the libtorrent patch below. Linker warnings about `vendor/lib` are expected then.
- **libtorrent patch** (`scripts/patches/libtorrent/0001-expand-devices-prefer-exact-address.patch`, applied by
  build-libtorrent.sh and part of its rebuild stamp): `expand_devices` tied an explicit listen address to the first
  interface whose subnet contains it; with Ethernet and Wi-Fi on one LAN the Ethernet address got bound to Wi-Fi and
  every outgoing connection failed with EADDRNOTAVAIL ("Can't assign requested address"). Worth upstreaming.
- Deployment target is macOS 14 (`minimumMacOS`): stay within macOS 14 APIs or use `if #available`. `Package.swift`
  passes the real SDK version to the linker (otherwise binaries record SDK 14 and get the old look); bundle step
  `90-macos-versions.sh` sets `LSMinimumSystemVersion` and removes an empty Frameworks folder. Check with `vtool -show-build`.
- Bundle step `20-appintents.sh` runs `appintentsmetadataprocessor` so Shortcuts sees the App Intents (needs Xcode and
  Swift Build intermediates; it only warns if missing). Icon is drawn by `scripts/make-icon.swift`.
- libtorrent's ABI defines are hard-coded in `Package.swift` (`libtorrentDefines`) because SwiftPM drops pkg-config
  `-D` flags. If Homebrew bumps libtorrent, re-check `pkg-config --cflags libtorrent-rasterbar` against them.
- A debug binary can run outside the bundle: `RIPTIDE_STATE_DIR=/tmp/x .build/out/Products/Debug/Riptide`
  (use a scratch state dir so you don't touch the owner's real data).

## iPad and iPhone app (iPad/)

Downloads on iPadOS 27 (free Apple ID: installs expire after 7 days; renew with `scripts/build-ipad.sh`).
- **Build:** `scripts/build-libtorrent-ios.sh` (static libtorrent + OpenSSL for iphoneos/iphonesimulator into
  vendor-ios/, same version/patch/options/defines as the Mac) → `xcodegen --spec iPad/project.yml` →
  `scripts/build-ipad.sh` (builds, signs with `iPad/Signing.local.xcconfig` DEVELOPMENT_TEAM, installs and launches
  over the network via devicectl; the owner's iPad Pro 12.9" 6th gen is paired). Package.swift is untouched: the
  Xcode project compiles TorrentKit + CRiptideBridge itself (module map in iPad/Support/CRiptideBridge).
- **TorrentKit on iOS:** Mac-only code is fenced with `#if os(macOS)` (lsof port owners, ssh router, configd route
  lookups → en0 heuristic, the IPv6 flag ioctl in netinfo.c, Transmission group colours). Downloads default to
  Documents (Files ▸ On My iPad ▸ Riptide). The bridge sets libtorrent's pread_disk_io on both platforms (2.1's
  default wherever pread exists, so the Mac and its tests always ran on it; mmap's dirty pages would count toward
  the iPad's memory limit). The iPad once forced posix_disk_io: single-threaded (writes and piece hashes on the
  network thread), ~42 MB/s in the background vs ~87 MB/s with pread. Resume files
  are written to .tmp and renamed only after a checked close (a full iPad once left an empty .tmp).
- **App (iPad/Sources):** `PadModel` (1 s polling, Add sheet, actions, Send-to peers retried), `PadSharing`
  (receives Send to over Bonjour with TorrentKit's ShareMessage/ShareTransport), `PadViews` (split view list +
  detail with Files/Peers/Trackers/Info, Add sheet, Settings). Formatting.swift is shared with the Mac app.
- **Paths:** the sandbox path can change on reinstall; at launch `restoreSavedTorrents(movedPath:)` rewrites each
  resume file's save path before libtorrent looks for the files (old …/Documents → current Documents, picked folders
  that resolve elsewhere), so saved progress counts without hashing everything again (engine test
  `restoreWithMovedPathKeepsProgress`; re-pointing a running torrent with `resetSavePath` needs a `recheck`, test
  `resetSavePathFindsMovedFiles`). Folders picked in Files are security-scoped bookmarks, all re-opened at launch
  (torrents keep needing access). `DownloadFolders.currentPath` matches whole path components and the most
  specific bookmark. Only .../Containers/Data/Application/<UUID>/Documents is treated as an old sandbox.
  The bridge explicitly saves changed paths even for paused magnets. Overriding the path during restore
  doesn't set libtorrent's modified flag.
- **Resume data:** the app is usually killed, not quit (build-ipad.sh's relaunch, iPadOS ending a suspended app), so
  PadModel saves changed torrents' resume data every 30 s and on entering the background
  (`periodicResumeSaveKeepsProgressAfterAKill`). Without a usable save path libtorrent finds no files and shows 0 %;
  with stale resume data but files in place it re-checks them and finds the pieces. Send-to peers are saved in
  peers.json (state dir) and retried every 20 s while a torrent has none; receiving a torrent the iPad already has
  just reconnects (toast, no Add sheet). A relaunch during a LAN copy otherwise lost the Mac for good.
- **Background:** `DownloadContinuation` (PadBackground.swift) requests an iPadOS 26 `BGContinuedProcessingTask`
  after adding/resuming downloads and when the scene goes `.inactive`. Info.plist permits the wildcard
  `app.riptide.RiptidePad.downloads.*`, but each request must `register` its full id (`…downloads.<UUID>`) right
  before `submit`: registering the wildcard itself returns false (that's why it first never appeared). Default
  (queue) strategy; a request that hasn't started within 30 s is withdrawn. iPadOS shows the task as its own Lock
  Screen card (title, subtitle with % / sizes / speed / time left, Stop button) that can't be hidden. It ends when
  nothing downloads; expiry saves resume data. Setting "Keep downloading in the background" (`backgroundDownloads`).
- **Live Activity** (`LiveDownloadActivity`, PadLiveActivity.swift; views in the `RiptideLiveActivity` WidgetKit
  extension under iPad/Widget, attributes in iPad/Shared; `NSSupportsLiveActivities`): Riptide's own Lock Screen
  card (progress, sizes, speeds, peers, countdown, "Downloaded" final state kept 15 min). Shown only while no
  background task is running or requested (one card at a time; the owner saw both); started from the foreground,
  updated every 5 s, `staleDate` 60 s → "Paused until Riptide is open" once iPadOS suspends the app. Leftovers from
  a killed run are ended at launch. Setting "Show downloads on the Lock Screen" (`liveActivity`). Verified on the
  iPad (both cards appeared before the one-card rule). The free team provisions the extension automatically.
- **iPhone:** the same universal app (TARGETED_DEVICE_FAMILY 1,2, bundle id still app.riptide.RiptidePad so the
  iPad keeps its data); `scripts/build-ipad.sh --iphone` installs on the paired iPhone (the owner's iPhone 17 Pro
  Max, iOS 27.3). `ThisDevice` names the device in user-facing text. Both phone and tablet use short filter
  labels and share the Mac's torrent search within the active filter.
  The split view collapses to a stack by itself. Checked in the iPhone 18 Pro simulator (iOS 27.0); installed on
  the iPhone on 2026-12-07. A free team allows 3 apps per device: the owner chose to remove dev.pacurar.mirror.ios
  for Riptide (workoutadder and housecapture remain). The first launch right after install can fail with "profile
  has not been explicitly trusted" while iOS verifies the app; launching again works. Detail stats use
  `ViewThatFits` (one row, else two); names go through `Fmt.wrappable` (zero-width spaces after dots/underscores,
  so iOS wraps there instead of hyphenating mid-word). Simulator screenshots (Debug builds):
  `xcrun simctl launch <sim> app.riptide.RiptidePad -DebugMagnet "magnet:?xt=urn:btih:<40 hex>&dn=<name>"` adds
  that magnet paused and opens it; `xcrun simctl ui <sim> content_size accessibility-medium` squeezes layouts.
- **Cellular** (`settings.allowCellular`, default on; Settings ▸ Network ▸ Use cellular data): libtorrent's outgoing
  TCP isn't bound to the listen addresses but follows the system's default route, so Wi-Fi-only listening alone
  wouldn't keep it off cellular. Off → `EngineSettings.mobileNetworking` listens only on Wi-Fi/wired (never the
  all-interfaces fallback; "" when there's none) and sets `outgoing_interfaces` to that interface, so connections
  fail instead of using cellular; the status bar shows "Waiting for Wi-Fi". An `NWPathMonitor` re-applies listen /
  outgoing interfaces on every network change (before, the iOS app kept its launch-time addresses).
- **Log:** `PadLog` writes riptide.log in the app's Application Support/Riptide (background task, Live Activity,
  restore); read it with `xcrun devicectl device copy from --domain-type appDataContainer --domain-identifier
  app.riptide.RiptidePad --source "Library/Application Support/Riptide/riptide.log" --destination … --device <udid>`.
  `scripts/build-ipad.sh --simulator` builds arm64 only (vendor-ios has no x86_64 simulator slice).

## Feature modules (Sources/Riptide/Features/*)

`FeatureHub` (Features/Feature.swift) owns one instance per module; `AppFeature` gives each `start`, `tick` (1 s),
`handle(event)`, `stop` and `sidebarFilter(key)` hooks, called from AppModel. Modules own their folder, their JSON
state file in the state directory, and pure logic + tests under `Sources/TorrentKit/Features/<Area>/`. The UI was
pre-wired so modules could be built in isolation: sidebar (`SeedGoalSidebarRow`, `MissingDataSidebarRow`,
`TrackerSidebarSection`, `SidebarItem.tracker/feature`), Settings tabs (Trackers, Automation, RSS, Remote,
Blocklist), windows (RSS Feeds ⇧⌘R, Create Torrent ⌘N), context menu (Play, Locate Missing Files, Copy Magnet,
Export .torrent, Edit Trackers), inspector (`SeedGoalInspectorRow`), Statistics (`HistoryChartsSection`), unknown
riptide:// URLs (`URLCommands`). `AppModel.addTorrent(_:group:savePath:start:filePriorities:select:)` is the
programmatic add used by the Add sheet, watch folder, RSS and the Web API. `scripts/bundle-steps/*.sh` run during
bundling (after assembly, before signing).

State files per module (state directory): trackers.json, seedGoals.json, automation.json, notifications.json,
webapi.json, rss.json, blocklist.json (+ Blocklist/ downloads, GeoIP), history.json, media.json, creator.json
(trackers in the Keychain), stats.json.

Module notes: tracker mirrors are grouped when hosts share a tier; passkeys are masked everywhere (`TrackerURL.masked`,
RSS `SecretMasker`). The Web API's localhost bypass also requires a loopback Host header (DNS-rebinding). Watch
folders move handled files to the Trash. Play raises the file to priority 6 (libtorrent ignores 1–6 in sequential mode;
7 is random order). Created torrents skip dot-files (`CreateOptions.skipHiddenFiles`, bridge `skip_hidden`); Use Trackers From ▸ Public
Trackers fills `TrackerTiers.publicTrackers` (one tier each, so clients announce to all) and clears Private.
`riptide://` automation commands live in Features/Shortcuts (pause-all, resume-all, turtle, prioritize-downloads, add,
speeds… with x-callback-url).

Modules: Trackers (sidebar, bulk tracker edit, remove unregistered) + SeedGoals (per-tracker H&R goals), Automation
(watch folders, group rules, move on complete, speed schedule) + Notifications, WebAPI (qBittorrent v2 API), RSS,
Blocklist (lists, bans, GeoIP), History (charts), Media (Play, missing data), Creator (create/export/magnet),
Shortcuts (URL commands, App Intents).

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
- **Torrent id** starts as hex of `info_hashes.get_best()` (truncated v2 when available, otherwise v1).
  The bridge keeps that id per handle when a v1 magnet gets hybrid metadata. The original id owns the
  group, speed limits and resume file. On restore, a verified legacy v1 magnet and matching complete hybrid
  record become one v1-named resume file. The old magnet is backed up as `.fastresume.legacy`.
- **Session lifetime**: `TorrentSession.close()` waits for native calls and takes a final synchronous snapshot
  for each torrent. A queued save alert may predate the user's last change. For periodic saves and iOS
  suspension, `pollSnapshot(savingResumeData: true)` requests saves before the synchronous status query
  and drains the alerts that write the files. See `SessionLifecycleTests`.
- **Announces** use qBittorrent's defaults: `announce_to_all_trackers = false`, `announce_to_all_tiers = true`.
  The owner's private trackers list mirrors in one tier (FileList: filelist.io + thefl.org; SpeedApp: 3 domains);
  announcing to all of them hit the same tracker 2–3× per interval.
- **Network interface** (`EngineSettings.networkInterface`): nil = automatic = default-route interface only (default),
  `"*"` = all interfaces, or a BSD name. `listenInterfaces(snapshot:)` emits literal addresses (IPv4 of the interface +
  stable IPv6), re-evaluated by `AppModel.networkChanged` on every address change. Binding everything (`0.0.0.0`)
  made libtorrent announce from loopback and Wi-Fi too ("No route to host", duplicate announces). Diagnostics test
  the same interface.
- **Trackers tab** shows the result per local address (`rt_tracker_entry.endpoints`); an address that can't reach the
  tracker (e.g. IPv6 socket, IPv4-only tracker) is "skipped", not an error.
- **Table rows** (`TorrentRow`) carry only visible values, rounded, so unchanged torrents compare equal. Rebuilding
  rows from full statuses changed ~all 74 rows every second and made the list flicker while scrolling
  (`RIPTIDE_DEBUG_ROWS=1` logs row churn). Progress bars are drawn in SwiftUI (`ProgressBar`), not NSProgressIndicator.
- **Add sheet file selection**: .torrent entries carry `files` (pad files excluded, libtorrent indices kept) and
  `totalFileEntries`; the sheet builds a full-length priority array (4 = normal, 0 = skip). Magnets can be added
  paused so files are picked in the inspector once metadata arrives.
- **Prioritize downloads** (`settings.prioritizeDownloads`, `prioritizedUploadKBps`): while an unfinished download
  received data recently, `libtorrentSettings(downloadsActive: true)` caps `upload_rate_limit` (a stricter existing
  limit wins); the cap lifts as soon as no unfinished download is left. `AppModel.updateDownloadPriority` re-applies
  only on state changes.
- **Per-torrent speeds**: use Edit Speed Limits in the Mac inspector or context menu for one or more torrents.
  `SpeedLimitsSheet` and the Web API share `AppModel.setSpeedLimits` and `webapi.json` even with the server off.
  Rates are stored in bytes/s, with 0 for unlimited. An unchanged field preserves the latest per-torrent
  value, including any Web API update made while the sheet was open. Per-torrent limits apply to LAN peers.
- **Priority upload** (`TorrentMeta.priorityUpload`, context menu / inspector, `settings.priorityUploadOthersKBps`):
  while a priority torrent uploaded in the last 30 s, every other torrent gets a per-torrent upload cap
  (`UploadPriority.perTorrentCap`: the budget split over the others that are transferring; libtorrent has no
  per-torrent peer classes) combined with its own limit, and the prioritize-downloads global cap is lifted.
  Per-torrent limits persist in resume data, so caps are lifted at shutdown and all torrents are reset to their own
  limits once per launch. LAN peers (RFC 1918, fc00::/7, fe80::/10, loopback) are in libtorrent's unlimited local
  peer class by default; `AppModel.updateLocalNetworks` adds our own interfaces' public subnets (the ISP's IPv6
  /64) via `rt_session_set_local_networks` (defaults + extras as a peer class filter) on start and every network
  change. Before that, a laptop connected over our global IPv6 fell into the global class and the "local network
  first" cap throttled that path to 500 KB/s; with the fix a copy to a 5 GHz Wi-Fi laptop went from ~34 to ~42
  MB/s as shown in Riptide. (Measuring with `nettop -L 1` needs real timestamps: each call takes ~2.5 s.)
  Send to only offers IPv4 addresses when there are any (one path per peer). libtorrent tries µTP first for
  every outgoing peer (`torrent_peer::supports_utp` defaults to true; no per-peer TCP switch).
- **Riptide on the LAN** (`settings.riptideOnLAN`, default on; Settings ▸ Identity, iPad Settings): peers in the
  local peer class see `Riptide/<CFBundleShortVersionString>` in the extension handshake ("v") instead of the
  identity's user agent. A bridge plugin (`lan_name_plugin`, `rt_session_set_lan_client_name`) overwrites "v" in
  `add_handshake` (libtorrent fills it from user_agent first, then calls plugins) using the same ranges as
  `rt_session_set_local_networks`. Trackers and internet peers keep the identity; the peer ID (-qB…) is per torrent
  and can't differ per peer. Engine test `localPeersSeeTheLANClientName`.
- **Local network first** (`settings.lanUploadFirst`, default on, `lanInternetUploadKBps`): each tick the poller
  fetches peers of uploading torrents only; a local peer (`LocalNetwork.isLocal`) receiving data makes
  `libtorrentSettings(lanUploadActive:)` cap the global upload limit (held 30 s; strictest automatic cap wins).
  The global limit never reaches local peers, so only internet peers slow down. Engine tests prove both halves:
  `globalUploadLimitDoesNotReachLocalPeers`, `perTorrentUploadLimitReachesLocalPeers`. (Setting the deprecated
  `ignore_limits_on_local_network` to false crashed libtorrent in a test; don't.)
- **Remembered peers** (`TorrentMeta.manualPeers`, `AppModel.rememberPeers` / `retryManualPeers`): peers from Add Peer…
  and Send to are kept with the torrent and re-added every 20 s while it's unfinished, running and has no peers;
  cleared when it completes. Reason: libtorrent gives up on a peer after `max_failcount` (3) failed connects (with
  growing back-off) and, without tracker/DHT/PEX, nothing else finds it again; the owner's LAN copy sat at 0 %
  after the sender restarted several times. The bridge submits manual peers as `peer_info::tracker`, the only
  source that lowers a peer's failcount when re-added. Engine tests `reAddedPeerRecoversAfterTheSenderRestarted`
  and `deletedFileAndRecheckResumesTheDownload` (pause, delete, verify, resume) take ~15–20 s each.
- **Add Peer…** (context menu, inspector Peers tab; `PeerAddress`, `AppModel.addPeer`): IP, [IPv6] or host name
  (resolved with getaddrinfo), port defaults to ours. Private torrents never use LSD/DHT/PEX, so this is how they
  reach another computer on the LAN; libtorrent accepts manual peers for private torrents.
- **Send to other Macs** (`Features/Sharing`, `TorrentKit/Features/Sharing/ShareMessage.swift`): each Riptide advertises
  Bonjour `_riptide._tcp` (NWListener, computer name, TXT `id` = `sharingInstanceID` so it skips itself) and
  browses for others. Send = one connection, one frame (4-byte big-endian length + JSON: .torrent files + the
  sender's `localPeerAddresses()`), answered by a framed `ShareReply`. The receiver accepts only on-link senders
  (`LocalNetwork.isOnLink`), caps size/count, saves files under Caches/Riptide/Received, opens the normal Add sheet
  with a note (never adds by itself), and keeps a 1 h peer hint per info-hash: once that torrent is in the list and
  running, it connects to the sender (`tick`). Info.plist has NSLocalNetworkUsageDescription + NSBonjourServices.
  Items carry a .torrent or a magnet link. The Add sheet's "Download on" picker (shown when other Macs are found)
  sends the opened .torrent files / magnets there instead of adding them (no peer addresses: this Mac has no data).
  Toolbar: `SendToToolbarButton` (popover of device tiles, AirDrop-style; "Sent" checkmark, no success alert). Verified end to end with the owner's
  laptop (send → Add sheet there → it connected back and copied over the LAN). `MoveToApplications` offers to move
  the app into /Applications when run elsewhere (handles App Translocation via SecTranslocateCreateOriginalPathForURL);
  verified on the laptop: moved, Downloads copy trashed, relaunched from /Applications.
- **Shown rates**: libtorrent rates are decaying averages; `TorrentStatus.shownRate` reports 0 for paused torrents and
  for downloads with nothing left, so finished torrents don't linger as downloading (list, totals, cap).
- **Active filter** = any up/down traffic in the last 10 s (`AppModel.transferring`), so rows don't flap.
- **Sidebar filters**: Recently Downloaded = completed within `settings.recentDownloadsHours` (`TorrentStatus.completed(since:)`,
  Completed column); Type section = Private / Public from the private flag (`rt_torrent_status.is_private`).
- **Public torrents** (`TorrentMeta.noSeeding`, Add sheet / inspector / context menu, `settings.publicByDefault` for
  non-private torrents): `AppModel.enforcePublicTorrents` stops the torrent once complete and again if restarted.
- **Search** (`TorrentKit/Library/Search.swift`, `SearchQuery`): names and query are split into words (dots, `_`, `-`
  are separators; case and accents ignored). Each typed word must match a word start (inside a word from 4 chars, or
  3 with digits); words may run together ("spiderman" ↔ Spider-Man). Typos (1 edit for 4–6 chars, 2 from 7, first
  letter must match, never for words with digits) are used only when nothing in the current view matches exactly.
  `SearchQuery.Cache` reuses matching positions while the query and ordered names stay the same. Each poll
  reads current statuses so progress and speeds keep updating.
- **Tracker errors**: the tracker's own text ("Unregistered torrent") lives in `announce_infohash.message`; libtorrent's
  `last_error` is only "tracker sent a failure message". Events carry URL + reason separately; `AppModel.trackerErrors`
  (id → reason) is cleared by `trackerReply` events and drives the "Tracker errors" sidebar filter and row status.
- **Statistics window** (`StatsView`, `TorrentKit/Library/Statistics.swift`): session counters come from libtorrent
  `session_stats_alert` (payload/wire bytes, peers) every 2 s and are folded into `stats.json` (`AllTimeStats`).
  Library totals sum per-torrent lifetime counters (they include Transmission history). Transmission's own
  `stats.json` is shown read-only.
- **List modes** (UserDefaults `listMode`): compact `Table`, detailed `List` rows, card `LazyVGrid` with ⌘1/⌘2/⌘3.
  `TorrentListLayout` adapts to the measured list width. Compact switches to Detailed below 740 pt and both
  switch to Grid below 400 pt. Only explicit choices persist. A manual choice takes effect immediately and
  automatic sizing resumes at the next breakpoint. Below 740 pt the window puts filters in a popover.
  When the area next to the sidebar drops below 740 pt the inspector moves under the list.
  All share `TorrentRow`, `TorrentContextMenu`, `SortKey` and `model.sortOrder`, which persists (`sortKey`,
  `sortAscending` defaults). Columns use `TableColumn(_:sortUsing: SortKey.x.natural)` so the first click sorts
  descending (text/ETA/queue ascending). Double-click opens the inspector; Show in Finder is in the context menu.
- **Download queue scope**: libtorrent gives finished torrents queue position −1. The UI only offers queue moves for
  downloads and shows "–" for seeds. Mac and Web API multi-selection moves use a fresh queue snapshot to
  preserve ordering regardless of the visible sort or the order of the requested ids.
- **Menu bar mode** (`MenuBar.swift`): `MenuBarExtra(.window)` panel; `DockVisibility` switches the activation policy
  to `.accessory` when no titled window is visible (prefs `menuBarEnabled`, `menuBarHideDock`, `menuBarSpeeds`,
  `menuBarActivityDot`), opt-in Open at login via `SMAppService`. On macOS 27 menu bar items are drawn by MenuBarAgent,
  so they don't appear in `CGWindowList`; the owner uses a menu bar manager that may hide new items. A MenuBarExtra
  label shows only its first Image (as a template) plus Text, so the green activity dot is drawn into one non-template
  NSImage whose drawing handler uses `labelColor` (resolves to the menu bar's appearance; verified on a dark bar).
- **Menu bar panel closing** (`MenuBarPanelControl`): SwiftUI closes the MenuBarExtra panel (state + icon highlight
  in sync) only when it resigns key or the icon is clicked. On macOS 27 the panel opened without becoming key, so
  it's made key on appear (outside clicks now close it natively). The icon can't be clicked from code: the real
  NSStatusBarButton has no target/action, performClick and posted mouse events do nothing, and every display has a
  replica NSStatusBarWindow. Buttons that open windows therefore `orderOut` the panel; the icon may stay highlighted
  until the next click (the owner accepted that). `riptide://debug/windows` logs every window to riptide.log.
- **Mini window** (`MiniWindow.swift`, ⇧⌘M, toolbar, menu bar panel, `riptide://window/mini`): an `NSPanel`
  (`.utilityWindow`, subrole `AXFloatingWindow`, no full-screen button) hosting `MiniWindowView`; Active/All filter
  (`miniShowAll`), pin (`miniPinned`, on by default → `.floating` level; unpinned, AeroSpace re-tiling covers it), mode survives relaunch (`miniWindowOpen`), frame autosave
  `RiptideMiniWindow`. Doesn't keep the Dock icon. **AeroSpace gotcha**: its `nonidempotentNativeTabSwapHeuristic`
  treats "one window of an app gone + one new" within one refresh as a native tab switch and gives the new window
  the old one's tile (and `on-window-detected` never runs). So swaps never close the outgoing window directly:
  `MiniWindowController.retire` makes it transparent/click-through and closes it 1 s later. Verified with
  `aerospace list-windows` (mini = floating, main = tiled both ways).
- **Appearance** (`Appearance.swift`, Settings ▸ General): System / Light / Dark via `NSApp.appearance`, default
  `appearance` key.
- **Session transfer**: status bar shows `sessionCounters` payload next to the speeds; per torrent, `AppModel`
  keeps each torrent's lifetime counters at first sight (`sessionBaseline`) because libtorrent's session counters
  reset on pause. Compact table has `TableColumnCustomization` (header right-click hides/shows, drag reorders,
  JSON in the `tableColumns` default); Session Download/Upload columns are hidden by default.
- **TV shows / movie collections** (`TorrentKit/Features/Media/MediaCatalog.swift`, `Features/Media/MediaSidebar.swift`):
  `ReleaseInfo.parse` reads scene names (season markers → show + seasons; else title up to the release year or first
  quality tag; neither → not media). Movies group by the shortest *specific* shared title prefix (two real words, a
  whole title, or one ≥5-letter word shared by ≥3), named by the members' common prefix. `AppModel.catalog` is
  rebuilt only when the id/name set changes; sidebar items `.show`, `.season`, `.collection`.
- **Swarm Map** (sidebar ▸ Swarm Map, inspector ▸ Map tab; `Features/Swarm/SwarmMapView.swift`,
  `TorrentKit/Features/Swarm/SwarmLayout.swift`): Canvas + TimelineView (30 fps, paused with Reduce Motion). This Mac
  in the middle, up to 12 active torrents on a ring, up to 14 busy peers (≥ 1 KB/s payload) fanned around each.
  Nodes are placed by slot, not speed rank (`SlotAllocator` + `SwarmSlots`): a node keeps its slot while present and
  8 s after, newcomers take free slots (fastest first), capacity grows in tiers (ring 1/2/4/8/12, fans 6/10/14,
  Map tab 8/16/28) and never shrinks while shown, so nothing reshuffles as speeds change (the owner asked for this);
  dashes flow outward green (upload) / inward blue (download), width and speed log-scaled; labels for up to
  28/torrents peers per torrent (min 4, max 14; 12 in the Map tab); local peers get a teal
  ring; hover shows a card, clicking a torrent opens the inspector. Data comes from its own timer while a map is
  visible (`mapAppeared/Disappeared`, `pollMap`: statuses + peers at `mapRefreshInterval`, Refresh menu 2/1/½/¼ s;
  ¼ s also sets libtorrent `tick_interval` 250 ms, which is when rates are recomputed). Drawing is 60 fps; each line
  keeps an eased rate and an accumulated dash phase in `SwarmMotion.flow` (phase = time × speed jumped whenever a
  rate changed). ~20–25 % of a core with the map open at ¼ s; the Map tab shows the torrent in the middle, idle peers faded. Hooks: `riptide://map`,
  `riptide://map/<id|busiest>`. Peer rates are payload rates (bridge `payload_down/up_speed`).
- **Main window**: the inspector starts hidden (`showInspector = false`); toolbar actions are separate
  `ToolbarItemGroup`s (a `Divider` in a toolbar renders as an empty slot on the glass toolbar).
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
- **SwiftUI layout gotchas**: keep the main window's outer `GeometryReader` and height-only minimum. A root minimum
  width fought NSSplitView's column minimums and AppKit aborted ("more Update Constraints in Window passes than
  there are views"). Measure panel space before adding each panel to avoid a resize loop. Status bar/banners
  have fixed heights and zero min width. `Table` takes ≤10 columns per builder block (split with `Group`).
  `GroupBox` inside a grouped `Form` clips; use `Card` (ConnectivityView.swift).
- Text interpolation of ports must use `String(port)`/`verbatim:` or the locale prints "15.927".

## Owner's environment (relevant for testing)

Imported on 2026-12-06: all 74 Transmission torrents (73 FileList, 1 SpeedApp), seeding from Riptide.
Mac behind a Ubiquiti EdgeRouter X, dual-stack. Ethernet `en8` (USB 2.5G LAN, default route), Wi-Fi `en0`. Peer port
15927. `WAN6_IN` allows TCP+UDP 15927 to the stable Ethernet IPv6. Router does NAT-PMP + UPnP. qBittorrent is installed
(also uses 15927). Transmission (macOS app) held the 74 torrents in groups "Seriale" (~/Media/TV) and "Filme"
(~/Media/Movies). Wi-Fi gets a new stable IPv6 + IPv4 after reconnecting.

## Router integration (EdgeRouter over SSH)

`TorrentKit/Network/EdgeRouterSSH.swift` parses `show configuration commands`, finds the WAN6_IN accept rule for the
peer port (and other rules aimed at the same address) and the static IPv4 port forward, and builds EdgeOS commands
from validated values only; `RouterSSH` runs `/usr/bin/ssh` (BatchMode, accept-new host key, user's key/config).
Changes run as a `vyatta-cfg-cmd-wrapper` begin/…/commit/save session after the user confirms a preview
(`RouterManager`, Settings ▸ Network ▸ Router, "Fix on Router…" on the stale warning); auto-update is opt-in.
The owner's router: EdgeRouter X, EdgeOS v3.0.1, `ubnt@192.168.1.1` with key auth; WAN6_IN rule 51 = peer port 15927
(rule 50 = Transmission's 64734); port-forward rule 4 for 15927 pointed at 192.168.1.198 (stale) on 2026-12-06.

## Verification hooks

- `riptide://window/mini` toggles the mini window; `riptide://debug/windows` logs all windows (class, key, level, frame);
  `riptide://map` opens the Swarm Map, `riptide://map/busiest` the busiest torrent's inspector Map tab. Accessibility is granted to the terminal, so a small AXUIElement
  script can read window subroles/sizes; `aerospace debug-windows --window-id <id>` shows how AeroSpace classified one.
- `open riptide://connectivity/test` (Test Now), `riptide://connectivity/retry` (Retry listening),
  `riptide://settings/<general|transfers|speed|network|identity>`, `riptide://stats`, `riptide://window/open|close`.
- `RIPTIDE_DEBUG_ROWS=1` logs table row churn; `NSRunningApplication.activationPolicy` shows Dock vs menu-bar mode.
- `RIPTIDE_PORTCHECK_HOST=portcheck.invalid` (e.g. `open --env …`) simulates the checker being down.
- Menu bar: `screencapture -x -R<x>,0,<w>,40 out.png` captures the menu bar strip (window IDs don't work there).
- Screenshots: `swift scripts/window-id.swift Riptide` prints window IDs (id, width, height, title) for
  `screencapture -x -o -l <id> out.png`. Needs Screen Recording permission for the terminal (granted on the owner's Mac).
- `~/Library/Application Support/Riptide/riptide.log` and `connectivity.json` show what the UI shows.

## Verified end to end on the owner's Mac (2026-12-06)

Launch + listen on 15927 (default-route interface: Ethernet IPv4 + stable IPv6); NAT-PMP/UPnP mapping 15927→en8 LAN address;
external TCP reachable on IPv4 and on the stable Ethernet IPv6; temporary IPv6 listening locally but blocked by the
firewall (in all-addresses mode); startup while qBittorrent holds 15927 → banner names qBittorrent (pid), external
success attributed to qBittorrent, then Retry after quitting it → recovered; status after app restarts; Wi-Fi
off/on → re-bind to the new stable address and recheck; checker unavailable → "Couldn't verify" + reason + last
success; Test Now. Simulated only: ISP prefix change (unit tests) and interface switch via the diagnostics
interface picker (stale warning + EdgeRouter command shown); wake from sleep was not exercised.

## Ideas / next steps

- 15 FileList torrents report "Unregistered torrent" (deleted on the tracker); the owner paused them.
- Agent follow-ups not done: Play could use piece deadlines (bridge) for true streaming; sync/maindata always sends
  full updates; `riptide://add` adds without a sheet (decide whether to require confirmation); Resume All = Start All.

- Per-group bandwidth limits (libtorrent has no per-torrent peer class API; distribute a group budget across its torrents).
- Move data when changing group.
- The Wi-Fi IPv4 mapping (external 15928 → .188) was "mapping created, not verified" on this router — worth a look
  if Wi-Fi seeding matters (EdgeRouter upnp2 port translation / firewall).
