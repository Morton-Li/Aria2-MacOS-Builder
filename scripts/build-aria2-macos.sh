#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

usage() {
  cat <<'USAGE'
Build a standalone aria2c binary for macOS.

Environment variables:
  ARCH                         Target architecture: x86_64, arm64, or aarch64.
                               Defaults to the current machine architecture.
  ARIA2_VERSION                aria2 version, for example 1.37.0.
                               Defaults to the latest GitHub release.
  MACOSX_DEPLOYMENT_TARGET     Minimum macOS version. Defaults to 10.15 for x86_64
                               and 11.0 for arm64.
  ARIA2_BUILD_ROOT             Root for downloaded sources and build files.
                               Defaults to /private/tmp/aria2-macos-builder.
  BUILD_DIR                    Build directory. Defaults to
                               <ARIA2_BUILD_ROOT>/build/<arch>.
  SRC_DIR                      Source cache directory. Defaults to
                               <ARIA2_BUILD_ROOT>/sources.
  DIST_DIR                     Output directory. Defaults to dist.
  JOBS                         Parallel make jobs. Defaults to logical CPU count.

Dependency override variables:
  OPENSSL_VERSION              Default: 3.5.6
  ZLIB_VERSION                 Default: 1.3.2
  C_ARES_VERSION               Default: 1.34.6
  EXPAT_VERSION                Default: 2.8.1
  SQLITE_AUTOCONF_VERSION      Default: 3530000
  SQLITE_YEAR                  Default: 2026
  LIBSSH2_VERSION              Default: 1.11.1

Examples:
  ARCH=arm64 ./scripts/build-aria2-macos.sh
  ARCH=x86_64 ARIA2_VERSION=1.37.0 ./scripts/build-aria2-macos.sh
USAGE
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

need_tool() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "error: required tool '$1' was not found" >&2
    exit 1
  fi
}

need_tool curl
need_tool git
need_tool make
need_tool tar
need_tool clang
need_tool clang++

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "error: this build script must run on macOS" >&2
  exit 1
fi

ARCH="${ARCH:-$(uname -m)}"
case "$ARCH" in
  x86_64)
    CLANG_ARCH="x86_64"
    HOST="x86_64-apple-darwin"
    OPENSSL_TARGET="darwin64-x86_64-cc"
    DEFAULT_DEPLOYMENT_TARGET="10.15"
    ;;
  arm64|aarch64)
    ARCH="arm64"
    CLANG_ARCH="arm64"
    HOST="aarch64-apple-darwin"
    OPENSSL_TARGET="darwin64-arm64-cc"
    DEFAULT_DEPLOYMENT_TARGET="11.0"
    ;;
  *)
    echo "error: unsupported ARCH '$ARCH'; use x86_64 or arm64" >&2
    exit 1
    ;;
esac

MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-$DEFAULT_DEPLOYMENT_TARGET}"
export MACOSX_DEPLOYMENT_TARGET

JOBS="${JOBS:-$(sysctl -n hw.logicalcpu 2>/dev/null || echo 2)}"
ARIA2_BUILD_ROOT="${ARIA2_BUILD_ROOT:-/private/tmp/aria2-macos-builder}"
BUILD_DIR="${BUILD_DIR:-$ARIA2_BUILD_ROOT/build/$ARCH}"
SRC_DIR="${SRC_DIR:-$ARIA2_BUILD_ROOT/sources}"
DIST_DIR="${DIST_DIR:-$ROOT_DIR/dist}"
PREFIX="$BUILD_DIR/prefix"
STAMP_DIR="$BUILD_DIR/stamps"
LOG_DIR="$BUILD_DIR/logs"

OPENSSL_VERSION="${OPENSSL_VERSION:-3.5.6}"
ZLIB_VERSION="${ZLIB_VERSION:-1.3.2}"
C_ARES_VERSION="${C_ARES_VERSION:-1.34.6}"
EXPAT_VERSION="${EXPAT_VERSION:-2.8.1}"
SQLITE_AUTOCONF_VERSION="${SQLITE_AUTOCONF_VERSION:-3530000}"
SQLITE_YEAR="${SQLITE_YEAR:-2026}"
LIBSSH2_VERSION="${LIBSSH2_VERSION:-1.11.1}"

