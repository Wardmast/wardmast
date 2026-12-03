# Backup and key recovery

Two things matter, and they are different:

| What | Where | If you lose it |
| --- | --- | --- |
| **The database** — tickets, runs, settings, encrypted secrets | one SQLite file in the data home | Your history and configuration are gone |
| **The encryption key** (`WARDMAST_CLOAK_KEY`, the "Cloak key") | the OS keychain (desktop app) or `wardmast.env` / a secret manager (server) | Every stored secret — tracker tokens, provider credentials — is permanently unreadable. The database itself still opens. |

The data home is `~/.wardmast` (Linux and the server), or
`~/Library/Application Support/Wardmast` for the macOS app. A database backup
without the key cannot restore your secrets, and the key without a database
restores nothing, so keep both.

## Back up the encryption key

**In the dashboard (desktop app and any install):** open **About** → **Cloak
key backup** → **Back up the key**, which is the page `/settings/key-backup`.

- **Export the key** downloads it once. It is not displayed on the page, and
  the export closes as soon as it is made. Store the file in a password
  manager or other safe place — not next to the database.
- **I have backed it up elsewhere** records that you keep the key somewhere
  else (a secret manager, a password manager).

Either way Wardmast records the date, the method and a fingerprint (the first
8 hex characters of the key's SHA-256), never the key itself. To export
again, delete `cloak-key-backup.json` from the data home.

`ward server doctor` shows a `key backup` warning until a backup is recorded.

**On a server install** the key is the `WARDMAST_CLOAK_KEY` line in
`<data home>/wardmast.env`. Copy that value to your password manager. If you
use a secret manager pointer (`WARDMAST_CLOAK_KEY_REF`), the key lives there
and you back it up with that service. See [secrets at rest](../secrets-at-rest.md).

## Back up the database

Wardmast takes an integrity-checked snapshot automatically before every
upgrade, into `<data home>/snapshots/` (it keeps the newest five). See
[Upgrade](upgrade.md). For your own scheduled backups:

1. Stop the server: quit the desktop app (or
   `systemctl --user stop wardmast.service` on a server). Wait for
   `ward scheduler status` to report `quiescent` first if workers are running.
2. Copy the database file and any `-wal` and `-shm` files beside it. They are
   in the data home (`ls "$HOME/.wardmast"/*.sqlite3*`).
3. Start the server again.

Copying the file while the server runs can produce a torn copy; do not.

## Recover

**Restore the database:** stop the server, move the current `.sqlite3` and its
`-wal`/`-shm` files aside (do not delete them), put the backup in their place,
and start the server. A snapshot from `snapshots/` is a plain SQLite file and
is restored the same way. Restore the key that was current when the backup was
taken.

**Lost the key, but the database is fine:** stored secrets cannot be decrypted
and cannot be recovered. The key must be restored from your backup. If it is
truly gone: put the original key back if you can find it; otherwise start with
a new key and re-enter every secret — tracker tokens
(`ward workspace secret set`), provider credentials (the Providers page, Log
in) — since the old values are unreadable. Never discard the old database
until you are sure.

**Desktop app and the keychain.** The app never creates a replacement key by
itself: if the keychain is locked, unreachable, or the item has gone missing,
the app refuses to start and tells you which item (service name shown in the
message) to unlock or restore, because a new key would orphan every stored
secret. Unlock the keychain, or restore the item from your key backup.

**Rotate the key** (if it leaked, or on a schedule): follow
[Cloak key rotation](../cloak-key-rotation.md). Rotating changes the key; it
does not replace a backup, so back up the new key too.
