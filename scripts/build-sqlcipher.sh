#!/usr/bin/env bash
# Build SQLCipher (community edition) as a static, position-independent library
# that exqlite's NIF links in place of the SQLite amalgamation it normally
# bundles (BND-8, docs/database-encryption.md).
#
# Why a script: exqlite ships plain SQLite. Full-database encryption needs the
# NIF built against SQLCipher, which exqlite supports through its
# `EXQLITE_USE_SYSTEM` / `EXQLITE_SYSTEM_CFLAGS` / `EXQLITE_SYSTEM_LDFLAGS`
# build variables. This script produces the library and an `exqlite.env` file
# exporting exactly those variables; `scripts/test-sqlcipher.sh` and the release
# build source it.
#
# Cipher (SQLCipher 4 defaults, via OpenSSL libcrypto EVP):
#   AES-256-CBC, HMAC-SHA512 page MACs, PBKDF2-HMAC-SHA512 (256000 iterations,
#   skipped for a raw `x'<64 hex>'` key), 4096-byte pages. Every one is an
#   OpenSSL-provided primitive, so with OPENSSL_CONF/OPENSSL_MODULES pointing at
#   the FIPS provider (see docs/fips-release.md) it runs on that provider.
#
# Usage: scripts/build-sqlcipher.sh [--prefix DIR] [--src-cache DIR]
#                                   [--openssl-include DIR] [--openssl-lib DIR]
#
#   --prefix DIR           Install the library under DIR (default: $PWD/_build/sqlcipher).
#   --src-cache DIR        Where the source tarball is cached (default: DIR/src).
#   --openssl-include DIR  Directory containing openssl/evp.h (default: system).
#   --openssl-lib DIR      Directory containing libcrypto.{so,a} (default: system).
#   TCLSH_CMD=...          A tclsh (SQLCipher generates its amalgamation with Tcl).
#
# Needs: curl, tclsh, gcc/cc, make, OpenSSL headers (libssl-dev /
# openssl-devel) or --openssl-include.
set -euo pipefail

SQLCIPHER_VERSION="4.21.0" # SQLite 3.54.1 core
SQLCIPHER_SHA256="d5dbdde14020dcfaf30467b76481d3ea69abfd587197ada3faa56da85749895e"

prefix="${PWD}/_build/sqlcipher"
src_cache=""
ossl_include=""
ossl_lib=""

while [ $# -gt 0 ]; do
  case "$1" in
    --prefix) prefix="$2"; shift 2 ;;
    --src-cache) src_cache="$2"; shift 2 ;;
    --openssl-include) ossl_include="$2"; shift 2 ;;
    --openssl-lib) ossl_lib="$2"; shift 2 ;;
    --print-version) echo "SQLCIPHER_VERSION=${SQLCIPHER_VERSION}"; exit 0 ;;
    -h | --help) sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

src_cache="${src_cache:-${prefix}/src}"
tclsh="${TCLSH_CMD:-$(command -v tclsh || command -v tclsh8.6 || true)}"
[ -n "$tclsh" ] || { echo "build-sqlcipher: tclsh not found (set TCLSH_CMD)" >&2; exit 1; }

mkdir -p "$prefix" "$src_cache"
prefix="$(cd "$prefix" && pwd)"
src_cache="$(cd "$src_cache" && pwd)"

if [ -f "${prefix}/lib/libsqlcipher.a" ] && [ -f "${prefix}/VERSION" ] &&
  [ "$(cat "${prefix}/VERSION")" = "$SQLCIPHER_VERSION" ]; then
  echo "build-sqlcipher: ${SQLCIPHER_VERSION} already built in ${prefix}"
