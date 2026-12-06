#!/bin/bash
# Bundle step: make the bundle's version metadata match its binaries.
# - LSMinimumSystemVersion = the highest `minos` of Contents/MacOS/Riptide and the bundled dylibs: 14.0 when
#   built against the static libraries in vendor/ (scripts/build-libtorrent.sh), 27.0 with Homebrew's dylibs.
# - The executable's recorded SDK version: Swift Build records the deployment target instead when SDKROOT isn't
#   set (see Package.swift), and AppKit/SwiftUI then run the app in compatibility mode on newer macOS.
# Removes Contents/Frameworks when nothing was bundled into it (static build).
set -euo pipefail
: "${APP:?APP must point to Riptide.app}"
BIN="$APP/Contents/MacOS/Riptide"

highest() { sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1; }
field_of() { vtool -show-build "$2" | awk -v f="$1" '$1 == f {print $2}' | highest; }   # minos|sdk, max over slices

minimum="$(
  field_of minos "$BIN"
  for lib in "$APP/Contents/Frameworks/"*.dylib; do if [ -e "$lib" ]; then field_of minos "$lib"; fi; done
)"
minimum="$(echo "$minimum" | highest)"
[ -n "$minimum" ] || { echo "can't read the deployment target of $BIN" >&2; exit 1; }
/usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion $minimum" "$APP/Contents/Info.plist"
echo "  LSMinimumSystemVersion $minimum"

sdk="$(xcrun --sdk macosx --show-sdk-version)"
recorded="$(field_of sdk "$BIN")"
if [ "$(printf '%s\n%s\n' "$recorded" "$sdk" | highest)" != "$recorded" ]; then
  vtool -set-build-version macos "$(field_of minos "$BIN")" "$sdk" -replace -output "$BIN.tmp" "$BIN"
  mv "$BIN.tmp" "$BIN"
  echo "  recorded SDK version $recorded -> $sdk"
fi

rmdir "$APP/Contents/Frameworks" 2>/dev/null || true
