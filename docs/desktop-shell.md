# Desktop shell prototype

Status: prototype (bd-aisgkf, PKG 8) that now builds and runs end to end
(bd-4xp7zx, PKG 25). The code is in [`desktop/`](../desktop). This page records the lifecycle decisions it encodes
and what a production shell still has to do.

## What it is

A native wrapper that starts the bundled release, keeps it alive, shows the
dashboard in a window, lives in the tray/menu bar, and stops the release when
the user quits.

```
desktop/
  shell-core/   lifecycle logic, std + libc + serde_json only (no GUI deps)
    supervisor  start / watch / backoff / boot-failure / stop
    port        free loopback port selection
    shell       what "close window" and "Quit" mean
    quit        live-work check against GET /api/scheduler/status
    single_instance  flock + unix socket
    release_lock     pidfile + launch lock: adopt-or-refuse an orphaned release
    systemd     refuse launch when systemd-user wardmast.service holds the data home
    login_item  Start at login (macOS launchd plist + Linux XDG autostart)
    credentials Secret Service / Keychain setup (PKG 9)
    status_page the HTML shown while there is no dashboard (boot failure!)
    bin/fake_release   stand-in server for tests
    bin/headless       windowless shell driven over stdin/stdout (smoke test)
  src-tauri/    Tauri window + tray over shell-core (built and run on Linux;
                see "How it was verified")
  scripts/      stage-release.sh (put a release into the bundle),
                package-linux.sh / package-macos.sh (package and checksum),
                smoke.sh (start / dashboard / Quit against a built app)
```

**Shell technology: Tauri** (operator decision 2026-11-20; PKG 1 bd-5n0b4w
closed without a recorded choice), for macOS + Linux and Windows later from one
shell. The Rust `shell-core` carries every lifecycle rule and is covered by
tests that do not depend on the GUI layer.

## How it was verified

`cd desktop && cargo test` (needs only a Rust toolchain, no webview) runs the
unit and integration tests on Linux and macOS in CI (`.github/workflows/desktop.yml`).
Unix-only pieces (`flock`, unix sockets, `SIGTERM`) are shared by both.

* Unit and integration tests run the supervisor against `fake_release`, a small
  binary that binds `$WARDMAST_PORT` and answers `/api/version` and
  `/api/scheduler/status`, with env switches for crash / hang / boot failure /
  ignore-SIGTERM / N workers in flight.
* `tests/headless.rs` is the scripted smoke test of the core: it runs the real
  `headless` binary as separate OS processes (two launches, close, quit, an
  OS-level quit, the default socket location, boot failure).
