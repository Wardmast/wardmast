//! How this app was installed, recorded for the in-app updater (PKG 14).
//!
//! Only the shell knows its own executable path and `$APPIMAGE`, so it writes
//! `<data home>/desktop-install.json` at every launch:
//!
//! ```json
//! {"kind":"appimage","exe":"/home/me/Arbiter.AppImage","release_dir":"/tmp/.mount_x/usr/lib/Arbiter/release","shell_pid":4242,"shell_start":"123456"}
//! ```
//!
//! `shell_pid` / `shell_start` (the shell's pid and `release_lock::start_time`)
//! are what let the CLI tell "a shell is running and will relaunch the release"
//! from a record left behind by an earlier launch: the file is never removed,
//! and on Linux the data home is shared with a CLI-started server.
//!
//! The server (`Wardmast.Release.InstallKind`) and the CLI updater
//! (`WardmastCli.Cmd.ReleaseDeploy.AppUpdate.InstallGuard`) read it. Only
//! `appimage` and `macos-app` are updated in place; a `deb` is managed by apt and
//! is told how to update instead. The release's own data (database, keys) is
//! never inside the app, so nothing here is touched by an update.

use std::ffi::OsStr;
use std::fs;
use std::io;
use std::path::Path;

pub const FILE: &str = "desktop-install.json";

/// Classify the install from the environment the shell runs in.
///
/// * macOS: `macos-app`
/// * `$APPIMAGE` set: `appimage`
/// * a Linux executable under `/usr` or `/opt` (where a `.deb` puts it): `deb`
/// * anything else: `portable`, which the updater does not touch
pub fn detect(macos: bool, appimage: Option<&OsStr>, exe: Option<&Path>) -> &'static str {
    if macos {
        return "macos-app";
    }
    if appimage.is_some_and(|v| !v.is_empty()) {
        return "appimage";
    }
    match exe {
        Some(p) if p.starts_with("/usr") || p.starts_with("/opt") => "deb",
        _ => "portable",
    }
}

/// Write the record atomically (temp file, then rename).
pub fn write(
    data_home: &Path,
    kind: &str,
    exe: Option<&Path>,
    release_dir: &Path,
) -> io::Result<()> {
    fs::create_dir_all(data_home)?;
    let body = serde_json::json!({
        "kind": kind,
        "exe": exe.map(|p| p.to_string_lossy().into_owned()),
        "release_dir": release_dir.to_string_lossy(),
        "shell_pid": std::process::id(),
        "shell_start": crate::release_lock::start_time(std::process::id()),
    });
    let tmp = data_home.join(format!("{FILE}.tmp"));
    fs::write(&tmp, body.to_string())?;
    fs::rename(&tmp, data_home.join(FILE))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    #[test]
    fn macos_is_a_macos_app() {
        assert_eq!(
            detect(true, None, Some(Path::new("/Applications/Arbiter.app"))),
            "macos-app"
        );
    }

    #[test]
    fn appimage_env_wins_over_the_exe_path() {
        let exe = PathBuf::from("/tmp/.mount_abc/usr/bin/arbiter-desktop");
        assert_eq!(
            detect(false, Some(OsStr::new("/home/me/A.AppImage")), Some(&exe)),
            "appimage"
        );
    }

    #[test]
    fn an_empty_appimage_var_is_not_an_appimage() {
        let exe = Path::new("/usr/bin/arbiter-desktop");
        assert_eq!(detect(false, Some(OsStr::new("")), Some(exe)), "deb");
    }

    #[test]
    fn a_package_path_is_a_deb() {
        assert_eq!(
            detect(false, None, Some(Path::new("/usr/bin/arbiter-desktop"))),
            "deb"
        );
        assert_eq!(
            detect(false, None, Some(Path::new("/opt/Arbiter/arbiter-desktop"))),
            "deb"
        );
    }

    #[test]
    fn anything_else_is_portable_and_never_updated() {
        let exe = Path::new("/home/me/bin/arbiter-desktop");
        assert_eq!(detect(false, None, Some(exe)), "portable");
        assert_eq!(detect(false, None, None), "portable");
    }

    #[test]
    fn writes_a_record_the_server_can_read() {
        let dir = std::env::temp_dir().join(format!("arb-install-kind-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        write(
            &dir,
            "appimage",
            Some(Path::new("/x/A.AppImage")),
            Path::new("/m/release"),
        )
        .unwrap();
        let v: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(dir.join(FILE)).unwrap()).unwrap();
        assert_eq!(v["kind"], "appimage");
        assert_eq!(v["shell_pid"], std::process::id());
        assert_eq!(v["release_dir"], "/m/release");
        assert_eq!(v["exe"], "/x/A.AppImage");
        assert!(!dir.join(format!("{FILE}.tmp")).exists());
        let _ = fs::remove_dir_all(&dir);
    }
}
