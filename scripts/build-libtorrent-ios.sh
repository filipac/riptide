#!/bin/bash
# Builds static libtorrent-rasterbar + OpenSSL for iPadOS (device and simulator, arm64) into vendor-ios/<sdk>/,
# for the iPad app (iPad/project.yml). Same versions, checksums, patches and options as build-libtorrent.sh, whose
# verified downloads in vendor/downloads it reuses (run that first, or this fetches them).
#
#   scripts/build-libtorrent-ios.sh            # build what's missing
#   scripts/build-libtorrent-ios.sh --clean    # rebuild from scratch
#
# Output per SDK (iphoneos, iphonesimulator):
#   vendor-ios/<sdk>/include   boost, openssl, libtorrent headers
#   vendor-ios/<sdk>/lib       libtorrent-rasterbar.a (WebTorrent deps folded in), libssl.a, libcrypto.a
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Versions, URLs and checksums from the macOS script (single source of truth).
eval "$(grep -E '^(LIBTORRENT|OPENSSL|BOOST)_(VERSION|SHA256|URL)=' "$ROOT/scripts/build-libtorrent.sh")"
DL="$ROOT/vendor/downloads"
OUT="$ROOT/vendor-ios"
WORK="$OUT/work"
PATCHES="$ROOT/scripts/patches/libtorrent"
IOS_MIN="${IOS_DEPLOYMENT_TARGET:-17.0}"
JOBS="${JOBS:-$(sysctl -n hw.ncpu)}"
SDKS=(iphoneos iphonesimulator)

[ "${1:-}" = "--clean" ] && rm -rf "$OUT"
mkdir -p "$DL" "$WORK"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }
run() {
  local logfile="$1"; shift
  if ! "$@" >>"$logfile" 2>&1; then
    tail -n 40 "$logfile" >&2
    die "command failed (full log: $logfile): $*"
  fi
}
fetch() {
  local url="$1" want="$2" file="$DL/$(basename "$1")"
  if [ -f "$file" ] && [ "$(sha256 "$file")" = "$want" ]; then return; fi
  log "Downloading $(basename "$file")"
  curl -fL --retry 3 --progress-bar -o "$file.part" "$url"
  [ "$(sha256 "$file.part")" = "$want" ] || { rm -f "$file.part"; die "checksum mismatch for $url"; }
  mv "$file.part" "$file"
}

fetch "$BOOST_URL" "$BOOST_SHA256"
fetch "$OPENSSL_URL" "$OPENSSL_SHA256"
fetch "$LIBTORRENT_URL" "$LIBTORRENT_SHA256"

# Boost headers, once (header-only for libtorrent).
if [ ! -f "$WORK/boost/include/boost/version.hpp" ]; then
  log "boost headers"
  rm -rf "$WORK/boost" && mkdir -p "$WORK/boost/include"
  tar -xJf "$DL/$(basename "$BOOST_URL")" -C "$WORK/boost/include" --strip-components 1 "boost-$BOOST_VERSION/boost"
fi

for sdk in "${SDKS[@]}"; do
  dest="$OUT/$sdk"
  if [ -f "$dest/lib/libtorrent-rasterbar.a" ] && [ -f "$dest/lib/libssl.a" ]; then
    log "$sdk: up to date"
    continue
  fi
  sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
  if [ "$sdk" = iphoneos ]; then
    ossl_target=ios64-xcrun; min_flag="-mios-version-min=$IOS_MIN"
  else
    ossl_target=iossimulator-arm64-xcrun; min_flag="-mios-simulator-version-min=$IOS_MIN"
  fi

  # --- OpenSSL (static) ---
  src="$WORK/openssl-$sdk"; inst="$WORK/openssl-$sdk-install"
  rm -rf "$src" "$inst" && mkdir -p "$src"
  tar -xzf "$DL/$(basename "$OPENSSL_URL")" -C "$src" --strip-components 1
  log "OpenSSL $OPENSSL_VERSION ($sdk)"
  (
    cd "$src"
    run "$src.log" ./Configure "$ossl_target" no-shared no-module no-tests no-docs no-autoload-config no-asm \
      --prefix="$inst" --libdir=lib --openssldir=/etc/ssl "$min_flag"
    run "$src.log" make -j"$JOBS" build_libs
    run "$src.log" make install_dev
  )

  # --- libtorrent (static, same options as the macOS build) ---
  lsrc="$WORK/libtorrent-$sdk"; linst="$WORK/libtorrent-$sdk-install"
  rm -rf "$lsrc" "$linst" && mkdir -p "$lsrc"
  tar -xzf "$DL/$(basename "$LIBTORRENT_URL")" -C "$lsrc" --strip-components 1
  for p in "$PATCHES"/*.patch; do
    [ -f "$p" ] || continue
    patch -d "$lsrc" -p1 --forward --silent < "$p" || die "patch failed: $(basename "$p")"
  done
  log "libtorrent $LIBTORRENT_VERSION ($sdk)"
  run "$lsrc.log" cmake -S "$lsrc" -B "$lsrc/build" -G "Unix Makefiles" \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$sysroot" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_MIN" \
    -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$linst" \
    -DCMAKE_CXX_STANDARD=17 \
    -DBUILD_SHARED_LIBS=OFF \
    -Dencryption=ON -Ddeprecated-functions=ON -Dwebtorrent=ON \
    -Dpython-bindings=OFF -Dbuild_examples=OFF -Dbuild_tests=OFF -Dbuild_tools=OFF \
    -DOPENSSL_ROOT_DIR="$inst" -DOPENSSL_USE_STATIC_LIBS=TRUE \
    -DOPENSSL_INCLUDE_DIR="$inst/include" \
    -DOPENSSL_CRYPTO_LIBRARY="$inst/lib/libcrypto.a" -DOPENSSL_SSL_LIBRARY="$inst/lib/libssl.a" \
    -DBoost_INCLUDE_DIR="$WORK/boost/include" -DBoost_NO_BOOST_CMAKE=ON -DBoost_NO_SYSTEM_PATHS=ON \
    -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local" \
    -DCMAKE_FIND_FRAMEWORK=NEVER \
    -DCMAKE_FIND_ROOT_PATH="$inst;$WORK/boost"
  run "$lsrc.log" cmake --build "$lsrc/build" -j "$JOBS"
  run "$lsrc.log" cmake --install "$lsrc/build"

  rm -rf "$dest" && mkdir -p "$dest/lib" "$dest/include"
  deps=()
  while IFS= read -r a; do deps+=("$a"); done < <(find "$lsrc/build" -name '*.a' ! -name 'libtorrent-rasterbar.a' | sort)
  libtool -static -no_warning_for_no_symbols -o "$dest/lib/libtorrent-rasterbar.a" \
    "$linst/lib/libtorrent-rasterbar.a" ${deps[@]+"${deps[@]}"} 2>>"$lsrc.log"
  cp "$inst/lib/libssl.a" "$inst/lib/libcrypto.a" "$dest/lib/"
  cp -R "$WORK/boost/include/boost" "$inst/include/openssl" "$linst/include/libtorrent" "$dest/include/"
  sed -n 's/^Cflags: //p' "$linst/lib/pkgconfig/libtorrent-rasterbar.pc" | tr ' ' '\n' | sed -n 's/^-D//p' | sort \
    > "$dest/libtorrent-defines.txt"
  log "$sdk: $(lipo -info "$dest/lib/libtorrent-rasterbar.a" | sed 's/.*: //')"
done

[ "${KEEP_WORK:-0}" = 1 ] || rm -rf "$WORK"
log "Done: vendor-ios/iphoneos and vendor-ios/iphonesimulator"
