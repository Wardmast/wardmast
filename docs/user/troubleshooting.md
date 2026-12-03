# Troubleshooting

Start with:

```sh
ward server doctor --all
```

Each check is `ok`, `warn`, `fail` or `n/a`, with a hint for anything that is
not `ok`. Only `fail` makes the exit status 1. `ward server doctor --spawn`
also starts a real test worker per enabled provider.

## Collect diagnostics for a bug report

Dashboard: **About** → **Download diagnostics bundle**. Terminal:

```sh
ward support bundle --out bundle.tar.gz
```

It contains the version, platform, configuration and the tail of the server
log, with secrets redacted. Read it before you attach it anywhere.

## `ward` cannot reach the server

- Is the server running? Desktop app: is it open (tray icon)? Service:
  `systemctl --user status wardmast.service`, or on macOS
  `launchctl print gui/$(id -u)/com.wardmast.server`.
- Wrong data home or port. The desktop app on macOS keeps data in
  `~/Library/Application Support/Wardmast`; point the CLI there with
  `export WARDMAST_DATA_HOME="$HOME/Library/Application Support/Wardmast"`.
  `ward server doctor` flags a data-home mismatch. The desktop app picks a
  free port if 4848 is taken; the CLI follows `WARDMAST_PORT` if set.
- `ward: command not found`: add `~/.local/bin` to `PATH`.
- Version mismatch between `ward` and the server: `ward self-update`, or
  upgrade the server ([Upgrade](upgrade.md)).

## The server will not start

| Symptom | Cause and fix |
| --- | --- |
| Boot fails mentioning `WARDMAST_CLOAK_KEY` | The encryption key is missing or its pointer cannot be resolved. Server install: add the key to `wardmast.env`. Restore it from your backup if you lost it ([key recovery](backup-and-key-recovery.md)). |
| Desktop app refuses to start, naming a keychain item | Keychain locked or unreachable, or the item is missing. Unlock it, or restore the item from your key backup. On Linux this needs a running Secret Service and `secret-tool`. |
| Desktop app refuses, naming `wardmast.service` | A systemd service already runs on the same data home. Stop it (`systemctl --user stop wardmast.service`). |
| Desktop window shows a failure page with output | The server did not become ready after three tries. Read the output, fix, and press **Try again**. Quit still works. |
| Port already in use | Another server holds 4848. Stop it, or set `WARDMAST_PORT`. |
| macOS: "cannot be opened because the developer cannot be verified" | The app or tarball is unsigned or quarantined. Only after the checksum matched, clear it: `xattr -dr com.apple.quarantine <path>`. See [running on macOS](../running-on-macos.md). |

Logs: the journal for a systemd service
(`journalctl --user -u wardmast.service -f`); `<data home>/log/wardmast.log`
for a macOS launchd service; the desktop app shows the tail of the release
output when boot fails.

## A worker will not run

- **Ticket is Ready but nothing starts.** The Board shows the reason. Common
  ones: the autopilot is paused (`ward scheduler status`), a concurrency limit
  is reached, the provider is paused (`ward provider list`) or over its
  quota pace, or the repo is not registered (`ward repo list`).
- **Provider shows Not installed / Needs upgrade / auth failure.** Install or
  upgrade the CLI, then sign in again from **Providers** → **Re-authenticate**.
  `ward server doctor --all` lists provider checks.
- **Worker finished but nothing merged.** Open the ticket and **Merge queue**.
  A parked ticket is waiting on CI, a conflict or your ruling:
  `ward attention`.
- **Tracker connection fails.** Use **Test connection** on the tracker pane;
  re-enter the token with `ward workspace secret set`.

## The dashboard asks me to sign in

The dashboard has no address bypass. From the server host run
`ward dashboard login`, open the printed link in the browser and confirm it;
the link works once and expires within a couple of minutes. For a remote
browser, tunnel the port first ([remote access](../remote-access.md)).

## An update failed

The banner shows the result. `ward server doctor` reports the last deploy and
the snapshot path. A failed update rolls back by itself; see
[Upgrade](upgrade.md#rolling-back).