else
  tarball="${src_cache}/sqlcipher-${SQLCIPHER_VERSION}.tar.gz"
  if [ ! -f "$tarball" ]; then
    curl -fsSL -o "$tarball" \
      "https://github.com/sqlcipher/sqlcipher/archive/refs/tags/v${SQLCIPHER_VERSION}.tar.gz"
  fi
  echo "${SQLCIPHER_SHA256}  ${tarball}" | sha256sum -c - >/dev/null ||
    { echo "build-sqlcipher: checksum mismatch for ${tarball}" >&2; rm -f "$tarball"; exit 1; }

  work="$(mktemp -d "${TMPDIR:-/tmp}/sqlcipher-build.XXXXXX")"
  trap 'rm -rf "$work"' EXIT
  tar xzf "$tarball" -C "$work" --strip-components=1
  cd "$work"

  cflags="-DSQLITE_HAS_CODEC -DSQLCIPHER_CRYPTO_OPENSSL -DSQLITE_TEMP_STORE=2"
  cflags="$cflags -DSQLITE_EXTRA_INIT=sqlcipher_extra_init"
  cflags="$cflags -DSQLITE_EXTRA_SHUTDOWN=sqlcipher_extra_shutdown"
  [ -z "$ossl_include" ] || cflags="$cflags -I${ossl_include}"
  ldflags="-lcrypto"
  [ -z "$ossl_lib" ] || ldflags="-L${ossl_lib} -lcrypto"

  # Same feature set exqlite compiles its bundled amalgamation with, so Ash /
  # Ecto behave identically on both builds (deps/exqlite/Makefile).
  features="-DSQLITE_THREADSAFE=1 -DSQLITE_USE_URI=1 -DSQLITE_LIKE_DOESNT_MATCH_BLOBS=1"
  features="$features -DSQLITE_DQS=0 -DHAVE_USLEEP=1 -DSQLITE_ENABLE_FTS3=1"
  features="$features -DSQLITE_ENABLE_FTS3_PARENTHESIS=1 -DSQLITE_ENABLE_FTS4=1"
  features="$features -DSQLITE_ENABLE_FTS5=1 -DSQLITE_ENABLE_GEOPOLY=1"
  features="$features -DSQLITE_ENABLE_MATH_FUNCTIONS=1 -DSQLITE_ENABLE_RTREE=1"
  features="$features -DSQLITE_OMIT_DEPRECATED=1 -DSQLITE_ENABLE_DBSTAT_VTAB=1"
  features="$features -DSQLITE_ENABLE_STAT4=1 -DSQLITE_ENABLE_UPDATE_DELETE_LIMIT=1"
  features="$features -DSQLITE_ENABLE_COLUMN_METADATA=1 -DSQLITE_SOUNDEX=1"

  ./configure --with-tempstore=yes --disable-shared --enable-static \
    --with-tclsh="$tclsh" CFLAGS="$cflags" LDFLAGS="$ldflags" >configure.log 2>&1 ||
    { tail -20 configure.log >&2; exit 1; }
  make sqlite3.c >make.log 2>&1 || { tail -20 make.log >&2; exit 1; }

  mkdir -p "${prefix}/lib" "${prefix}/include"
  # shellcheck disable=SC2086
  ${CC:-cc} -c -fPIC -O2 -DNDEBUG=1 $cflags $features sqlite3.c -o sqlite3.o
  ar rcs "${prefix}/lib/libsqlcipher.a" sqlite3.o
  cp sqlite3.h "${prefix}/include/sqlite3.h"
  echo "$SQLCIPHER_VERSION" >"${prefix}/VERSION"
  cd - >/dev/null
fi

# The variables exqlite's Makefile reads (deps/exqlite/Makefile).
ldflags_nif="${prefix}/lib/libsqlcipher.a"
[ -z "$ossl_lib" ] || ldflags_nif="$ldflags_nif -L${ossl_lib}"
ldflags_nif="$ldflags_nif -lcrypto -lm -ldl -lpthread"
cat >"${prefix}/exqlite.env" <<EOF
export EXQLITE_USE_SYSTEM=1
export EXQLITE_SYSTEM_CFLAGS="-I${prefix}/include"
export EXQLITE_SYSTEM_LDFLAGS="${ldflags_nif}"
EOF
echo "build-sqlcipher: SQLCipher ${SQLCIPHER_VERSION} -> ${prefix}/lib/libsqlcipher.a"
echo "build-sqlcipher: source ${prefix}/exqlite.env, then: mix deps.compile exqlite --force"
