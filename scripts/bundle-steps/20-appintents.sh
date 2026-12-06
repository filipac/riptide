#!/bin/bash
# Generates Contents/Resources/Metadata.appintents so Shortcuts, Spotlight and Siri see Riptide's App Intents
# (Sources/Riptide/Features/Shortcuts/AppIntents.swift). Xcode does this in its "Extract App Intents metadata"
# build phase; SwiftPM doesn't, so we run the same tool on what `swift build -c release` left behind:
#   - <Module>-primary.swiftconstvalues  Swift Build emits these (-emit-const-values) for every Swift target
#   - Riptide.SwiftFileList               the target's sources
#   - Riptide_dependency_info.dat         ld's dependency info (the tool checks AppIntents.framework is linked)
# Problems only print a warning: the app still works, the intents just won't be listed (riptide:// URLs still work).
# Env: APP (Riptide.app), ROOT (repo root). Optional: RIPTIDE_BUILD_CONFIG (default release).
set -uo pipefail

warn() { echo "warning: App Intents metadata not generated: $*" >&2; exit 0; }

: "${APP:?}" "${ROOT:?}"
MODULE=Riptide
BINARY="$APP/Contents/MacOS/$MODULE"
OUTPUT="$APP/Contents/Resources"
CONFIG="${RIPTIDE_BUILD_CONFIG:-release}"

PROCESSOR="$(xcrun --find appintentsmetadataprocessor 2>/dev/null)" || warn "appintentsmetadataprocessor not found (needs Xcode, not only the Command Line Tools)"
[ -x "$BINARY" ] || warn "$BINARY is missing"

# Swift Build layout: .build/out/Products/Release → .build/out/Intermediates.noindex/<Package>.build/Release/<Target>-p.build/Objects-normal/<arch>
BIN_DIR="$(cd "$ROOT" && swift build -c "$CONFIG" --show-bin-path 2>/dev/null)" || warn "swift build --show-bin-path failed"
CONFIG_NAME="$(basename "$BIN_DIR")"
INTERMEDIATES="$(dirname "$(dirname "$BIN_DIR")")/Intermediates.noindex"
ARCHS="$(lipo -archs "$BINARY" 2>/dev/null)" || warn "can't read the architectures of $BINARY"

OBJ_DIR=""
for arch in $ARCHS; do
  for dir in "$INTERMEDIATES"/*/"$CONFIG_NAME/$MODULE-p.build/Objects-normal/$arch"; do
    [ -d "$dir" ] && { OBJ_DIR="$dir"; break 2; }
  done
done
[ -n "$OBJ_DIR" ] || warn "no Swift Build intermediates under $INTERMEDIATES (SwiftPM's native build system doesn't emit const values)"

SOURCES="$OBJ_DIR/$MODULE.SwiftFileList"
DEPENDENCY_INFO="$OBJ_DIR/${MODULE}_dependency_info.dat"
[ -f "$SOURCES" ] || warn "$SOURCES is missing"
[ -f "$DEPENDENCY_INFO" ] || warn "$DEPENDENCY_INFO is missing"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/riptide-appintents.XXXXXX")" || warn "mktemp failed"
trap 'rm -rf "$WORK"' EXIT
find "$OBJ_DIR" -maxdepth 1 -name '*.swiftconstvalues' > "$WORK/const-values.list"
[ -s "$WORK/const-values.list" ] || warn "no .swiftconstvalues in $OBJ_DIR (is SWIFT_ENABLE_EMIT_CONST_VALUES off?)"

# Same arguments Xcode passes (AppIntentsMetadata.xcspec), with values read from the built binary.
MIN_OS="$(vtool -show-build "$BINARY" 2>/dev/null | awk '/minos/ { print $2; exit }')"
[ -n "$MIN_OS" ] || warn "can't read the deployment target of $BINARY"
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist" 2>/dev/null)" || warn "no CFBundleIdentifier in Info.plist"
SWIFT="$(xcrun --find swift)"
TOOLCHAIN="${SWIFT%/usr/bin/swift}"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
XCODE_BUILD="$(xcodebuild -version 2>/dev/null | awk '/Build version/ { print $3 }')"
TRIPLES=()
for arch in $ARCHS; do TRIPLES+=(--target-triple "$arch-apple-macos$MIN_OS"); done

if ! "$PROCESSOR" \
    --toolchain-dir "$TOOLCHAIN" \
    --module-name "$MODULE" \
    --sdk-root "$SDK" \
    --xcode-version "${XCODE_BUILD:-unknown}" \
    --platform-family macOS \
    --deployment-target "$MIN_OS" \
    --bundle-identifier "$BUNDLE_ID" \
    --output "$OUTPUT" \
    "${TRIPLES[@]}" \
    --binary-file "$BINARY" \
    --dependency-file "$DEPENDENCY_INFO" \
    --stringsdata-file "$WORK/ExtractedAppShortcutsMetadata.stringsdata" \
    --source-file-list "$SOURCES" \
    --swift-const-vals-list "$WORK/const-values.list" \
    --compile-time-extraction \
    --deployment-aware-processing \
    --no-app-shortcuts-localization \
    > "$WORK/processor.log" 2>&1; then
  cat "$WORK/processor.log" >&2
  warn "appintentsmetadataprocessor failed"
fi
grep -iE "warning|error" "$WORK/processor.log" >&2 || true

ACTIONS="$OUTPUT/Metadata.appintents/extract.actionsdata"
[ -f "$ACTIONS" ] || { cat "$WORK/processor.log" >&2; warn "the tool produced no $ACTIONS"; }
INTENTS="$(plutil -extract actions raw -o - "$ACTIONS" 2>/dev/null | tr '\n' ' ')"
SHORTCUTS="$(plutil -extract autoShortcuts raw -o - "$ACTIONS" 2>/dev/null)"
[ -n "$INTENTS" ] || warn "Metadata.appintents lists no intents (stale build intermediates?)"
echo "App Intents: ${INTENTS}(${SHORTCUTS:-0} App Shortcuts)"