COMMON_CFLAGS="-arch $CLANG_ARCH -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET -O2 -pipe"
COMMON_CXXFLAGS="$COMMON_CFLAGS -stdlib=libc++"
COMMON_CPPFLAGS="-I$PREFIX/include"
COMMON_LDFLAGS="-arch $CLANG_ARCH -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET -L$PREFIX/lib"

export CC="clang"
export CXX="clang++"
export AR="ar"
export RANLIB="ranlib"
export CFLAGS="$COMMON_CFLAGS"
export CXXFLAGS="$COMMON_CXXFLAGS"
export CPPFLAGS="$COMMON_CPPFLAGS"
export LDFLAGS="$COMMON_LDFLAGS"
if command -v pkg-config >/dev/null 2>&1; then
  export PKG_CONFIG="${PKG_CONFIG:-pkg-config}"
else
  export PKG_CONFIG="${PKG_CONFIG:-false}"
fi
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"
export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig"

mkdir -p "$SRC_DIR" "$BUILD_DIR" "$PREFIX" "$STAMP_DIR" "$LOG_DIR" "$DIST_DIR"

log() {
  printf '\n==> %s\n' "$*"
}

download() {
  local url="$1"
  local output="$2"
  if [[ -f "$output" ]]; then
    return
  fi
  log "Downloading $(basename "$output")"
  curl -fL --retry 3 --retry-delay 2 "$url" -o "$output"
}

extract() {
  local archive="$1"
  local destination="$2"
  if [[ -d "$destination" ]]; then
    return
  fi
  mkdir -p "$destination.tmp"
  tar -xf "$archive" -C "$destination.tmp" --strip-components 1
  mv "$destination.tmp" "$destination"
}

run_logged() {
  local name="$1"
  shift
  log "$name"
  "$@" 2>&1 | tee "$LOG_DIR/${name//[^A-Za-z0-9_.-]/_}.log"
}

stamp_done() {
  [[ -f "$STAMP_DIR/$1.done" ]]
}

write_stamp() {
  touch "$STAMP_DIR/$1.done"
}

configure_make_install() {
  local stamp="$1"
  local src="$2"
  shift 2

  if stamp_done "$stamp"; then
    log "Skipping $stamp"
    return
  fi

  (
    cd "$src"
    run_logged "$stamp-configure" ./configure "$@"
    run_logged "$stamp-make" make -j"$JOBS"
    run_logged "$stamp-install" make install
  )
  write_stamp "$stamp"
}

resolve_aria2_version() {
  local requested="${ARIA2_VERSION:-}"
  if [[ -n "$requested" ]]; then
    echo "$requested"
    return
  fi

  local latest_json tag
  latest_json=""
  if [[ -n "${GITHUB_TOKEN:-}" ]]; then
    latest_json="$(curl -fsSL -H "Authorization: Bearer $GITHUB_TOKEN" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      https://api.github.com/repos/aria2/aria2/releases/latest 2>/dev/null || true)"
  else
    latest_json="$(curl -fsSL https://api.github.com/repos/aria2/aria2/releases/latest 2>/dev/null || true)"
  fi
  tag="$(printf '%s\n' "$latest_json" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
  if [[ -z "$tag" ]]; then
    tag="$(git ls-remote --tags --refs https://github.com/aria2/aria2.git 'refs/tags/release-*' |
      sed -n 's|.*refs/tags/release-||p' |
      sort -t. -k1,1n -k2,2n -k3,3n |
      tail -n 1)"
  fi
  if [[ -z "$tag" ]]; then
    echo "error: failed to resolve latest aria2 release from GitHub" >&2
    exit 1
  fi
  echo "${tag#release-}"
}

