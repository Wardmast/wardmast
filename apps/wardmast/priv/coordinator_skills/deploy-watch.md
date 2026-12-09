---
name: deploy-watch
description: Deploying a Wardmast release safely and proving it actually landed. Use before any restart or deploy, and after one.
---
# Deploy and watch

Wardmast runs as a systemd user service from a prebuilt OTP release. The host
needs a Mix/Elixir toolchain only to *build* a release, not to run one. Check
the install's own deploy runbook (`docs/deploy.md` in the coordinator home)
for host-specific paths; this skill is the sequence and the traps.

## 1. Pre-flight: no running workers

A restart abandons in-flight work. Idle shells are safe to lose. Guard the
deploy on `mcp__wardmast__worker_list` (CLI: `arb worker list`) showing
nothing running. Deploy has no MCP twin: it is CLI / `systemctl` only.

## 2. Deploy

- Tagged release: push the `vX.Y.Z` tag, wait for the release workflow to go
  green, then `arb server deploy --version vX.Y.Z`. It downloads,
  sha256-verifies, migrates, swaps the `current` symlink atomically, restarts,
  health-checks with `arb doctor`, and **auto-rolls-back** if it is not green.
- A merge not yet tagged: build the release in a **separate clone**, never the
  live primary checkout or one of its worktrees (a prod compile in place races
  dev hot-reload). Then `arb server deploy --local <tarball>`; it takes the
  same swap / health-check / rollback path.
- Reinstall the matching `arb` CLI **after** the server restarts. The version
  check runs on server boot, so a CLI newer than the running server fails
  `arb doctor`.

## 3. Verify it landed

Do not trust the reported version string alone; it has been wrong before and
`arb doctor` can cry wolf on a good deploy. Confirm all three:

- `readlink` of the `current` symlink points at `releases/vX.Y.Z`.
- `systemctl --user status` shows `active (running)` with a fresh process.
- `GET /api/version` returns a `built_at` matching the fresh build. That proves
  the running binary is the new artifact whatever the string says.

## 4. After a tool-adding deploy, reconnect MCP

An MCP client snapshots its tool catalog at connect time. A release that adds
tools needs a reconnect before they appear.

## Traps

- **Migration merged, not deployed.** Every API/MCP/events request may 500
  with `PendingMigrationError`. Fix: a plain restart; boot applies migrations.
  Never run `arb server migrate` against a live server (it can race the SQLite
  writer).
- **Bare ssh shells** do not inherit systemd's `EnvironmentFile`. Source it,
  but **save and restore `PATH`** around it, since some env files carry a
  `PATH` line that clobbers `arb` and `gh`.
- **Logs:** `journalctl --user-unit wardmast.service -f`, not `--user -u`
  (that reads an empty user-journal namespace).
- **Restart only:** `systemctl --user restart wardmast`. `arb server restart`
  can depend on `lsof`, which not every host has, and leave the port dark;
  prefer `arb server deploy` or `systemctl` if it does.
- **First-time setup:** `arb install-service` writes the user unit, enables
  linger so it starts at boot, and starts it (`--system` for a machine-wide
  unit, which needs root).
