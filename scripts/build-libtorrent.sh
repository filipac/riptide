#!/bin/bash
# Builds static libtorrent-rasterbar + OpenSSL and fetches boost headers into vendor/ (gitignored), so
# Riptide links no Homebrew dylibs and runs on older macOS. Package.swift searches vendor/ before Homebrew,
# so once vendor/include and vendor/lib exist, `swift build` / `scripts/build-app.sh` use them.
#
#   scripts/build-libtorrent.sh           # build what's missing or outdated (a no-op when up to date)
#   scripts/build-libtorrent.sh --clean   # delete build outputs (keeps verified downloads), then build
#
# Environment:
#   ARCHS                     architectures, default "arm64 x86_64" (universal); "arm64" halves the build time
#   MACOSX_DEPLOYMENT_TARGET  default 14.0
#   JOBS                      parallel jobs, default: number of CPUs
#   KEEP_WORK=1               keep source/build trees in vendor/work (deleted after a successful build otherwise)
#
# Needs Xcode (clang, lipo, libtool), cmake and perl at build time; nothing from Homebrew at run time.
# Sources are the official release tarballs, pinned by SHA-256:
#   libtorrent-rasterbar  GitHub release asset (same version and checksum as Homebrew's formula)
#   OpenSSL               GitHub release asset, 3.5 LTS
#   boost                 GitHub release asset (b2-nodocs); headers only - libtorrent needs no boost libraries
set -euo pipefail

LIBTORRENT_VERSION=2.1.3
LIBTORRENT_SHA256=de05681acc564651211b4351af7d633a7a225587f0604611d657729dec299ae6
LIBTORRENT_URL="https://github.com/arvidn/libtorrent/releases/download/v$LIBTORRENT_VERSION/libtorrent-rasterbar-$LIBTORRENT_VERSION.tar.gz"

OPENSSL_VERSION=3.5.10
OPENSSL_SHA256=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz"

BOOST_VERSION=1.92.0
BOOST_SHA256=ea7b982002cc9dfbe59b0b217b206f470dc75f3de0bb2973d844118934d82411
BOOST_URL="https://github.com/boostorg/boost/releases/download/boost-$BOOST_VERSION/boost-$BOOST_VERSION-b2-nodocs.tar.xz"

# The public compile definitions libtorrent must export (from its generated libtorrent-rasterbar.pc).
# Keep in sync with `libtorrentDefines` in Package.swift: the bridge must be compiled with the same ABI defines.
EXPECTED_DEFINES="BOOST_ASIO_NO_DEPRECATED BOOST_SYSTEM_USE_UTF8 OPENSSL_NO_DTLS1 OPENSSL_NO_SSL2 OPENSSL_NO_SSL3 \
OPENSSL_NO_TLS1 OPENSSL_NO_TLS1_1 TORRENT_ABI_VERSION=2 TORRENT_SSL_PEERS TORRENT_USE_LIBCRYPTO TORRENT_USE_OPENSSL"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR="$ROOT/vendor"
DL="$VENDOR/downloads"   # verified tarballs, kept across --clean
WORK="$VENDOR/work"      # extracted sources and build trees
STAGE="$VENDOR/stage"    # per-component install prefixes + .stamp files
PATCHES="$(cd "$(dirname "$0")" && pwd)/patches/libtorrent"   # local libtorrent fixes
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
export SDKROOT="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"   # same SDK as swift build, for CMake and OpenSSL
ARCHS="${ARCHS:-arm64 x86_64}"
JOBS="${JOBS:-$(sysctl -n hw.ncpu)}"
read -r -a ARCH_LIST <<< "$ARCHS"

if [ "${1:-}" = "--clean" ]; then
  rm -rf "$WORK" "$STAGE" "$VENDOR/include" "$VENDOR/lib"
fi
mkdir -p "$DL" "$STAGE"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }

# run <logfile> <command...>: quiet unless it fails, then show the end of the log.
run() {
  local logfile="$1"; shift
  if ! "$@" >>"$logfile" 2>&1; then
    tail -n 40 "$logfile" >&2
    die "command failed (full log: $logfile): $*"
  fi
}

