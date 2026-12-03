# Self-update runbook: `arb server deploy` and the dashboard button

This is the primary way to move a release install to a new version. Two entry
points, one implementation:

- **`arb server deploy`** — from a shell.
- **"Update to vX.Y.Z"** — a button in the dashboard's update banner, for the
  operator's own dashboard session. It launches the same command.

Both end up running `arb server deploy --version <tag> --json`.

## What a deploy does

1. **Resolve the release source.** `WARDMAST_RELEASE_REPO` if exported; otherwise the
   running server's own release metadata (`release_repo` on `GET /api/version`);
   otherwise the repo this `arb` was built from. The output names which
   (`Release source: acme/arbiter (from the running server's release metadata).`).
   There is **no silent fallback** to anything else: if none of the three
   answers, the deploy stops and says so. The legacy `git pull` deploy of a source
   checkout runs only with an explicit `--git-pull`.
2. **Download, verify, unpack.** Tarball + `.sha256` from the GitHub Release
   (`GITHUB_TOKEN` authenticates a private repo); a checksum mismatch aborts
   before anything on disk changes. Only a published, tagged release is ever
   deployed — never an untagged build. (`--local <tarball|dir>` deploys a local
   build under a synthetic `local-<timestamp>` tag and is unchanged.)
3. **Back up the database** (see below). A failed backup or integrity check
   **aborts the deploy before the swap**.
4. **Swap `current`, restart, health-check.** The new release migrates the
   database during its own boot (`Wardmast.Boot.Migrator`), before the endpoint
   opens.
5. **Roll back if it does not come back green** (see below).
6. **Install the matching CLI.** After a green deploy the `arb` escript is
   updated to the same tag, so `arb doctor`'s `version` check reports
   `CLI and server match`. A failing CLI update does not fail the deploy (the
   server is already healthy): it is reported, and `arb self-update` finishes the
   job. `--no-self-update` skips it; `--local` deploys never touch the CLI.
7. **Prune** to the current release plus 3 prior ones, and to the newest 5
   database backups.

## The database backup

Before the swap, the deploy takes an **online** SQLite backup into

    <data-home>/snapshots/wardmast-pre-<tag>-<utc>.sqlite3

It is made by the release being deployed (`bin/wardmast eval
Wardmast.Release.Backup.eval_from_env`) with `VACUUM INTO` on a normal connection —
a consistent snapshot of the live WAL-mode database, **not** a file copy of the
`.sqlite3`/`-wal`/`-shm` trio. `PRAGMA integrity_check` runs on the copy, which
only gets its final name if it passes. The path is in the deploy's text and
`--json` output (`backup.path`, `backup.bytes`) and in the status file.

- No database file yet (a fresh host) → the backup is skipped, and the output
  says so.
- The database path is `DATABASE_PATH`, else the one in `<data-home>/wardmast.env`,
  else `<data-home>/arbiter.sqlite3`.
- `ARB_DEPLOY_BACKUP_RETAIN` (default `5`) is how many snapshots to keep.
- No `sqlite3` CLI is needed anywhere.

## Rollback, and restoring the backup

If the new release does not come back green within `--timeout` (default 60 s):

| The new release… | What happens |
|---|---|
| adds **no** migrations | `current` is re-pointed at the prior release and the service restarted. The database is **not** touched — restoring would discard writes for no schema benefit. |
| adds migrations **and booted** (so they ran) | The service is **stopped**, the database is replaced by the pre-deploy backup, then `current` is re-pointed and the service restarted. The previous release comes back on the schema it knows. |
| adds migrations, but the swap did not take (`/api/version` still reports the old version) | The old release is still serving and writing, so nothing is restored. The rollback is refused as before (`--allow-cross-migration-rollback` overrides). |
| adds migrations and the service cannot be stopped | Nothing is changed (a database must never be replaced under a running server); the rollback is refused and says why. |

Restoring never deletes anything: the database the failed release left behind
(and its `-wal`) is **moved aside** to
`<data-home>/snapshots/wardmast-failed-<tag>-<utc>.sqlite3[-wal]`, and the snapshot
itself is kept, so a restore can be repeated by hand.

What a restore costs: writes the *old* release made between the snapshot and the
stop. The snapshot is taken immediately before the swap, so that window is the
swap-to-restart gap — seconds.

`--json` on a rollback reports `rolled_back`, `rolled_back_to`,
`restored_database`, `backup_path` and `failed_database_path`.

## The dashboard button

When the update check has found a newer release, the banner shows **Update to
vX.Y.Z** next to the release-notes link. Clicking it asks first, naming the
version and whether the update has **pending migrations** (the release workflow
publishes `arbiter-<tag>-migrations.txt`; the server compares it with its own
`schema_migrations`; for a release without the file the prompt says it could not
be determined).