build_openssl() {
  local archive="$SRC_DIR/openssl-$OPENSSL_VERSION.tar.gz"
  local src="$BUILD_DIR/src/openssl-$OPENSSL_VERSION"
  download "https://www.openssl.org/source/openssl-$OPENSSL_VERSION.tar.gz" "$archive"
  extract "$archive" "$src"

  if stamp_done "openssl"; then
    log "Skipping openssl"
    return
  fi

  (
    cd "$src"
    run_logged "openssl-configure" ./Configure "$OPENSSL_TARGET" no-shared no-tests no-module no-dso \
      --prefix="$PREFIX" --openssldir="$PREFIX/ssl" \
      "-mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
    run_logged "openssl-make" make -j"$JOBS"
    run_logged "openssl-install" make install_sw
  )
  write_stamp "openssl"
}

build_zlib() {
  local archive="$SRC_DIR/zlib-$ZLIB_VERSION.tar.gz"
  local src="$BUILD_DIR/src/zlib-$ZLIB_VERSION"
  download "https://zlib.net/fossils/zlib-$ZLIB_VERSION.tar.gz" "$archive"
  extract "$archive" "$src"

  if stamp_done "zlib"; then
    log "Skipping zlib"
    return
  fi

  (
    cd "$src"
    run_logged "zlib-configure" env CHOST="$HOST" ./configure --static --prefix="$PREFIX"
    run_logged "zlib-make" make -j"$JOBS"
    run_logged "zlib-install" make install
  )
  write_stamp "zlib"
}

build_c_ares() {
  local archive="$SRC_DIR/c-ares-$C_ARES_VERSION.tar.gz"
  local src="$BUILD_DIR/src/c-ares-$C_ARES_VERSION"
  download "https://github.com/c-ares/c-ares/releases/download/v$C_ARES_VERSION/c-ares-$C_ARES_VERSION.tar.gz" "$archive"
  extract "$archive" "$src"
  configure_make_install "c-ares" "$src" \
    --host="$HOST" \
    --prefix="$PREFIX" \
    --disable-shared \
    --enable-static
}

build_expat() {
  local archive="$SRC_DIR/expat-$EXPAT_VERSION.tar.xz"
  local src="$BUILD_DIR/src/expat-$EXPAT_VERSION"
  local tag_version="${EXPAT_VERSION//./_}"
  download "https://github.com/libexpat/libexpat/releases/download/R_$tag_version/expat-$EXPAT_VERSION.tar.xz" "$archive"
  extract "$archive" "$src"
  configure_make_install "expat" "$src" \
    --host="$HOST" \
    --prefix="$PREFIX" \
    --disable-shared \
    --enable-static \
    --without-docbook \
    --without-examples \
    --without-tests
}

build_sqlite() {
  local archive="$SRC_DIR/sqlite-autoconf-$SQLITE_AUTOCONF_VERSION.tar.gz"
  local src="$BUILD_DIR/src/sqlite-autoconf-$SQLITE_AUTOCONF_VERSION"
  download "https://www.sqlite.org/$SQLITE_YEAR/sqlite-autoconf-$SQLITE_AUTOCONF_VERSION.tar.gz" "$archive"
  extract "$archive" "$src"
  configure_make_install "sqlite" "$src" \
    --host="$HOST" \
    --prefix="$PREFIX" \
    --disable-shared \
    --enable-static \
    --disable-readline
}

build_libssh2() {
  local archive="$SRC_DIR/libssh2-$LIBSSH2_VERSION.tar.gz"
  local src="$BUILD_DIR/src/libssh2-$LIBSSH2_VERSION"
  download "https://github.com/libssh2/libssh2/releases/download/libssh2-$LIBSSH2_VERSION/libssh2-$LIBSSH2_VERSION.tar.gz" "$archive"
  extract "$archive" "$src"

  if stamp_done "libssh2"; then
    log "Skipping libssh2"
    return
  fi

  (
    cd "$src"
    run_logged "libssh2-configure" ./configure \
      --host="$HOST" \
      --prefix="$PREFIX" \
      --disable-shared \
      --enable-static \
      --with-crypto=openssl \
      --with-libssl-prefix="$PREFIX" \
      --with-libz
    run_logged "libssh2-make" make -j"$JOBS"
    run_logged "libssh2-install" make install
  )
  write_stamp "libssh2"
}