* **The Tauri layer builds and runs.** `cargo tauri build` produces a Linux
  `.deb` with a real release inside it (`tauri.release.conf.json` ships
  `src-tauri/release-bundle/` as the app's `release/` resource).
  `desktop/scripts/smoke.sh` then drives the *installed* app under `xvfb`:
  the release comes up and answers `/api/version`, the webview reports it
  loaded the dashboard URL, `arbiter-desktop --quit` (the tray's Quit path) is
  accepted, the app exits and the release's port stops answering. CI runs that
  against a real `mix release` (`build-linux` job); on macOS CI builds the app
  without bundling. Two things a CI runner lacks are supplied by the script, not
  faked in the app: the release's secrets (throwaway `file:` refs; the shell
  leaves operator-set `WARDMAST_CLOAK_KEY_REF` / `SECRET_KEY_BASE_REF` alone and
  skips the keychain when both are set) and a click on the Quit dialog (the real
  release answers the drain check 401 until the shell has a token, so Quit
  asks; `SHELL_QUIT_ANSWER=yes|no` pre-answers that dialog, drain check still
  runs first).
* **Against a real release** (`mix release wardmast`, prod): `headless` started
  `bin/wardmast start` with `WARDMAST_PORT`, saw `/api/version` answer, and Quit
  stopped it gracefully (SIGTERM reached the BEAM: the start script `exec`s, so
  the pid the shell holds is the VM's, and the port was closed afterwards).
  `bin/wardmast stop` is therefore not needed.
* **Not exercised here:** macOS has no local run: the `.app`/`.dmg` is built
  and smoke-tested only by the release workflow (see [macOS app](#macos-app)),
  signing and notarisation only run there with real Apple credentials, and the
  tray or dialog is never clicked through (the smoke test sends the quit request
  over the single-instance socket).

## Lifecycle decisions

### Supervising the release

* The shell launches `<release>/bin/wardmast start` (foreground, so the pid it
  holds is the server's) and passes the port in `WARDMAST_PORT`. That variable
  wins over `PORT` in `Wardmast.Env.server_port/0` and is what `arb` reads
  (PKG 10), so shell and CLI agree.
* **Ready** means `GET /api/version` answers 200 (anonymous on loopback, see
  `WardmastWeb.Plugs.ApiAuth`). Polled every 250 ms, 60 s timeout.
* **Crash after being ready:** restart forever with exponential backoff
  (1 s, 2 s, 4 s … capped at 30 s); the curve resets after 60 s of stable
  uptime so a once-a-day crash does not creep toward the cap.
* **Never gets ready** (exit during boot, or alive but silent past the
  timeout): after 3 consecutive attempts the supervisor stops and surfaces
  `BootFailed` with the reason and the last 200 lines of release output. The
  window shows that (`status_page`, output HTML-escaped) with a *Try again*
  button; looping forever behind a spinner would hide a broken install.
  Quit still works from this state.
* Release output is captured into a ring buffer, not written to disk.
* The release runs in its own process group so a Ctrl-C aimed at the shell does
  not hit it, and a final SIGKILL can take the group.

### Port selection

* Every launch tries the preferred port first (default 4848; the previous
  launch's port after the first run, so a bookmarked tab keeps working), and
  otherwise takes an OS-assigned free loopback port.
* The chosen port goes to the release via `WARDMAST_PORT`, and the window opens
  `http://127.0.0.1:<port>/` from the supervisor's `Running { port }` state, so
  the URL can never disagree with what the release was told.
* Known gap: check-then-use. If something takes the port between the probe and
  the release binding it, the release dies at boot, which counts as a boot
  failure and the next attempt re-probes.
* Only IPv4 loopback is probed, which matches the server: `config/runtime.exs`
  binds 127.0.0.1 unless `WARDMAST_BIND_ADDRESS` says otherwise. The shell must
  not inherit a user-set `WARDMAST_BIND_ADDRESS` (it would probe the wrong
  address); the prototype does not scrub it.

### Orphaned release (shell crash)

The release runs in its own process group, so a SIGKILLed or crashed shell
leaves it running and holding the database. Without a record the next shell
would find the port taken, pick another and start a **second server on the same
data home**. `release_lock.rs` plus the supervisor's `claim` step prevent that
(PKG 26, bd-d6jdq8). Active when `Config::data_home` is set (the Tauri shell sets
it from `WARDMAST_DATA_HOME` / `ARB_DATA_HOME` / `~/.wardmast`, the same chain as
`Wardmast.Env.data_home/0`, and passes it on to the release).

* **Pidfile** `<data home>/desktop-release.json` = `{"pid","port","version","start_time"}`,
  written atomically right after the shell spawns the release (before readiness)
  and removed when the shell stops it or sees it exit. If the record cannot be
  written the launch fails (the protection would be gone).
* **Launch lock** `<data home>/desktop-release.lock`: an exclusive `flock` held
  only for the launch decision (read record, adopt / replace / spawn, write the
  new record). It is what makes two shells started at once produce one server:
  the second waits, then finds the first one's live record and adopts it. It is
  not held for the release's lifetime: a flock dies with the shell, the release
  does not, so only the pid says whether the database is in use.
* **On every launch, under the lock:**

  | Record | Action |
  | --- | --- |
  | none / unreadable | start a release |
  | pid dead, or alive with a different start time (the pid was reused by an unrelated process) | stale: delete the record, start a release; the reused pid is never signalled and whatever answers on the recorded port is never adopted |
  | pid is the recorded process, `/api/version` reports the expected version | **adopt**: show the dashboard on the recorded port, start nothing |
  | pid is the recorded process, different version | SIGTERM it, wait up to `stop_grace` for its own orderly shutdown (workers drain, 15 s each), SIGKILL the group only after that, then start the new release |
  | pid alive, never answers (`ready_timeout`) or answers as something other than a release | **refuse**: `BootFailed` naming the pid and the pidfile. Never started a second server, never killed a pid on a guess |

  A release that is still booting (its shell died in the boot window) is waited
  for while its pid lives, up to `ready_timeout`.
* An adopted release is watched by pid (there is no `Child` to wait on) and
  stopped on Quit exactly like one the shell spawned; if it dies the shell
  relaunches it under the usual backoff. Its output is not captured (it
  belongs to the dead shell's pipes).
* The expected version comes from the bundle's `releases/start_erl.data`
  (`release_lock::bundled_version`); `None` adopts whatever is running.
* **Drain-aware replacement** means SIGTERM and the server's own drain, bounded
  by `stop_grace`. The shell does not read the scheduler status here (it has no
  token yet, PKG 9) and has no prompt at launch, so a version replacement does
  not ask; in-flight workers are interrupted and resumed like on any Quit. The
  in-app updater (PKG 14) can call the same stop-and-relaunch path.
* **Process identity.** A pid alone can be reused after the release dies, so the
  record also holds the process start time (`/proc/<pid>/stat` field 22 on
  Linux, `ps -o lstart=` on macOS) and `Record::holds_process` requires pid
  alive AND start time equal before the shell adopts, watches or signals it. A
  Quit during a version replacement is answered at once (the old release keeps
  draining; it is not killed). A record with no start time (unreadable when
  written) falls back to pid-alive plus the port probe.
* Known limits: a pidfile that was deleted
  by hand while a release runs cannot be detected (the port probe and the
  release's own bind failure still catch the common case); Windows is not
  covered (see item 5 below).

### Close window vs Quit

| Action | Effect |
| --- | --- |
| Close window | Hide to tray/menu bar. The release keeps running, so workers continue and `arb`/MCP keep working. |
| Tray → Open | Show and focus the window. |
| Quit, nothing in flight | Stop the release, exit. No prompt. |
| Quit, workers live | Ask ("Quit" / "Keep running"). Declining changes nothing. |
| Quit, drain state unreadable | Ask too. Unknown is never treated as idle. |

* "Live" comes from `GET /api/scheduler/status` (`Wardmast.Board.Drain`, the
  same body as `arb scheduler status`): a non-empty `in_flight` list. That
  route needs a bearer token; **the prototype has none by default** (PKG 9 owns
  shell-managed credentials), so today a real release answers 401 and Quit
  always asks. The shell takes the token as a constructor argument for when it
  exists.
* "Stops the release" is **SIGTERM**, then SIGKILL after 45 s. SIGTERM runs the
  server's orderly shutdown: each worker traps exits and stamps its run
  `interrupted` / "server shutdown" within `Wardmast.Worker.shutdown_grace_ms/0`
  (15 s), which is exactly what `Wardmast.Workers.Reconciler` and the resume
  sweeps need to pick the runs up on the next start. The 45 s grace is
  deliberately well above that. A kill that lands mid-shutdown is still
  recoverable (the reconciler is the backstop, see its moduledoc), just noisier.
* **Every** way out goes through `Shell::request_quit`: tray Quit, the
  single-instance `quit` command (`arbiter-desktop --quit`) and an OS-level
  exit request. The last one (Cmd+Q, dock menu, logout, `RunEvent::ExitRequested`)
  used to let the event loop tear down on its own, skipping the prompt and
  orphaning the release. Now `Shell::on_exit_requested` returns
  `PreventAndRequestQuit` until `request_quit` has confirmed and stopped the
  release, the shell calls `api.prevent_exit()` and runs `request_quit`, and
  only the `app.exit(0)` that follows a confirmed quit is let through.
  `request_quit` is single-flight: a second Cmd+Q while the dialog is open does
  not stack a second dialog.
* Quit does **not** pause the autopilot first. Between the check and SIGTERM a
  tick may dispatch one more worker; it is interrupted like any other and
  resumed next start.
* Quit does not wait for work to finish. "Wait for drain" is a possible later
  choice in the dialog.

### Single instance

* The first launch takes an exclusive `flock` on `<socket>.lock` and binds a
  unix socket; later launches fail the lock, send `focus` to the socket, wait
  for the acknowledgement and exit **without touching the release**.
* The lock is dropped by the kernel when the holder dies, so a crash never
  wedges the next launch; a stale socket file is replaced by whoever wins the
  lock. Simultaneous launches elect exactly one primary (tested with six).
* Socket paths are limited to ~100 bytes (`sun_path`); a longer path is a clear
  error.
* The socket lives in the app runtime dir (`single_instance::default_socket_path`):
  `SHELL_SOCKET` if set, else `$XDG_RUNTIME_DIR/arbiter/shell.sock`, else
  `/run/user/<uid>/arbiter/shell.sock` if that dir exists, else
  `<data-home>/run/shell.sock` (`WARDMAST_DATA_HOME`, default `~/.wardmast`),
  the same place `Wardmast.MCP.OperatorProof.run_dir/0` uses on macOS.
* Besides `focus` the socket accepts `quit`, which runs the normal Quit path
  (prompt included). The smoke test and a service manager use it instead of
  driving the tray.

## macOS app

PKG 27 (bd-5oa113). The `desktop-macos` job in `.github/workflows/release.yml`
turns a tagged release into `Arbiter-<version>-macos-arm64[-label].dmg`, attached
to the same GitHub Release as the tarballs. It needs `build` and `build-macos`
and nothing needs it, so a failure turns the run red but never holds back the
other artifacts.

* **Contents.** `Arbiter.app` is the Tauri shell with the `darwin-arm64` release
  published by `build-macos` under `Contents/Resources/release/` (fetched from
  the GitHub Release, checksum verified, staged by `scripts/stage-release.sh`).
  `tauri.macos.conf.json` (merged automatically on macOS) sets the minimum macOS
  to 13.0, the deployment target the release itself is built for.
* **Data home.** With no `WARDMAST_DATA_HOME` / `ARB_DATA_HOME` the shell uses
  `~/Library/Application Support/Wardmast` (`shell-core/src/data_home.rs`;
  `~/.wardmast` on other platforms), and always hands the result to the release
  as `WARDMAST_DATA_HOME`, so the database, the cookie and the shell's pidfile
  and keychain-backup files all live there. The server's own default is still
  `~/.wardmast` (`Wardmast.Env.data_home/0`): the `arb` CLI in a terminal needs
  `export WARDMAST_DATA_HOME="$HOME/Library/Application Support/Wardmast"` to talk to
  the app's data, and `arb doctor` reports a mismatch (data-home split-brain).
* **Menu bar.** The tray icon is a template image drawn at startup
  (`shell-core/src/tray_icon.rs`, no asset), so macOS tints it for light/dark.
  Its menu is *Open dashboard*, *Start at login* (a check item) and *Quit Arbiter*.
  Quit, and Cmd+Q / the Dock menu, go through `Shell::request_quit`: the drain
  prompt appears when workers are live.
* **Login item.** *Start at login* writes
  `~/Library/LaunchAgents/dev.arbiter.desktop.plist` (`RunAtLoad`, Aqua session
  only) pointing at the app's executable, and removes it when unticked
  (`shell-core/src/login_item.rs`; plain file work, no `launchctl`, no
  dependency). While it is on, every launch rewrites the plist if the app moved,
  so a drag to another folder or an in-place update keeps working. macOS shows
  its usual "background item added" notice and lists it under *Login Items*.
  A login start of a second copy just focuses the first (single instance).
* **Signing and notarisation** (`scripts/package-macos.sh`), by which secrets
  exist:

  | Secrets | Result | `.dmg` label |
  | --- | --- | --- |
  | none | ad hoc signed so it runs locally; Gatekeeper warns on other Macs | `-unsigned` |
  | `APPLE_CERTIFICATE` (base64 `.p12`) + `APPLE_CERTIFICATE_PASSWORD` | every Mach-O file in the app, then the app and the `.dmg`, signed with the Developer ID Application identity (hardened runtime, secure timestamp) | `-unnotarised` |
  | the above + `APPLE_ID`, `APPLE_PASSWORD` (app-specific password), `APPLE_TEAM_ID` | the app and the `.dmg` also notarised and stapled | none |

  `APPLE_SIGNING_IDENTITY` is optional (default: the one Developer ID
  Application identity in the certificate). A half-set configuration fails the
  job instead of downgrading. Nested files (erts, the NIFs) are signed before the
  app because signing the app seals them. The hardened runtime would stop the
  BEAM's JIT, so `src-tauri/Entitlements.plist` grants
  `allow-jit` and `allow-unsigned-executable-memory` (nothing else) to the app
  and to every nested binary. The workflow then mounts the `.dmg` and verifies
  with `codesign --verify --deep --strict`, plus `stapler validate` and
  `spctl --assess` for a notarised build, and writes the outcome to the run
  summary and `SIGNING_STATUS`.
* **Smoke test** (same job, from the `.dmg` itself): `scripts/smoke.sh` runs
  the installed `.app` with a private `HOME` and no data-home variable, and
  asserts the release came up with its pidfile under
  `$HOME/Library/Application Support/Wardmast` (and no `~/.wardmast`), the
  webview loaded the dashboard, and Quit stopped the release. For a notarised
  build this also runs the hardened-runtime binaries, which is what catches a
  missing entitlement.
* **Offline test.** `scripts/test-package-macos.sh` (run by `desktop.yml` on
  ubuntu) drives `package-macos.sh` with fake `codesign`/`xcrun`/`hdiutil` and
  asserts the ordering, flags, labels and failure cases. It does not exercise
  Apple's tools.
* **Operator setup.** Enrol in the Apple Developer Program, create a *Developer
  ID Application* certificate, export it as `.p12`, and add the six secrets above
  to the repository. Until then every release gets an `-unsigned` `.dmg`.
* **Known gaps.** The app icon is the 128 px placeholder PNG (Tauri derives the
  `.icns` from it), the `.dmg` has no background or window layout, there is no
  `x86_64` app (`build-macos-intel` ships a tarball only), and nothing here has
  been run on a Mac by a person: the first tagged release is the first real run.

## Linux app

PKG 22 (bd-a8ygv2). The `desktop-linux` job in `.github/workflows/release.yml`
turns a tagged release into `Arbiter-<version>-linux-x86_64.deb` and
`Arbiter-<version>-linux-x86_64.AppImage` (each with a `.sha256`), attached to
the same GitHub Release as the tarballs. It `needs: build` and nothing needs
it, so a failed desktop build turns the run red without blocking or removing the
server tarball. Both packages embed the `redhat/ubi8` x86_64 release under
`release/` (`tauri.release.conf.json`).

* **Data home and writable `RELEASE_TMP`.** With no `WARDMAST_DATA_HOME` /
  `ARB_DATA_HOME`, the shell resolves `~/.wardmast` (`shell-core/src/data_home.rs`),
  matching `Wardmast.Env.data_home/0` and the `arb` CLI — no split-brain between
  desktop and CLI. Because an installed `.deb` (`/usr/lib/Arbiter/release`) is
  root-owned and an AppImage FUSE mount is read-only, the supervisor (and
  `rel/env.sh.eex` when `$RELEASE_ROOT` is unwritable) points `RELEASE_TMP` at
  `<data-home>/tmp`.
* **Install:**
  * **Debian / Ubuntu (`.deb`):** verify with `sha256sum -c Arbiter-<version>-linux-x86_64.deb.sha256`,
    then `sudo apt install ./Arbiter-<version>-linux-x86_64.deb` (pulls
    `libwebkit2gtk-4.1-0`, `libgtk-3-0`, `libayatana-appindicator3-1`, and
    `libsecret-tools` for `secret-tool` per `tauri.linux.conf.json`).
  * **AppImage (any supported x86_64 distro):** verify with
    `sha256sum -c Arbiter-<version>-linux-x86_64.AppImage.sha256`, then
    `chmod +x Arbiter-<version>-linux-x86_64.AppImage && ./Arbiter-<version>-linux-x86_64.AppImage`.
    Requires FUSE 2 (`libfuse2` on Ubuntu 22.04 / Fedora, `libfuse2t64` on
    Ubuntu 24.04+) or `APPIMAGE_EXTRACT_AND_RUN=1` in containers without
    `/dev/fuse`, plus `secret-tool` (`libsecret-tools` / `libsecret`) and a
    running Secret Service daemon unless `WARDMAST_CLOAK_KEY_REF` and
    `SECRET_KEY_BASE_REF` are set in the environment.
* **Upgrade:**
  * **`.deb`:** `sudo apt install ./Arbiter-<new-version>-linux-x86_64.deb`.
  * **`.AppImage`:** replace the `.AppImage` file, `chmod +x`, and launch it.
  * On launch, if an older desktop-managed release is still running on the same
    data home, `release_lock` drains it with `SIGTERM` and starts the new
    version. The SQLite database (`~/.wardmast/arbiter.sqlite3`) and Secret
    Service keys persist across upgrades. If *Start at login* is enabled,
    `login_item::refresh` rewrites the autostart entry to the new binary or
    `$APPIMAGE` path.
* **Uninstall:**
  * **`.deb`:** `sudo apt remove arbiter`.
  * **`.AppImage`:** delete the `.AppImage` file.
  * Untick *Start at login* before quitting (or remove
    `~/.config/autostart/dev.arbiter.desktop.desktop`). Data (`~/.wardmast`) and
    Secret Service items (`dev.arbiter.wardmast`) are preserved unless removed
    manually.
* **Coexistence with systemd-user `wardmast.service` (refuse):**
  On launch, `shell-core/src/systemd.rs` checks `systemctl --user show
  wardmast.service` (and `<data-home>/wardmast.pid`). If `wardmast.service` is
  `active` / `activating` / `reloading` / `deactivating` on the **same**
  `WARDMAST_DATA_HOME` (or another live Wardmast server holds
  `<data-home>/wardmast.pid`), the shell **refuses** to start a second server on
  the database and surfaces `BootFailed` naming `wardmast.service`, the data
  home, and the stop/uninstall commands (`systemctl --user stop
  wardmast.service` or `arb install-service --uninstall`), with *Try again*.
  A `wardmast.service` configured for a *different* `WARDMAST_DATA_HOME` does
  not block launch.
* **Start at login:**
  The tray menu's *Start at login* toggle writes or removes
  `$XDG_CONFIG_HOME/autostart/dev.arbiter.desktop.desktop` (default
  `~/.config/autostart/dev.arbiter.desktop.desktop`, `shell-core/src/login_item.rs`).
  When launched from an AppImage, `$APPIMAGE` is recorded in `Exec=` instead of
  the ephemeral `/tmp/.mount_*` path.
* **Secrets (PKG 9):**
  Uses `secret-tool` (`Secret Service`) via `shell-core/src/credentials.rs` and
  `Wardmast.SecretRefs.Keychain`. When `secret-tool` or D-Bus Secret Service is
  unreachable (or locked) and operator `*_REF` vars are not set, the supervisor
  surfaces `State::BootFailed` immediately with the remediation message instead
  of spawning or boot-looping the release; clicking *Try again* re-runs the
  check.
* **Supported distributions / glibc floor:**
  The desktop binary (`arbiter-desktop`) and AppImage are built on **Ubuntu
  22.04** (`x86_64`), setting a **glibc 2.35** floor and requiring
  `webkit2gtk-4.1` (`libsoup3`), `gtk3`, `libayatana-appindicator3`, and
  `secret-tool` (`libsecret`). Supported x86_64 distributions include Ubuntu
  22.04+, Debian 12+, Fedora 36+, RHEL / Rocky / Alma 9+, Arch Linux, and
  openSUSE Leap 15.5+ / Tumbleweed. Older hosts (RHEL 8, Ubuntu 20.04, Debian
  11 — glibc < 2.35 and no `webkit2gtk-4.1`) are **not** supported by the
  desktop app, though they continue to run the headless server tarball (built on
  `redhat/ubi8`, glibc 2.28). No Linux ARM64 desktop package is built yet.
* **What was not exercised:**
  * In the local worktree (no `libwebkit2gtk-4.1-dev`, `dpkg-deb`, or
    `linuxdeploy`), full `.deb` / `.AppImage` bundling and `smoke.sh` against
    those two artifacts were not run locally — CI (`desktop.yml` and
    `release.yml`) builds both and runs `smoke.sh` under `xvfb-run` with
    `file:` secret refs and `SHELL_QUIT_ANSWER=yes`.
  * Interactive graphical desktop sessions across GNOME, KDE, and XFCE (live
    tray rendering/menu clicks, real Secret Service keyring unlock prompts,
    session-login XDG autostart execution, and a real `systemctl --user`
    `wardmast.service` running alongside the GUI) have not been manually tested;
    `systemd` refusal, XDG autostart file management, and unreachable Secret
    Service handling are verified via `shell-core` unit/integration tests with
    shimmed `systemctl` / `secret-tool` / `fake_release`.

## In-app updates

PKG 14 (bd-4sx1tl). The full runbook is in
[self-update.md](self-update.md#the-desktop-apps-updater-arb-server-deploy---app-update);
this is how the shell takes part.

* **What updates.** The *server release* inside the app, not the shell binary.
  The updater (`arb server deploy --app-update`, the bundled `bin/ward`) installs a
  signed release under `<data home>/releases/<tag>` and points
  `<data home>/current` at it, reusing the SelfDeploy backup, swap, health-check
  and rollback (database included). Updates come from the public GitHub Releases
  of `Wardmast/wardmast` unless `WARDMAST_UPDATE_FEED` says otherwise, and only
  after an Ed25519 signature (a key pinned in the app), the checksum, the platform
  and the version all verify.
* **The user starts it.** The dashboard (the app's window) shows *Update to vX.Y.Z*
  when a newer stable release exists; live workers are listed first (the button
  becomes *Update anyway*) and the existing confirmation applies. Nothing installs
  without that click. `WARDMAST_UPDATE_CHECK=0` turns the check off.
* **`active_release.rs`: which release runs.** At every spawn the supervisor runs
  `<data home>/current/bin/wardmast` when that release is at least as new as the
  bundled one, else the bundle; a dangling `current` (an AppImage mount that is
  gone) falls back to the bundle. `expected_version` (adopt-or-replace, see
  [Orphaned release](#orphaned-release-shell-crash)) follows the same choice. So an
  update's restart, and a rollback's, take effect when the updater stops the
  release and the shell relaunches it under the usual backoff, with no shell
  restart. This is the "stop-and-relaunch path" item 6 below left open.
* **`install_kind.rs`: how the app was installed.** At every launch the shell
  writes `<data home>/desktop-install.json` (`kind` = `macos-app`, `appimage`,
  `deb` or `portable`; the executable; the bundle's `release_dir`; the shell's own
  `shell_pid` and `shell_start`, so the CLI can tell a running shell from a record
  a past launch left behind). `appimage` and
  `macos-app` are updated in place. A **`.deb` is never overwritten by the
  updater**: the banner and the CLI say `sudo apt install ./Arbiter-<tag>-linux-x86_64.deb`.
  A server managed by `wardmast.service` (or a launchd job) is refused too, with
  `arb server deploy`.
* **`update_hold.rs`: no relaunch while the database is restored.** A rollback that
  restores the pre-update database writes `<data home>/desktop-update.hold`
  (`{"pid","at"}`); `claim` waits while its writer is alive and it is under 15
  minutes old (a Stop stays answerable), so the shell can never reopen a
  half-restored database. The updater releases the hold before it restarts the
  prior release. After any rollback it also writes `<data home>/desktop-update.retry`
  (`{"at"}`); `wait_boot_failed` polls for it and treats a fresh one (under 15
  minutes) as `Retry`, so a release that crashed at boot and was rolled back comes
  back without a click.
* **Secrets for the backup.** The backup runs the release's own `eval`, which needs
  the secret references the shell hands the release (`SECRET_KEY_BASE_REF`,
  `WARDMAST_CLOAK_KEY_REF`, keychain refs, never values). The server passes those
  references (and `WARDMAST_UPDATE_FEED`) on to the detached updater.
* **Release workflow.** The `update-manifest` job signs the release tarballs with
  the `UPDATE_SIGNING_KEY` secret and attaches `arbiter-<tag>-update.json`. It
  never blocks the release: with the secret absent it warns and publishes nothing.
  Creating the key and the secret, and rotation, are in self-update.md.
* **Not exercised.** The Rust here (`active_release`, `install_kind`,
  `update_hold` and their call sites) has unit tests but was written where no
  Rust toolchain was available: CI's `cargo test` / `cargo fmt --check` are its
  first run. No end-to-end update has been run in a built app; the Elixir flow is
  tested against a fake release (signature, checksum, platform, version refusals;
  backup, swap, rollback with and without a database restore).

## What is left for a production shell

1. ~~Build and run the `src-tauri` layer; OS quit through `request_quit`;
   app-runtime-dir socket.~~ Done (bd-4xp7zx). Linux `.deb` and `AppImage`
   packaging added (bd-a8ygv2); `.rpm` remains open.
2. ~~Run against a real release.~~ Done: SIGTERM reaches the BEAM. Still worth
   checking that shutdown fits the 15 s worker grace on a loaded box.
3. **Credentials (PKG 9):** SECRET_KEY_BASE and the Cloak key are generated on
   first run into the OS keychain and handed to the release as `keychain:` refs
   (done: `shell-core/src/credentials.rs`, `docs/secrets-at-rest.md`). Still
   open: an API token for the drain check, from the OS keychain; without a token
   every Quit asks.
4. **Data and logs:** a data dir (`WARDMAST_DATA_HOME`), release output to a
   rotating log file (the ring buffer is lost on shell exit), and a "show logs"
   menu item.
5. **Windows:** single-instance needs a named pipe or mutex; signals need
   `CTRL_BREAK`/`bin/wardmast stop`. Not attempted.
6. **Shell crash/upgrade story:** done for the orphaned release (pidfile + launch
   lock, adopt-or-refuse, see [Orphaned release](#orphaned-release-shell-crash)).
   The in-app updater uses the same stop-and-relaunch path (PKG 14, see
   [In-app updates](#in-app-updates)); still open: running it end to end in a
   built app.
7. ~~macOS login item, signing/notarisation, tray icon, `.app`/`.dmg`; Linux
   XDG autostart, `.deb`/`AppImage`~~ Done in code (bd-5oa113, bd-a8ygv2).
   Still open: notifications, and a real error UI (retry with details, "copy
   diagnostics" using the PKG 16 support bundle).
8. ~~CI~~ Done: `.github/workflows/desktop.yml` (`cargo test` on ubuntu and
   macos, Tauri build on both, Linux `.deb` + `AppImage` smoke test against a
   real release).