fetch() { # url sha256 file
  local url="$1" want="$2" file="$DL/$(basename "$1")"
  if [ -f "$file" ] && [ "$(sha256 "$file")" = "$want" ]; then return; fi
  log "Downloading $(basename "$file")"
  curl -fL --retry 3 --progress-bar -o "$file.part" "$url"
  local got; got="$(sha256 "$file.part")"
  if [ "$got" != "$want" ]; then
    rm -f "$file.part"
    die "checksum mismatch for $url (expected $want, got $got)"
  fi
  mv "$file.part" "$file"
}

# A component is rebuilt when its stamp (versions, target, archs, the build function's own source and the
# stamps of what it depends on) changes, so editing a build function below triggers a rebuild of it.
stamp_of() { # component extra...
  local c="$1"; shift
  { declare -f "build_$c"; echo "$* $MACOSX_DEPLOYMENT_TARGET $ARCHS"; } | shasum -a 256 | cut -d' ' -f1
}
up_to_date() { [ -f "$STAGE/$1/.stamp" ] && [ "$(cat "$STAGE/$1/.stamp")" = "$2" ]; }

# --- boost (headers only) ---
build_boost() {
  local out="$STAGE/boost"
  rm -rf "$out" && mkdir -p "$out/include"
  tar -xJf "$DL/$(basename "$BOOST_URL")" -C "$out/include" --strip-components 1 "boost-$BOOST_VERSION/boost"
  [ -f "$out/include/boost/version.hpp" ] || die "boost headers missing after extraction"
}

# --- OpenSSL (static libssl/libcrypto, one build per arch, merged with lipo) ---
# OPENSSLDIR is /etc/ssl so the default verify paths are macOS's CA bundle (/etc/ssl/cert.pem; libtorrent also
# loads it explicitly on Apple platforms). no-autoload-config keeps OpenSSL from reading /etc/ssl/openssl.cnf
# (LibreSSL's file) or any other config at startup.
build_openssl() {
  local out="$STAGE/openssl" arch src inst
  rm -rf "$out" && mkdir -p "$out/lib"
  for arch in "${ARCH_LIST[@]}"; do
    src="$WORK/openssl-$arch"; inst="$WORK/openssl-$arch-install"
    rm -rf "$src" "$inst" && mkdir -p "$src"
    tar -xzf "$DL/$(basename "$OPENSSL_URL")" -C "$src" --strip-components 1
    log "  OpenSSL $OPENSSL_VERSION ($arch)"
    (
      cd "$src"
      run "$src.log" ./Configure "darwin64-$arch-cc" no-shared no-module no-tests no-docs no-autoload-config \
        --prefix="$inst" --libdir=lib --openssldir=/etc/ssl "-mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
      run "$src.log" make -j"$JOBS" build_libs
      run "$src.log" make install_dev
    )
  done
  local first="$WORK/openssl-${ARCH_LIST[0]}-install"
  for lib in libssl.a libcrypto.a; do
    local inputs=()
    for arch in "${ARCH_LIST[@]}"; do inputs+=("$WORK/openssl-$arch-install/lib/$lib"); done
    lipo -create "${inputs[@]}" -output "$out/lib/$lib"
  done
  # One set of headers serves all slices; OpenSSL's generated headers (configuration.h) are the same for the
  # 64-bit Darwin targets. Fail loudly if a future version makes them differ.
  for arch in "${ARCH_LIST[@]}"; do
    diff -r "$first/include" "$WORK/openssl-$arch-install/include" >/dev/null ||
      die "OpenSSL headers differ between ${ARCH_LIST[0]} and $arch; build one arch (ARCHS=arm64)"
  done
  cp -R "$first/include" "$out/include"
}