- **Who sees it.** Only a dashboard session — the operator's own browser login
  (`arb dashboard login`). The page that renders the banner is behind that login,
  and the button posts to `POST /release/deploy`, which is behind it too. A
  coordinator-tier bearer token, a worker or MCP has no dashboard session and is
  redirected to the login page. The route never takes the version from the form:
  it deploys the release the update check offered.
- **What it does.** Launches the deploy **outside the server's own BEAM**:

      systemd-run --user --unit=wardmast-deploy-<tag> --collect \
        --property=EnvironmentFile=-<data-home>/wardmast.env \
        --setenv=WARDMAST_DATA_HOME=<data-home> \
        ~/.local/bin/arb server deploy --version <tag> --json

  because the deploy restarts `wardmast.service`. The transient unit belongs to the
  user manager, not to the service, so the restart cannot kill it. Secrets (the
  `GITHUB_TOKEN`) reach it through the environment file, never argv.
- **One at a time.** A second trigger is refused (409 / a notice) while any
  `wardmast-deploy-*` unit is active or the status file records a live deploy. A
  record whose process died does not block future deploys.
- **Progress and outcome.** The CLI writes `<data-home>/deploy-status.json` as it
  goes (`running` + phase → `succeeded`, `rolled_back`, `refused`, `failed`),
  which survives the restart. The banner reads it: *Updating to vX…* while it
  runs, then the result once the server is back — success, or the rollback with
  whether the database was restored and where the backup is. A success is shown
  for a day; a failure stays until the next deploy.

### Operator API

`POST /api/release/deploy` (`{"version": "vX.Y.Z"}`, or empty for the latest when
an update is available) and `GET /api/release/deploy` are `:operator` in
`WardmastWeb.ApiPolicy`: an operator-proof token only. A coordinator session, a
worker and an anonymous caller are refused (403 / 401) and launch nothing. `202`
returns the unit; `409` means a deploy is already running (or nothing is newer, or
systemd cannot be reached); `422` is a version that is not a plain `vX.Y.Z` tag.

## `arb doctor`

`last deploy` reports the last recorded deploy — tag, time, outcome, and the
database backup path:

    [ ok ] last deploy
           last deploy v1.4.0 succeeded at 2026-10-06T12:00:00Z backup /home/me/.arbiter/snapshots/wardmast-pre-v1.4.0-20261006T115955Z.sqlite3

A rolled-back, refused, failed or interrupted deploy shows as `[fail]` with a
hint, but never blocks readiness or fails `arb doctor`.

## Configuration

| Variable | Meaning |
|---|---|
| `WARDMAST_RELEASE_REPO` | `owner/repo` to take releases from (optional; see above). |
| `GITHUB_TOKEN` | Authenticates the Releases API / asset downloads (private repos). Never printed or logged. |
| `WARDMAST_DATA_HOME` | Deploy root (default `~/.wardmast`). |
| `DATABASE_PATH` | The SQLite database to back up (default from `wardmast.env`, else `<data-home>/arbiter.sqlite3`). |
| `ARB_DEPLOY_BACKUP_RETAIN` | Backups to keep (default `5`). |
| `ARB_INSTALL_BIN` | Where the `arb` escript is installed (default `~/.local/bin/arb`); the button runs this one. |

## Manual recovery

If a rollback could not restore the database (or you want to do it by hand):

```sh
systemctl --user stop wardmast.service
# keep what is there, then put the snapshot back
mv ~/.wardmast/arbiter.sqlite3{,-wal,-shm} ~/.wardmast/snapshots/ 2>/dev/null
cp ~/.wardmast/snapshots/wardmast-pre-<tag>-<utc>.sqlite3 ~/.wardmast/arbiter.sqlite3
arb server deploy --version <prior-tag> --force
```

## The desktop app's updater (`arb server deploy --app-update`)

PKG 14 (bd-4sx1tl). The desktop app (macOS `.app`, Linux AppImage; see
[desktop-shell.md](desktop-shell.md)) updates its server release in place by the
same pipeline as above, fed by a **signed update manifest** instead of an
unauthenticated tarball. Everything from the swap on is the code in this
document, not a copy of it: the integrity-checked database backup, the atomic
`current` swap, the health check, the rollback and the database restore when
migrations ran, the prune, and `deploy-status.json`. Only *where the release
comes from* and *what is verified before anything is unpacked* are new.

### The flow

