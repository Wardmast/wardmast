#!/usr/bin/env bash
# Sign the release artifacts for the in-app updater and write the update manifest
# (docs/self-update.md, "Feed format and signing").
#
#   scripts/sign-update-manifest.sh <tag> <assets-dir> <out-file>
#
# Reads the private key (an Ed25519 PEM) from $UPDATE_SIGNING_KEY — in CI a
# repository secret, NEVER a file in the repo — and the key id from
# $UPDATE_SIGNING_KEY_ID (default k1; it must match a line in
# apps/wardmast_cli/priv/update_public_keys.txt).
#
# With no key the script prints a warning and exits 0 WITHOUT writing <out-file>:
# the release still publishes, just without a signed update (the in-app updater
# then reports "no update manifest"; users update by downloading the package).
#
# Looks in <assets-dir> for the tarballs the release workflow publishes:
#   arbiter-<tag>-linux.tar.gz          -> linux-x86_64
#   arbiter-<tag>-darwin-arm64.tar.gz   -> darwin-arm64
#   arbiter-<tag>-darwin-x86_64.tar.gz  -> darwin-x86_64
# and signs, per artifact, exactly this text (it must match
# WardmastCli.Cmd.ReleaseDeploy.AppUpdate.Manifest.statement/2):
#
#   wardmast-update/v1
#   tag=<tag>
#   platform=<platform>
#   asset=<file name>
#   sha256=<hex>
#   size=<bytes>
set -euo pipefail

usage="usage: sign-update-manifest.sh <tag> <assets-dir> <out-file>"
tag="${1:?$usage}"
assets="${2:?$usage}"
out="${3:?$usage}"
key_id="${UPDATE_SIGNING_KEY_ID:-k1}"

if [ -z "${UPDATE_SIGNING_KEY:-}" ]; then
  echo "::warning title=Update artifacts not signed::UPDATE_SIGNING_KEY is not set, so ${tag} publishes no signed update manifest. The release is otherwise complete; the desktop app will not offer an in-app update for it. See docs/self-update.md (Signing key) to create the key and the secret."
  exit 0
fi

# Only plain vX.Y.Z tags are signed: a pre-release is never offered by the updater.
if ! printf '%s' "$tag" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$'; then
  echo "::notice title=Prerelease not signed::$tag is not a plain vX.Y.Z tag, so it gets no signed update manifest (sign-update-manifest: not a plain vX.Y.Z tag; not signing). The updater never offers a prerelease."
  exit 0
fi

# Ed25519 signing needs `pkeyutl -rawin` (OpenSSL 3.x). macOS's /usr/bin/openssl
# is LibreSSL and rejects it, so look for a capable one: $OPENSSL, PATH, Homebrew.
openssl_bin=""
# OPENSSL_FALLBACKS (space-separated paths) overrides the Homebrew list; tests point it at a nonexistent path (an empty value is unset by System.cmd).
fallbacks="${OPENSSL_FALLBACKS-/opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl}"
# shellcheck disable=SC2086
for cand in "${OPENSSL:-}" openssl $fallbacks; do
  [ -n "$cand" ] || continue
  if "$cand" pkeyutl -help 2>&1 | grep -q -- '-rawin'; then
    openssl_bin="$cand"
    break
  fi
done
if [ -z "$openssl_bin" ]; then
  echo "sign-update-manifest: needs an openssl whose pkeyutl supports -rawin (OpenSSL 3.x; macOS's LibreSSL does not). Install one (brew install openssl@3) or set OPENSSL=/path/to/openssl" >&2
  exit 1
fi
openssl() { command "$openssl_bin" "$@"; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
umask 077
printf '%s\n' "$UPDATE_SIGNING_KEY" > "$work/key.pem"
openssl pkey -in "$work/key.pem" -pubout -out "$work/pub.pem" 2> /dev/null || {
  echo "sign-update-manifest: UPDATE_SIGNING_KEY is not a valid PEM private key" >&2
  exit 1
}

sha256_of() {
  if command -v sha256sum > /dev/null; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

artifacts=""
count=0
for pair in "linux-x86_64:arbiter-${tag}-linux.tar.gz" \
  "darwin-arm64:arbiter-${tag}-darwin-arm64.tar.gz" \
  "darwin-x86_64:arbiter-${tag}-darwin-x86_64.tar.gz"; do
  platform="${pair%%:*}"
  asset="${pair#*:}"
  file="$assets/$asset"
  if [ ! -f "$file" ]; then
    echo "::warning title=No update artifact::$asset not found; ${platform} gets no in-app update for ${tag}"
    continue
  fi
  sha="$(sha256_of "$file")"
  size="$(wc -c < "$file" | tr -d ' ')"
  printf 'wardmast-update/v1\ntag=%s\nplatform=%s\nasset=%s\nsha256=%s\nsize=%s\n' \
    "$tag" "$platform" "$asset" "$sha" "$size" > "$work/statement"
  openssl pkeyutl -sign -inkey "$work/key.pem" -rawin -in "$work/statement" -out "$work/sig"
  # Never publish a signature that does not verify against the key's own public half.
  openssl pkeyutl -verify -pubin -inkey "$work/pub.pem" -rawin -in "$work/statement" -sigfile "$work/sig" > /dev/null
  sig="$(base64 < "$work/sig" | tr -d '\n')"
  if [ "$count" -gt 0 ]; then artifacts="${artifacts},"; fi
  artifacts="${artifacts}{\"platform\":\"${platform}\",\"asset\":\"${asset}\",\"sha256\":\"${sha}\",\"size\":${size},\"key_id\":\"${key_id}\",\"signature\":\"${sig}\"}"
  count=$((count + 1))
done

if [ "$count" -eq 0 ]; then
  echo "::warning title=Update artifacts not signed::no release tarball found in ${assets}; no update manifest written"
  exit 0
fi

printf '{"schema":1,"tag":"%s","prerelease":false,"artifacts":[%s]}\n' "$tag" "$artifacts" > "$out"
echo "wrote $out (${count} signed artifact(s), key ${key_id})"
