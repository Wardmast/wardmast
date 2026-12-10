#!/usr/bin/env bash
# Run apps/wardmast's tests against a SQLCipher-ENCRYPTED database (BND-8).
#
# 1. builds SQLCipher (scripts/build-sqlcipher.sh, cached under $SQLCIPHER_PREFIX),
# 2. recompiles exqlite's NIF against it (EXQLITE_USE_SYSTEM, see the env file the
#    build writes),
# 3. runs `mix test` with WARDMAST_DB_KEY set, so config/test.exs points the Repo
#    at its own `*_sqlcipher.sqlite3` file and Wardmast.Repo keys every connection:
#    the whole suite (and the :sqlcipher-tagged tests, which are excluded on the
#    default plain-SQLite build) runs on an encrypted database,
# 4. rebuilds the plain NIF on exit so the worktree is left as it was.
#
# Usage: scripts/test-sqlcipher.sh [mix test args...]
#   no args            -> test/wardmast/db_encryption_test.exs (the fast encryption suite)
#   --full [args...]   -> the whole apps/wardmast suite (what CI runs, in partitions)
#
# Environment: SQLCIPHER_PREFIX (default _build/sqlcipher), TCLSH_CMD,
# SQLCIPHER_OPENSSL_INCLUDE / SQLCIPHER_OPENSSL_LIB (see build-sqlcipher.sh),
# WARDMAST_DB_KEY (default: a fresh random key), MIX_TEST_PARTITION.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
prefix="${SQLCIPHER_PREFIX:-${root}/_build/sqlcipher}"

build_args=(--prefix "$prefix")
[ -z "${SQLCIPHER_OPENSSL_INCLUDE:-}" ] || build_args+=(--openssl-include "$SQLCIPHER_OPENSSL_INCLUDE")
[ -z "${SQLCIPHER_OPENSSL_LIB:-}" ] || build_args+=(--openssl-lib "$SQLCIPHER_OPENSSL_LIB")
scripts/build-sqlcipher.sh "${build_args[@]}"

if [ "${1:-}" = "--full" ]; then
  shift
  test_args=("$@")
elif [ $# -gt 0 ]; then
  test_args=("$@")
else
  test_args=(test/wardmast/db_encryption_test.exs)
fi

restore_plain() {
  echo "test-sqlcipher: rebuilding the plain-SQLite exqlite NIF"
  (
    unset EXQLITE_USE_SYSTEM EXQLITE_SYSTEM_CFLAGS EXQLITE_SYSTEM_LDFLAGS
    MIX_ENV=test mix deps.compile exqlite --force >/dev/null
  )
}
trap restore_plain EXIT

# shellcheck disable=SC1091
. "${prefix}/exqlite.env"
MIX_ENV=test mix deps.compile exqlite --force >/dev/null

if [ -z "${WARDMAST_DB_KEY:-}" ]; then
  # A fresh key per run cannot open the previous run's encrypted test database.
  rm -f "${TMPDIR:-/tmp}"/arbiter_test_*_sqlcipher.sqlite3*
  WARDMAST_DB_KEY="$(openssl rand -hex 32)"
fi
export WARDMAST_DB_KEY
cd apps/wardmast
MIX_ENV=test mix run --no-start -e '
  {:ok, v} = Wardmast.DbEncryption.cipher_version()
  IO.puts("test-sqlcipher: SQLCipher #{v} loaded; provider #{inspect(Wardmast.DbEncryption.cipher_info())}")
'
mix test "${test_args[@]}"
