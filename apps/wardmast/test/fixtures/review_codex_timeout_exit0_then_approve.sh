#!/bin/sh
# Fixture: a Codex reviewer (ReviewGate) hit by a short network outage
# (bd-aje0xn). On its FIRST pass it prints the lines the real run showed
# (a `turn failed` timeout, no VERDICT) and exits ZERO, as Codex does; every later pass
# approves. The pass counter lives in the COMMON git dir so it survives the
# reviewer being re-run in a fresh checkout. Never invokes the paid CLI.
common="$(git rev-parse --path-format=absolute --git-common-dir)"
counter_file="$common/review_codex_timeout_pass"
pass=0
[ -f "$counter_file" ] && pass="$(cat "$counter_file")"
pass=$((pass + 1))
echo "$pass" > "$counter_file"

if [ "$pass" -le 1 ]; then
  echo "reviewing pass $pass: the network drops"
  echo "⚠ codex turn failed: workspace routing discovery timed out"
  exit 0
fi

echo "reviewing pass $pass: approving"
echo "VERDICT: APPROVE"
echo "findings: none"
echo "arb done"
exit 0
