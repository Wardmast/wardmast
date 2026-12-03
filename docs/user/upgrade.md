# Upgrade

Upgrades keep your data. Before the new version takes over, Wardmast takes an
integrity-checked database snapshot; if the new version does not start
cleanly, it rolls back to the old one and, if the new version had changed the
database, restores that snapshot. Back up your [encryption key](backup-and-key-recovery.md)
first anyway.

## From the dashboard (any install that runs a release)

When a newer stable version exists, the dashboard shows an update banner with
a link to the release notes and an **Update to vX.Y.Z** button. Pressing it
asks you to confirm first and says whether the update changes the database. If
workers are running the button reads **Update anyway** and says how many will
be interrupted and automatically resumed.

On the desktop app the update is downloaded from the project's GitHub
Releases and installed only after its signature, checksum, platform and
version all verify. Nothing is installed without your click. To turn off the
update check, set `WARDMAST_UPDATE_CHECK=0` for the server.

The banner then shows *Updating to vX…* and, when the server is back, the
result: success, or the rollback and where the backup is.

An installed `.deb` is not overwritten by the in-app updater; the banner tells
you to run `sudo apt install ./<new-file>.deb` instead. For an AppImage, replace
the file with the new download.

## From a terminal (server install)

```sh
ward server deploy                    # the latest release
ward server deploy --version vX.Y.Z   # a specific one
ward server doctor                    # CLI and server should report the same version
```

It downloads the release for your platform, verifies its checksum, snapshots
the database, swaps in the new release, restarts the service, health-checks
it, and installs the matching `ward`. It keeps the current release plus three
older ones. `ward server doctor` reports the last deploy: tag, time, outcome
and snapshot path. On a Mac, use the same command in a terminal for a
service-managed install (the dashboard button is Linux-only there).

If `ward` itself is stale: `ward self-update`.

## Rolling back

Automatic rollback happens when the new release does not come back healthy
within the timeout. To go back deliberately, deploy the earlier tag:
`ward server deploy --version <earlier tag>`. If the newer release changed the
database, the old release must run on a database it understands — restore the
pre-upgrade snapshot from `<data home>/snapshots/` first
([Backup and key recovery](backup-and-key-recovery.md#recover)).

The full mechanics, including the table of what a failed deploy does to the
database, are in [self-update](../self-update.md).

## Installs made before the rename

An install that still has `~/.arbiter` and `arbiter.service` migrates once,
with a script; see [migrate-from-arbiter](../migrate-from-arbiter.md).