1. **Check.** `Wardmast.Release.UpdateCheck` polls the configured feed (every ~6 h
   and from the dashboard's check button) and shows the usual banner when a newer
   **stable** version exists. Prereleases are ignored.
2. **The user starts it.** The banner's **Update to vX.Y.Z** button (the dashboard
   is the app's window) confirms first. If workers are live the button reads
   **Update anyway** and says how many will be interrupted and auto-resumed: that
   is the existing live-worker prompt, unchanged. Nothing is downloaded or
   installed without that click, and the CLI itself refuses to run over live
   workers unless `--allow-active-workers` (what the prompt passes) is given.
3. **Verify, then unpack.** `arb server deploy --app-update` fetches the manifest
   and refuses, *before any disk state changes*, an update that fails any of:
   the Ed25519 **signature** against a key pinned in this build; the **checksum**
   (and size) of the downloaded artifact, which are inside the signed statement;
   the **platform** (the release must carry an artifact for this OS/arch); the
   **version** (older is refused as a downgrade, equal as already installed);
   and **stability** (a prerelease is never installed). Each refusal prints a
   plain message and is recorded in `deploy-status.json`, which the banner shows.
4. **Back up, swap, restart, health-check.** As [What a deploy does](#what-a-deploy-does),
   with one difference: the desktop shell owns the release process. The updater
   stops the old release (SIGTERM, so workers drain) and **the shell relaunches**
   it from `<data-home>/current` — the updater never starts a second server.
5. **Roll back if it does not come back green.** As [Rollback](#rollback-and-restoring-the-backup):
   no migrations → re-point `current` only; migrations ran → stop, restore the
   backup (the failed database is kept aside), re-point `current`, restart. While
   the database file is replaced the updater writes
   `<data-home>/desktop-update.hold`; the shell does not relaunch while it exists
   (its writer's pid alive and under 15 minutes old), so nothing can open a
   half-restored database. The hold covers only stop → restore → re-point
   `current`; it is released *before* the prior release is restarted and waited
   on, because on a desktop install the shell is what launches it. A release that
   crashed at boot makes the shell give up and wait for a click on Retry, so after
   every rollback the updater also writes `<data-home>/desktop-update.retry`,
   which the shell treats as that click.

The release the app **ships** (inside the `.app` / AppImage) is never modified.
The first update points `current` at it, so the rollback has a prior to return
to; thereafter the shell runs `current` as long as it is at least as new as the
bundle, and the bundle once the app itself is upgraded past it. The update
replaces the **server release** (Elixir, assets, the bundled `ward` CLI); the
Tauri shell binary itself changes only with a new package.

### Installs the updater will not touch

The shell records how it was installed in `<data-home>/desktop-install.json`
(`kind`, `exe`, `release_dir`, and its own `shell_pid` / `shell_start`) at every
launch. The server and the CLI both read it, and an install managed another way
is **refused, with how to update it**. The file is never removed, and on Linux the
shell shares `~/.wardmast` with a CLI-started server, so it is not proof that a
shell is running: `arb restart`, `arb update` and `arb server deploy` treat the
server as shell-supervised (stop only, let the shell relaunch) only while
`shell_pid` is alive and is the same process (`shell_start`); otherwise they start
the server themselves as usual.

| Install | In-app updater | What it says |
|---|---|---|
| macOS `.app` (`macos-app`), Linux AppImage (`appimage`) | yes | |
| Linux `.deb` (`deb`) | **no** | `sudo apt install ./Arbiter-<tag>-linux-x86_64.deb` (the banner shows this instead of a button) |
| a server run by `wardmast.service` (systemd) or a launchd job | **no** | update with `arb server deploy` or the dashboard button of that install |
| no record (not started by the desktop app) | **no** | `arb server deploy` |
| any other `kind` (e.g. `portable`) | **no** | download the package from the release page |

### The feed

`WARDMAST_UPDATE_FEED` (read by the server's update check, passed on to the
updater, and read by the CLI):

| Value | Meaning |
|---|---|
| unset | the public GitHub Releases of **`Wardmast/wardmast`** (default) |
| `github:owner/repo` | the public Releases of another repo (a fork, a mirror) |
| `https://host/path/latest.json` | a signed manifest served from anywhere, e.g. our own site. `http://` is accepted for `localhost` only. |

Anything else is an error, never a silent fallback to the default. The feed is
public: **no token is ever sent** to it, and a private feed is out of scope here
(license-checked distribution belongs to the Team tier, bd-264xun).

Changing the feed changes where updates come from, **not who may sign them**: a
manifest from any feed is still refused unless a key pinned in the app signed it.
That is what lets a manifest on our own site replace GitHub by configuration
later, with no app change.

**Turning checking off.** `WARDMAST_UPDATE_CHECK=0` (or `false`) in the app's
environment stops the poll and the banner. The updater only ever runs on the
user's click, so with checking off nothing contacts the feed at all.

#### Manifest format (`schema: 1`)

One manifest describes one release. On GitHub it is the release asset
`arbiter-<tag>-update.json` (the feed reads `releases/latest`, which GitHub
defines as the newest non-draft, non-prerelease release, then that asset); on a
URL feed it is the document itself, and then each artifact needs a `url`.

```json
{
  "schema": 1,
  "tag": "v1.4.0",
  "prerelease": false,
  "artifacts": [
    {
      "platform": "linux-x86_64",
      "asset": "arbiter-v1.4.0-linux.tar.gz",
      "url": "https://updates.example.com/wardmast/arbiter-v1.4.0-linux.tar.gz",
      "sha256": "<64 hex>",
      "size": 123456789,
      "key_id": "k1",
      "signature": "<base64 of the 64-byte Ed25519 signature>"
    }
  ]
}
```

`platform` is `linux-x86_64`, `darwin-arm64` or `darwin-x86_64`. `url` is optional
on GitHub (the asset of that name in the same release is used) and may be
relative to the feed URL. `url` is **not** signed — it only says where to fetch
bytes, and the signed checksum decides whether those bytes are accepted.

**What is signed** is this exact text, per artifact (not JSON, so there is
nothing to canonicalise, and nothing — the tag included — can change without
breaking it; an old signed artifact replayed under a newer tag fails):

```
wardmast-update/v1
tag=v1.4.0
platform=linux-x86_64
asset=arbiter-v1.4.0-linux.tar.gz
sha256=<hex>
size=123456789
```

`scripts/sign-update-manifest.sh` (run by the release workflow's
`update-manifest` job) produces it, and `AppUpdate.Manifest.statement/2` builds
the same text to verify. A test runs the real script and verifies its output with
the Elixir verifier, so the two cannot drift.

### The signing key

The **private key is never in the repo.** The release workflow reads it from the
repository secret `UPDATE_SIGNING_KEY`; the **public** key is pinned in the app,
in `apps/wardmast_cli/priv/update_public_keys.txt`, compiled into the `ward`
escript (nothing at run time can add a key).

**Creating it (one time, operator):**

```sh
# 1. Generate an Ed25519 key. Keep this file off the repo and off shared disks.
openssl genpkey -algorithm ed25519 -out update-signing.pem

# 2. The public half, as base64 of the raw 32 bytes (44 characters):
openssl pkey -in update-signing.pem -pubout -outform DER | tail -c 32 | base64

# 3. Pin it: add one line to apps/wardmast_cli/priv/update_public_keys.txt
#      k1 <the 44 characters from step 2>
#    commit it, and ship a release that contains it.

# 4. Give CI the private half (repo Wardmast/wardmast):
gh secret set UPDATE_SIGNING_KEY < update-signing.pem
#    optional: a repository *variable* naming the key, if not k1
gh variable set UPDATE_SIGNING_KEY_ID --body k1

# 5. Put update-signing.pem in the password manager / offline backup, then
shred -u update-signing.pem   # or `rm -P` on macOS
```

Order matters: an app can only verify a key it was **built with**. The first
release that carries the pinned line is installed by hand (package download);
releases signed after it update in place. Until the secret is set the workflow
publishes everything else and logs a warning: *Update artifacts not signed*.

**Rotating.** (1) Generate a new key `k2`; (2) add `k2 <public>` **next to** `k1`
in `update_public_keys.txt` and ship a release signed with `k1` (apps now trust
both); (3) set `UPDATE_SIGNING_KEY` to the new key and
`UPDATE_SIGNING_KEY_ID=k2` and sign from then on; (4) once the releases that only
know `k1` are old enough, delete the `k1` line in a later release. Apps that
skipped step 2's release cannot verify `k2` and must update by package once. If
`k1` is **compromised**, delete its line, ship a release (by package: an update
signed by the old key must not be the carrier), and rotate the secret at once —
anyone still holding a build that pins `k1` trusts whatever `k1` signs, which is
why the line is removed rather than the key merely replaced.

### Configuration

| Variable | Meaning |
|---|---|
| `WARDMAST_UPDATE_FEED` | The feed (above). Default: public GitHub Releases of `Wardmast/wardmast`. |
| `WARDMAST_UPDATE_CHECK` | `0` / `false` turns the check off. |
| `WARDMAST_UPDATE_CHECK_INTERVAL_HOURS` | Poll interval (default 6). |
| `UPDATE_SIGNING_KEY` (CI secret) | Ed25519 PEM private key the workflow signs with. |
| `UPDATE_SIGNING_KEY_ID` (CI variable) | Key id written into the manifest (default `k1`). |

### Known limits

* Only the **server release** is updated in place; a new Tauri shell needs a new
  package. The shell side of this (running `current`, the install record, the
  relaunch hold) is Rust that CI compiles and tests; it was not built or run in
  the environment that wrote it.
* The desktop-shell restart is the shell's relaunch after SIGTERM: if the new
  release never boots, the shell's own boot-failure rule (3 attempts) applies
  until the updater's green-wait times out and rolls back. After a rollback that
  left the shell on the failure screen, *Try again* relaunches the prior release.
* On a first update the success line reads "was <bundle dir>" (the bundled
  release's directory name) rather than a version.
