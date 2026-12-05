#!/bin/sh
# Fixture: a Codex reviewer whose every pass dies on a timeout (bd-aje0xn) —
# the outage outlasts the gate's single transient re-run, so it must park.
echo "reviewing the diff..."
echo "⚠ codex turn failed: workspace routing discovery timed out"
exit 1
