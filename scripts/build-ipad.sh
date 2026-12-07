#!/bin/bash
# Builds the iPad/iPhone app and installs it on a paired device (cable or network), then relaunches it.
# With a free Apple ID the install expires after 7 days: run this again to renew it.
#
#   scripts/build-ipad.sh                 # the first paired iPad that's connected
#   scripts/build-ipad.sh --iphone        # the first paired iPhone (it's one universal app)
#   IPAD=<udid> scripts/build-ipad.sh     # a specific device (xcrun devicectl list devices)
#   scripts/build-ipad.sh --simulator     # build for the simulator only
#
# Needs: Xcode, xcodegen (brew install xcodegen), iPad/Signing.local.xcconfig with DEVELOPMENT_TEAM = <team id>
# (a Personal Team works), and on the iPad: Developer Mode on, and the developer certificate trusted once
# (Settings ▸ General ▸ VPN & Device Management).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DD="${DERIVED_DATA:-$ROOT/.build/ipad}"

[ -f "$ROOT/vendor-ios/iphoneos/lib/libtorrent-rasterbar.a" ] || "$ROOT/scripts/build-libtorrent-ios.sh"
ICON="$ROOT/iPad/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
if [ ! -f "$ICON" ] || [ "$ROOT/scripts/make-icon.swift" -nt "$ICON" ]; then
  swift "$ROOT/scripts/make-icon.swift" --ios "$ICON" >/dev/null   # same drawing as the Mac icon, full-bleed
fi
xcodegen --quiet --spec "$ROOT/iPad/project.yml"

if [ "${1:-}" = "--simulator" ]; then
  xcodebuild -project "$ROOT/iPad/RiptidePad.xcodeproj" -scheme RiptidePad -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$DD" ARCHS=arm64 build | grep -E "error:|BUILD (SUCCEEDED|FAILED)" || true
  exit 0
fi

KIND=iPad
[ "${1:-}" = "--iphone" ] && KIND=iPhone
DEVICE="${IPAD:-$(xcrun devicectl list devices 2>/dev/null | awk -v kind="$KIND" '$0 ~ kind && /physical/ && /connected|available/ {for (i = 1; i <= NF; i++) if ($i ~ /^[0-9A-F]{8}-[0-9A-F]{16}$/) {print $i; exit}}')}"
[ -n "$DEVICE" ] || { echo "No connected ${KIND}: pair it in Xcode (Window ▸ Devices and Simulators) and keep it on the same network." >&2; exit 1; }

echo "Building for ${DEVICE}…"
xcodebuild -project "$ROOT/iPad/RiptidePad.xcodeproj" -scheme RiptidePad -configuration Release \
  -destination "id=$DEVICE" -derivedDataPath "$DD" -allowProvisioningUpdates build \
  | grep -E "error:|BUILD (SUCCEEDED|FAILED)|Provisioning Profile" || true
APP="$DD/Build/Products/Release-iphoneos/Riptide.app"
[ -d "$APP" ] || { echo "Build failed." >&2; exit 1; }

echo "Installing…"
xcrun devicectl device install app --device "$DEVICE" "$APP" >/dev/null
xcrun devicectl device process launch --terminate-existing --device "$DEVICE" app.riptide.RiptidePad >/dev/null \
  && echo "Installed and launched Riptide on the ${KIND}." \
  || echo "Installed. If it doesn't open: Settings ▸ General ▸ VPN & Device Management ▸ trust the developer certificate."