# --- libtorrent-rasterbar (static, universal in one CMake build) ---
# Same options as Homebrew's formula (C++17, encryption, deprecated functions = ABI 2, WebTorrent on), so the
# library has the same features and public defines; only static instead of shared.
build_libtorrent() {
  local out="$STAGE/libtorrent" src="$WORK/libtorrent" inst="$WORK/libtorrent-install"
  rm -rf "$out" "$src" "$inst" && mkdir -p "$src" "$out/lib"
  tar -xzf "$DL/$(basename "$LIBTORRENT_URL")" -C "$src" --strip-components 1
  # Local fixes (scripts/patches/libtorrent/*.patch), applied in name order. See each patch for why.
  local p
  for p in "$PATCHES"/*.patch; do
    [ -f "$p" ] || continue
    patch -d "$src" -p1 --forward --silent < "$p" || die "patch failed: $(basename "$p")"
  done
  local archs; archs="$(echo "$ARCHS" | tr ' ' ';')"
  run "$src.log" cmake -S "$src" -B "$src/build" -G "Unix Makefiles" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$inst" \
    -DCMAKE_OSX_ARCHITECTURES="$archs" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" \
    -DCMAKE_CXX_STANDARD=17 \
    -DBUILD_SHARED_LIBS=OFF \
    -Dencryption=ON -Ddeprecated-functions=ON -Dwebtorrent=ON \
    -Dpython-bindings=OFF -Dbuild_examples=OFF -Dbuild_tests=OFF -Dbuild_tools=OFF \
    -DOPENSSL_ROOT_DIR="$STAGE/openssl" -DOPENSSL_USE_STATIC_LIBS=TRUE \
    -DBoost_INCLUDE_DIR="$STAGE/boost/include" -DBoost_NO_BOOST_CMAKE=ON -DBoost_NO_SYSTEM_PATHS=ON \
    -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local" \
    -DCMAKE_FIND_FRAMEWORK=NEVER
  # Make sure nothing was picked up from Homebrew.
  if grep -E '^(OPENSSL|Boost)_[A-Z_]*(DIR|LIBRARY|LIBRARIES):' "$src/build/CMakeCache.txt" |
    grep -E '/opt/homebrew|/usr/local' >&2; then
    die "libtorrent's CMake found Homebrew's OpenSSL or boost; see $src/build/CMakeCache.txt"
  fi
  log "  libtorrent $LIBTORRENT_VERSION ($ARCHS)"
  run "$src.log" cmake --build "$src/build" -j "$JOBS"
  run "$src.log" cmake --install "$src/build"
  # Every define libtorrent's own sources were compiled with (public ones + TORRENT_BUILDING_LIBRARY etc.).
  sed -n 's/^CXX_DEFINES = //p' "$src/build/CMakeFiles/torrent-rasterbar.dir/flags.make" | tr ' ' '\n' |
    sed -n 's/^-D//p' | sort > "$out/compile-defines.txt"
  cp -R "$inst/include" "$out/include"
  mkdir -p "$out/lib/pkgconfig"
  cp "$inst/lib/pkgconfig/libtorrent-rasterbar.pc" "$out/lib/pkgconfig/"
  # WebTorrent's static dependencies (libdatachannel, libjuice, usrsctp) aren't installed by CMake; fold them into
  # libtorrent-rasterbar.a so it is self-contained like the shared library (one -ltorrent-rasterbar either way).
  local deps=()
  while IFS= read -r a; do deps+=("$a"); done < <(find "$src/build" -name '*.a' ! -name 'libtorrent-rasterbar.a' | sort)
  libtool -static -no_warning_for_no_symbols -o "$out/lib/libtorrent-rasterbar.a" \
    "$inst/lib/libtorrent-rasterbar.a" ${deps[@]+"${deps[@]}"} 2>>"$src.log"
  printf '%s\n' ${deps[@]+"${deps[@]}"} | sed "s|^$src/build/||" > "$out/merged-archives.txt"
}

# Public -D flags from the generated pkg-config file, sorted, one per line.
defines_of() { sed -n 's/^Cflags: //p' "$1" | tr ' ' '\n' | sed -n 's/^-D//p' | sort; }

# --- build what's outdated ---
fetch "$BOOST_URL" "$BOOST_SHA256"
fetch "$OPENSSL_URL" "$OPENSSL_SHA256"
fetch "$LIBTORRENT_URL" "$LIBTORRENT_SHA256"

boost_stamp="$(stamp_of boost "$BOOST_VERSION $BOOST_SHA256")"
openssl_stamp="$(stamp_of openssl "$OPENSSL_VERSION $OPENSSL_SHA256")"
patches_sum="$(cat "$PATCHES"/*.patch 2>/dev/null | shasum -a 256 | cut -d' ' -f1)"
libtorrent_stamp="$(stamp_of libtorrent "$LIBTORRENT_VERSION $LIBTORRENT_SHA256 $boost_stamp $openssl_stamp $patches_sum")"
final_stamp="$(echo "$boost_stamp $openssl_stamp $libtorrent_stamp $EXPECTED_DEFINES" | shasum -a 256 | cut -d' ' -f1)"

if [ -f "$VENDOR/lib/.stamp" ] && [ "$(cat "$VENDOR/lib/.stamp")" = "$final_stamp" ]; then
  log "vendor/ is up to date (libtorrent $LIBTORRENT_VERSION, OpenSSL $OPENSSL_VERSION, boost $BOOST_VERSION; macOS $MACOSX_DEPLOYMENT_TARGET; $ARCHS)"
  exit 0
fi

# Something changes: drop the assembled tree first so a failed build leaves Package.swift on Homebrew,
# never on a half-updated vendor/.
rm -rf "$VENDOR/lib" "$VENDOR/include" "$VENDOR/include.tmp" "$VENDOR/lib.tmp"
mkdir -p "$WORK"

for component in boost openssl libtorrent; do
  stamp_var="${component}_stamp"
  if up_to_date "$component" "${!stamp_var}"; then
    log "$component: up to date"
    continue
  fi
  log "Building $component"
  "build_$component"
  echo "${!stamp_var}" > "$STAGE/$component/.stamp"
done

# --- check the ABI defines against what the bridge is compiled with ---
defines_of "$STAGE/libtorrent/lib/pkgconfig/libtorrent-rasterbar.pc" > "$STAGE/libtorrent/defines.txt"
expected="$(printf '%s\n' $EXPECTED_DEFINES | sort)"
if [ "$(cat "$STAGE/libtorrent/defines.txt")" != "$expected" ]; then
  echo "libtorrent was built with these public defines:" >&2
  cat "$STAGE/libtorrent/defines.txt" >&2
  die "they differ from EXPECTED_DEFINES; update it and libtorrentDefines in Package.swift"
fi

# --- assemble vendor/include + vendor/lib (what Package.swift uses) ---
log "Assembling vendor/include and vendor/lib"
clone() { cp -Rc "$@" 2>/dev/null || cp -R "$@"; }   # APFS clones: instant, no extra space
mkdir -p "$VENDOR/include.tmp" "$VENDOR/lib.tmp"
clone "$STAGE/boost/include/boost" "$STAGE/openssl/include/openssl" "$STAGE/libtorrent/include/libtorrent" "$VENDOR/include.tmp/"
clone "$STAGE/openssl/lib/libssl.a" "$STAGE/openssl/lib/libcrypto.a" "$STAGE/libtorrent/lib/libtorrent-rasterbar.a" "$VENDOR/lib.tmp/"
clone "$STAGE/libtorrent/lib/pkgconfig" "$VENDOR/lib.tmp/"
mv "$VENDOR/include.tmp" "$VENDOR/include"
mv "$VENDOR/lib.tmp" "$VENDOR/lib"
cp "$STAGE/libtorrent/defines.txt" "$VENDOR/libtorrent-defines.txt"

minos="$(otool -arch "${ARCH_LIST[0]}" -l "$VENDOR/lib/libtorrent-rasterbar.a" | awk '/minos/ {v = $2} END {print v}')"
{
  echo "libtorrent-rasterbar $LIBTORRENT_VERSION  sha256 $LIBTORRENT_SHA256"
  echo "OpenSSL              $OPENSSL_VERSION  sha256 $OPENSSL_SHA256"
  echo "boost (headers)      $BOOST_VERSION  sha256 $BOOST_SHA256"
  echo "deployment target    macOS $MACOSX_DEPLOYMENT_TARGET (libtorrent objects: minos $minos)"
  echo "architectures        $(lipo -archs "$VENDOR/lib/libtorrent-rasterbar.a")"
  echo "public defines       $(tr '\n' ' ' < "$VENDOR/libtorrent-defines.txt")"
  echo "libtorrent compiled with: $(tr '\n' ' ' < "$STAGE/libtorrent/compile-defines.txt")"
  echo "merged into libtorrent-rasterbar.a: $(tr '\n' ' ' < "$STAGE/libtorrent/merged-archives.txt")"
} > "$VENDOR/BUILD-INFO.txt"
echo "$final_stamp" > "$VENDOR/lib/.stamp"

[ "${KEEP_WORK:-0}" = 1 ] || rm -rf "$WORK"
cat "$VENDOR/BUILD-INFO.txt"

# SwiftPM tracks the headers and libraries a build used, not new files earlier on the search path, so an existing
# .build would keep the objects/binaries made against the previous libraries (e.g. Homebrew's).
if [ -d "$ROOT/.build" ]; then
  log "Cleaning .build (built against the previous libraries)"
  swift package --package-path "$ROOT" clean
fi
log "Done. swift build now compiles against vendor/include and links the static libraries in vendor/lib."