build_aria2() {
  local version="$1"
  local archive="$SRC_DIR/aria2-$version.tar.xz"
  local src="$BUILD_DIR/src/aria2-$version"
  download "https://github.com/aria2/aria2/releases/download/release-$version/aria2-$version.tar.xz" "$archive"
  extract "$archive" "$src"

  if stamp_done "aria2"; then
    log "Skipping aria2"
    return
  fi

  (
    cd "$src"
    run_logged "aria2-configure" ./configure \
      --host="$HOST" \
      --prefix="$PREFIX" \
      --disable-shared \
      --enable-static \
      --disable-nls \
      --without-appletls \
      --with-openssl \
      --without-gnutls \
      --without-libgcrypt \
      --without-libgmp \
      --without-libnettle \
      --with-libcares \
      --with-sqlite3 \
      --with-libssh2 \
      --without-libxml2 \
      --with-libexpat \
      OPENSSL_CFLAGS="-I$PREFIX/include" \
      OPENSSL_LIBS="-L$PREFIX/lib -lssl -lcrypto" \
      LIBCARES_CFLAGS="-I$PREFIX/include" \
      LIBCARES_LIBS="-L$PREFIX/lib -lcares" \
      SQLITE3_CFLAGS="-I$PREFIX/include" \
      SQLITE3_LIBS="-L$PREFIX/lib -lsqlite3" \
      LIBSSH2_CFLAGS="-I$PREFIX/include" \
      LIBSSH2_LIBS="-L$PREFIX/lib -lssh2" \
      EXPAT_CFLAGS="-I$PREFIX/include" \
      EXPAT_LIBS="-L$PREFIX/lib -lexpat" \
      ZLIB_CFLAGS="-I$PREFIX/include" \
      ZLIB_LIBS="-L$PREFIX/lib -lz" \
      ARIA2_STATIC=yes \
      LIBS="-L$PREFIX/lib -lssh2 -lssl -lcrypto -lcares -lsqlite3 -lexpat -lz -framework Security"
    run_logged "aria2-make" make -j"$JOBS"
    run_logged "aria2-install" make install
  )
  write_stamp "aria2"
}

verify_binary() {
  local binary="$1"
  log "Verifying $binary"
  file "$binary"
  "$binary" --version

  local linked
  linked="$(otool -L "$binary")"
  printf '%s\n' "$linked"

  if printf '%s\n' "$linked" | grep -E '(/opt/homebrew|/usr/local|/opt/local|/sw|/Cellar|/MacPorts|/build/|/sources/)'; then
    echo "error: binary links against a non-system dynamic library" >&2
    exit 1
  fi
}

package_binary() {
  local version="$1"
  local installed="$PREFIX/bin/aria2c"
  local output="$DIST_DIR/aria2c-macos-$ARCH"
  local archive="$DIST_DIR/aria2c-macos-$ARCH.tar.gz"

  if [[ ! -x "$installed" ]]; then
    echo "error: failed to find installed aria2 binary under $PREFIX/bin" >&2
    exit 1
  fi

  cp "$installed" "$output"
  strip "$output" || true
  chmod 0755 "$output"
  verify_binary "$output"

  (
    cd "$DIST_DIR"
    tar -czf "$(basename "$archive")" "$(basename "$output")"
  )
  rm -f "$output"

  log "Built aria2 $version for macOS $ARCH"
  log "Archive: $archive"
}

main() {
  local aria2_version
  aria2_version="$(resolve_aria2_version)"

  log "Target architecture: $ARCH"
  log "Deployment target: macOS $MACOSX_DEPLOYMENT_TARGET"
  log "aria2 version: $aria2_version"
  log "Install prefix: $PREFIX"

  build_zlib
  build_openssl
  build_c_ares
  build_expat
  build_sqlite
  build_libssh2
  build_aria2 "$aria2_version"
  package_binary "$aria2_version"
}

main "$@"
