#!/bin/bash
# Builds build/Riptide.app (release binary + bundled Homebrew dylibs, Info.plist with
# .torrent / magnet: handlers, icon, ad-hoc signature) and installs it to /Applications.
# A running Riptide is quit gracefully first (it saves resume data) and relaunched after.
#
#   scripts/build-app.sh               # build + install to /Applications
#   scripts/build-app.sh --no-install  # build only (build/Riptide.app)
set -euo pipefail
shopt -s nullglob   # Frameworks/*.dylib is empty when libtorrent is linked statically (vendor/)
INSTALL=1
[ "${1:-}" = "--no-install" ] && INSTALL=0

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Riptide.app"
VERSION="${RIPTIDE_VERSION:-0.1.0}"
BUILD_NUMBER="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)"

cd "$ROOT"
swift build -c release --product Riptide 2>&1 | grep -v "prohibited flag" || true
BIN="$(swift build -c release --show-bin-path)/Riptide"
[ -x "$BIN" ] || { echo "build failed: $BIN missing" >&2; exit 1; }

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Riptide"

# --- Bundle non-system dylibs (recursively) and make them @rpath-relative ---
copy_deps() {
  local target="$1"
  otool -L "$target" | tail -n +2 | awk '{print $1}' | while read -r dep; do
    case "$dep" in
      /opt/homebrew/*|/usr/local/*)
        local name; name="$(basename "$dep")"
        if [ ! -f "$APP/Contents/Frameworks/$name" ]; then
          cp -L "$dep" "$APP/Contents/Frameworks/$name"
          chmod u+w "$APP/Contents/Frameworks/$name"
          install_name_tool -id "@rpath/$name" "$APP/Contents/Frameworks/$name" 2>/dev/null
          copy_deps "$APP/Contents/Frameworks/$name"
        fi
        install_name_tool -change "$dep" "@rpath/$name" "$target" 2>/dev/null
        ;;
    esac
  done
}
copy_deps "$APP/Contents/MacOS/Riptide"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/Riptide" 2>/dev/null || true
for lib in "$APP/Contents/Frameworks/"*.dylib; do
  install_name_tool -add_rpath "@loader_path" "$lib" 2>/dev/null || true
done

# --- Icon ---
if [ ! -f "$ROOT/build/AppIcon.icns" ] || [ "$ROOT/scripts/make-icon.swift" -nt "$ROOT/build/AppIcon.icns" ]; then
  swift "$ROOT/scripts/make-icon.swift" "$ROOT/build/AppIcon.iconset" >/dev/null
  iconutil -c icns "$ROOT/build/AppIcon.iconset" -o "$ROOT/build/AppIcon.icns"
fi
cp "$ROOT/build/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

# --- Info.plist ---
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Riptide</string>
  <key>CFBundleDisplayName</key><string>Riptide</string>
  <key>CFBundleIdentifier</key><string>app.riptide.Riptide</string>
  <key>CFBundleExecutable</key><string>Riptide</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>27.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSLocalNetworkUsageDescription</key><string>Riptide connects to peers on your local network and finds other Macs running Riptide so you can send them torrents.</string>
  <key>NSBonjourServices</key><array><string>_riptide._tcp</string></array>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key><string>Magnet link</string>
      <key>CFBundleURLSchemes</key><array><string>magnet</string></array>
    </dict>
    <dict>
      <key>CFBundleURLName</key><string>Riptide command</string>
      <key>CFBundleURLSchemes</key><array><string>riptide</string></array>
    </dict>
  </array>
  <key>UTImportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeIdentifier</key><string>org.bittorrent.torrent</string>
      <key>UTTypeDescription</key><string>BitTorrent file</string>
      <key>UTTypeConformsTo</key><array><string>public.data</string></array>
      <key>UTTypeTagSpecification</key>
      <dict>
        <key>public.filename-extension</key><array><string>torrent</string></array>
        <key>public.mime-type</key><array><string>application/x-bittorrent</string></array>
      </dict>
    </dict>
  </array>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>BitTorrent file</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Default</string>
      <key>LSItemContentTypes</key><array><string>org.bittorrent.torrent</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST

# --- Extra bundle steps (scripts/bundle-steps/*.sh, run in name order with APP and ROOT set) ---
for step in "$ROOT"/scripts/bundle-steps/*.sh; do
  [ -x "$step" ] || continue
  echo "Bundle step: $(basename "$step")"
  APP="$APP" ROOT="$ROOT" "$step"
done

# --- Sign (ad-hoc; libraries first, then the app) ---
# Ad-hoc by default. RIPTIDE_SIGN_IDENTITY="<certificate name>" signs with that certificate instead (e.g. a
# self-signed code-signing certificate): builds then keep one identity, so macOS keeps Local Network / firewall
# permissions across updates. Gatekeeper still wants Developer ID + notarization for downloaded copies.
SIGN_ID="${RIPTIDE_SIGN_IDENTITY:--}"
for lib in "$APP/Contents/Frameworks/"*.dylib; do [ -e "$lib" ] && codesign --force --sign "$SIGN_ID" "$lib"; done
codesign --force --sign "$SIGN_ID" --identifier app.riptide.Riptide "$APP"
codesign --verify --deep --strict "$APP"

echo "Built $APP"
otool -L "$APP/Contents/MacOS/Riptide" | grep -E "rpath|homebrew" || true

if [ "$INSTALL" = 1 ]; then
  DEST=/Applications/Riptide.app
  WAS_RUNNING=0
  if pgrep -xq Riptide; then
    WAS_RUNNING=1
    echo "Quitting the running Riptide…"
    osascript -e 'tell application id "app.riptide.Riptide" to quit' >/dev/null 2>&1 || true
    for _ in $(seq 1 60); do pgrep -xq Riptide || break; sleep 0.5; done
    if pgrep -xq Riptide; then echo "Riptide didn't quit; not replacing it." >&2; exit 1; fi
  fi
  rm -rf "$DEST"
  ditto "$APP" "$DEST"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST" >/dev/null 2>&1 || true
  echo "Installed $DEST"
  if [ "$WAS_RUNNING" = 1 ]; then open "$DEST"; echo "Relaunched Riptide"; fi
fi
