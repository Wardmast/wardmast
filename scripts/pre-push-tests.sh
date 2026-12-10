#!/bin/sh
# The `tests` step of the "arbiter" pre-push recipe (bd-8wdrql,
# Wardmast.Worker.PrepushCheck.Recipe): run the given test files, each under its
# own umbrella app. Usage, from the repo root:
#
#   scripts/pre-push-tests.sh apps/wardmast/test/wardmast/foo_test.exs apps/wardmast_web/test/...
#
# `mix test <path>` from the umbrella root ignores the path and runs everything,
# so the files are grouped by `apps/<app>/` and run as `cd apps/<app> && mix test
# <paths relative to the app>`. Every app shares the umbrella `_build`, and must also
# share the root config tree (apps/wardmast_cli/config imports it): a differing
# compile-env makes Mix rebuild ash et al. on each app switch (bd-2n4k1a). No arguments (nothing mapped from the diff) is a
# green no-op. Exits non-zero if any app's run failed, after running them all.
set -u

[ "$#" -gt 0 ] || { echo "pre-push-tests: no test files to run"; exit 0; }

# The VM runs with UTF-8 file names, as in CI (LANG=C.UTF-8). Started under a
# POSIX locale (a sandbox or service with no LANG) it falls back to latin1, where
# File and Path mangle any non-ASCII name: a test with one in its fixture fails
# here and passes in CI. `+fnu` is the runtime's own suggested fix; a `+fn` flag
# already in ELIXIR_ERL_OPTIONS comes after it, so that one still wins.
ELIXIR_ERL_OPTIONS="+fnu${ELIXIR_ERL_OPTIONS:+ $ELIXIR_ERL_OPTIONS}"
export ELIXIR_ERL_OPTIONS

partition_count() {
  count=$1
  [ "$count" -ge 4 ] || { echo 1; return; }
  if [ "$count" -ge 9 ]; then
    # Use 3 partitions only when enough memory is available (>= 6 GiB) so three
    # ~1.7 GiB BEAMs do not push a smaller host into swap.
    avail_kb=$(awk '/MemAvailable:/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 0)
    if [ "${avail_kb:-0}" -ge 6291456 ]; then
      echo 3
      return
    fi
  fi
  echo 2
}

run_app_sharded() {
  app=$1
  n=$2
  files=$3
  (
    set -u
    base_tmp=$(mktemp -d "${TMPDIR:-/tmp}/pt.XXXXXX")
    pids=""
    trap 'for p in $pids; do kill "$p" 2>/dev/null || true; done; rm -rf "$base_tmp"' EXIT INT TERM

    assign_file="$base_tmp/assign"
    (
      cd "apps/$app" || exit 1
      # shellcheck disable=SC2086 # the paths are repo-relative, with no spaces
      for f in $files; do
        bytes=$(wc -c < "$f" 2>/dev/null || echo 1)
        hits=$(grep -cE 'Process\.sleep|wait_until|timeout_ms|ReviewGate\.start|System\.cmd' "$f" 2>/dev/null || true)
        printf '%s\t%s\n' "$((bytes + ${hits:-0} * 2048))" "$f"
      done | sort -rn -k1,1 | awk -v n="$n" '
        BEGIN { for (i = 1; i <= n; i++) load[i] = 0 }
        {
          bytes = $1 + 0
          file = $2
          best = 1
          for (i = 2; i <= n; i++) {
            if (load[i] < load[best]) best = i
          }
          load[best] += bytes
          print best "\t" file
        }
      '
    ) > "$assign_file"

    i=1
    while [ "$i" -le "$n" ]; do
      pfiles=$(awk -v b="$i" '$1 == b { print $2 }' "$assign_file")
      if [ -n "$pfiles" ]; then
        pdir="$base_tmp/$i"
        mkdir -p "$pdir/s"
        (
          cd "apps/$app" &&
          # shellcheck disable=SC2086 # the paths are repo-relative, with no spaces
          TMPDIR="$pdir" TMP="$pdir" TEMP="$pdir" \
          WARDMAST_SCRATCH_ROOT="$pdir/s" \
          MIX_TEST_PARTITION="$i" \
          ARB_TEST_MAX_CASES="${ARB_TEST_MAX_CASES:-3}" \
          mix test $pfiles
        ) > "$pdir/out.log" 2>&1 &
        pids="$pids $!"
      fi
      i=$((i + 1))
    done

    app_status=0
    for pid in $pids; do
      wait "$pid" || app_status=1
    done
    pids=""

    i=1
    while [ "$i" -le "$n" ]; do
      if [ -f "$base_tmp/$i/out.log" ]; then
        cat "$base_tmp/$i/out.log"
      fi
      i=$((i + 1))
    done

    exit "$app_status"
  )
}

status=0
for app in $(printf '%s\n' "$@" | sed -n 's|^apps/\([^/]*\)/.*|\1|p' | sort -u); do
  files=$(printf '%s\n' "$@" | sed -n "s|^apps/$app/||p")
  count=$(printf '%s\n' "$files" | wc -l | tr -d ' ')
  n=$(partition_count "$count")
  if [ "$n" -gt 1 ]; then
    run_app_sharded "$app" "$n" "$files" || status=1
  else
    # shellcheck disable=SC2086 # the paths are repo-relative, with no spaces
    (cd "apps/$app" && mix test $files) || status=1
  fi
done
exit $status
