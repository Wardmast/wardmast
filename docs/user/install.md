# Install

Pick the shape that fits:

| You have | Use | Notes |
| --- | --- | --- |
| A Mac (macOS 13+, Apple silicon) | [macOS app](#macos-app) | A window, a menu-bar icon, and the server inside |
| A Linux desktop (x86_64) | [Linux desktop app](#linux-desktop-app) | `.deb` or `.AppImage` |
| A Linux box with no screen | [Server tarball](#server-tarball-linux) | Runs as a service; you use the browser or `ward` |

All builds are published on the project's GitHub Releases page. Every file has
a matching `.sha256`; check it before you run anything.

Every install needs `git` and at least one agent CLI (Claude Code, Codex, …)
on the machine. The [first-run wizard](first-run.md) checks for them and tells
you what to install.

## macOS app

1. Download the `.dmg` for the latest release and its `.sha256`, then check it:

   ```sh
   shasum -a 256 -c <file>.dmg.sha256
   ```

2. Open the `.dmg` and drag the app to Applications, then open it.
3. A `.dmg` whose name ends `-unsigned` is not notarised, so Gatekeeper warns
   on first open. Only bypass the warning for a file whose checksum matched
   (right-click the app, **Open**). A build without `unsigned` or `unnotarised`
   in the name is notarised and opens normally.

The app starts the server, shows the dashboard in its window and keeps running
in the menu bar when you close the window. The menu-bar menu has **Open
dashboard**, **Start at login** and **Quit**. Quitting with workers running
asks first.

Your data lives in `~/Library/Application Support/Wardmast`. To use `ward` in a
terminal against the app's data, point it there:

```sh
export WARDMAST_DATA_HOME="$HOME/Library/Application Support/Wardmast"
```

The first launch creates the encryption key and stores it in the macOS
Keychain. [Back it up](backup-and-key-recovery.md) as soon as you can.

## Linux desktop app

Needs x86_64, glibc 2.35 or newer (Ubuntu 22.04+, Debian 12+, Fedora 36+,
RHEL-family 9+, Arch, openSUSE Leap 15.5+), a running Secret Service keyring
(GNOME Keyring, KWallet) and `secret-tool`.

**Debian or Ubuntu (`.deb`):**

```sh
sha256sum -c <file>.deb.sha256
sudo apt install ./<file>.deb
```

**Any supported distro (`.AppImage`):**

```sh
sha256sum -c <file>.AppImage.sha256
chmod +x <file>.AppImage
./<file>.AppImage
```

An AppImage needs FUSE 2 (`libfuse2`, or `libfuse2t64` on Ubuntu 24.04+). In a
container without `/dev/fuse`, set `APPIMAGE_EXTRACT_AND_RUN=1`.

The app behaves like the macOS one: window, tray icon, **Start at login**,
data in `~/.wardmast`, encryption key in the Secret Service keyring. It refuses
to start while a systemd `wardmast.service` is running on the same data home —
stop that service first (`systemctl --user stop wardmast.service`).

To uninstall: `sudo apt remove` the package (or delete the AppImage). Your data
and keyring entries are kept.

## Server tarball (Linux)

For a headless host. The tarball is a self-contained release: no Erlang or
Elixir needed. It is built against glibc 2.28, so it also runs on older
enterprise distros.

```sh
TAG=vX.Y.Z                         # the release you want
D="$HOME/.wardmast"                # the data home
mkdir -p "$D/releases/$TAG"
cd "$(mktemp -d)"
# download the asset ending -linux.tar.gz and its .sha256 from the release
sha256sum -c <file>-linux.tar.gz.sha256
tar -xzf <file>-linux.tar.gz -C "$D/releases/$TAG"
ln -sfn "releases/$TAG" "$D/current"
mkdir -p ~/.local/bin && ln -sf "$D/current/bin/ward" ~/.local/bin/ward
```

Make sure `~/.local/bin` is on your `PATH`. Then create the encryption key and
start the service:

```sh
echo "WARDMAST_CLOAK_KEY=$(openssl rand -base64 32)" >> "$D/wardmast.env"
ward install service
ward server doctor
```

`ward install service` writes a systemd user unit, enables lingering so it
starts at boot, and starts the server. Use `sudo ward install service --system`
for a system-wide unit. Secrets and `PATH` are kept in `$D/wardmast.env`
(readable only by you). The unit logs to the journal:
`journalctl --user -u wardmast.service -f`.

**Back up `WARDMAST_CLOAK_KEY` now** — see
[Backup and key recovery](backup-and-key-recovery.md).

The dashboard listens on `127.0.0.1:4848` only. To use it from another machine,
tunnel the port over SSH ([remote access](../remote-access.md)), then sign the
browser in with `ward dashboard login` run on the server.

## Check it worked

```sh
ward server doctor
```

It prints one summary line and only the checks that are warning or failing,
each with a hint. Exit status 1 means something is broken. Next:
[first run](first-run.md).
