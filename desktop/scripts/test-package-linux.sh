#!/usr/bin/env bash
# Offline test for package-linux.sh: verifies artifact naming, +x on AppImage,
# sha256 generation/verification, and failure when either bundle is missing.
#
#   desktop/scripts/test-package-linux.sh
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/package-linux.sh"
root="$(mktemp -d "${TMPDIR:-/tmp}/pkglinux.XXXXXX")"
trap 'rm -rf "$root"' EXIT
failures=0

fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
ok() { echo "ok: $*"; }

make_bundle() {
  local dir="$1"
  mkdir -p "$dir/deb" "$dir/appimage"
  printf 'fake-deb' >"$dir/deb/Arbiter_1.2.3_amd64.deb"
  printf 'fake-appimage' >"$dir/appimage/Arbiter_1.2.3_amd64.AppImage"
  chmod 0644 "$dir/appimage/Arbiter_1.2.3_amd64.AppImage"
}

# --- 1. both .deb and .AppImage are packaged and checksummed ------------------
d="$root/ok"
make_bundle "$d/bundle"
"$script" "$d/bundle" "$d/out" "1.2.3" "x86_64" >"$d/stdout" 2>"$d/stderr"

[ -f "$d/out/Arbiter-1.2.3-linux-x86_64.deb" ] \
  && ok "deb named Arbiter-<version>-linux-x86_64.deb" || fail "missing deb"
[ -f "$d/out/Arbiter-1.2.3-linux-x86_64.AppImage" ] \
  && ok "AppImage named Arbiter-<version>-linux-x86_64.AppImage" || fail "missing AppImage"
[ -x "$d/out/Arbiter-1.2.3-linux-x86_64.AppImage" ] \
  && ok "AppImage is executable" || fail "AppImage not executable"
(cd "$d/out" && sha256sum -c "Arbiter-1.2.3-linux-x86_64.deb.sha256" && sha256sum -c "Arbiter-1.2.3-linux-x86_64.AppImage.sha256") >/dev/null \
  && ok "sha256 files verify with relative paths" || fail "sha256 verification failed"

# --- 2. missing AppImage fails loudly -----------------------------------------
d2="$root/no-appimage"
make_bundle "$d2/bundle"
rm -f "$d2/bundle/appimage/"*
set +e
"$script" "$d2/bundle" "$d2/out" "1.2.3" "x86_64" >"$d2/stdout" 2>"$d2/stderr"
code=$?
set -e
[ "$code" -ne 0 ] && grep -q "AppImage" "$d2/stderr" \
  && ok "missing AppImage fails loudly" || fail "missing AppImage did not fail ($code)"

# --- 3. missing .deb fails loudly ---------------------------------------------
d3="$root/no-deb"
make_bundle "$d3/bundle"
rm -f "$d3/bundle/deb/"*
set +e
"$script" "$d3/bundle" "$d3/out" "1.2.3" "x86_64" >"$d3/stdout" 2>"$d3/stderr"
code=$?
set -e
[ "$code" -ne 0 ] && grep -q "\.deb" "$d3/stderr" \
  && ok "missing .deb fails loudly" || fail "missing .deb did not fail ($code)"

if [ "$failures" -ne 0 ]; then
  echo "$failures failure(s)" >&2
  exit 1
fi
echo "ALL PASS"
