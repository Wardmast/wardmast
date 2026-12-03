//! The "Start at login" toggle (macOS launchd + Linux XDG autostart).
//!
//! * **macOS:** a per-user launchd agent plist in `~/Library/LaunchAgents`
//!   with `RunAtLoad`, which launchd loads at the next login. Writing or removing
//!   the file is the whole mechanism (no `launchctl`, no extra dependency).
//! * **Linux:** an XDG Desktop Entry `.desktop` file in
//!   `$XDG_CONFIG_HOME/autostart` (default `~/.config/autostart`), read by
//!   GNOME, KDE, XFCE and other freedesktop-compliant sessions at login. When
//!   running as an AppImage (`$APPIMAGE` set), the entry records the persistent
//!   AppImage path rather than the transient FUSE mount under `/tmp`.
//!
//! The entry runs the app's own executable, so the single-instance socket
//! makes a second start (the user opening the app by hand) just focus the
//! first. The path is baked into the file, so [`LoginItem::refresh`] rewrites
//! it at every launch when the toggle is on: an app or AppImage that was moved
//! or updated in place keeps launching at login.

use std::ffi::OsStr;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

/// Agent / desktop-entry identifier (also the file stem).
pub const LABEL: &str = "dev.arbiter.desktop";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Launchd,
    XdgAutostart,
}

#[derive(Debug, Clone)]
pub struct LoginItem {
    /// Directory the item lives in (`~/Library/LaunchAgents` or `~/.config/autostart`).
    pub dir: PathBuf,
    /// The executable started at login.
    pub program: PathBuf,
    /// Platform format.
    pub kind: Kind,
}

impl LoginItem {
    /// macOS launchd plist item.
    pub fn new(dir: PathBuf, program: PathBuf) -> Self {
        Self {
            dir,
            program,
            kind: Kind::Launchd,
        }
    }

    /// Linux XDG autostart `.desktop` item.
    pub fn xdg(dir: PathBuf, program: PathBuf) -> Self {
        Self {
            dir,
            program,
            kind: Kind::XdgAutostart,
        }
    }

    /// The per-user macOS agent directory under `home`.
    pub fn agents_dir(home: &Path) -> PathBuf {
        home.join("Library").join("LaunchAgents")
    }

    /// The per-user Linux XDG autostart directory (`$XDG_CONFIG_HOME/autostart`,
    /// falling back to `$HOME/.config/autostart`).
    pub fn autostart_dir(xdg_config_home: Option<&Path>, home: &Path) -> PathBuf {
        let base = xdg_config_home
            .filter(|p| !p.as_os_str().is_empty())
            .map(Path::to_path_buf)
            .unwrap_or_else(|| home.join(".config"));
        base.join("autostart")
    }

    /// Path of the managed login-item file.
    pub fn path(&self) -> PathBuf {
        match self.kind {
            Kind::Launchd => self.dir.join(format!("{LABEL}.plist")),
            Kind::XdgAutostart => self.dir.join(format!("{LABEL}.desktop")),
        }
    }

    pub fn plist_path(&self) -> PathBuf {
        self.path()
    }

    /// The file contents for `self.kind` and `self.program`.
    pub fn contents(&self) -> String {
        match self.kind {
            Kind::Launchd => self.plist(),
            Kind::XdgAutostart => self.desktop_entry(),
        }
    }

    /// The macOS launchd agent definition for `self.program`.
    pub fn plist(&self) -> String {
        let program = xml_escape(&self.program.to_string_lossy());
        [
            r#"<?xml version="1.0" encoding="UTF-8"?>"#.to_string(),
            r#"<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">"#.to_string(),
            r#"<plist version="1.0">"#.to_string(),
            "<dict>".to_string(),
            "    <key>Label</key>".to_string(),
            format!("    <string>{LABEL}</string>"),
            "    <key>ProgramArguments</key>".to_string(),
            "    <array>".to_string(),
            format!("        <string>{program}</string>"),
            "    </array>".to_string(),
            "    <key>RunAtLoad</key>".to_string(),
            "    <true/>".to_string(),
            "    <key>LimitLoadToSessionType</key>".to_string(),
            "    <string>Aqua</string>".to_string(),
            "    <key>ProcessType</key>".to_string(),
            "    <string>Interactive</string>".to_string(),
            "</dict>".to_string(),
            "</plist>".to_string(),
            String::new(),
        ]
        .join("\n")
    }

    /// The Linux XDG Autostart `.desktop` definition for `self.program`.
    pub fn desktop_entry(&self) -> String {
        let exec = xdg_exec_escape(&self.program.to_string_lossy());
        [
            "[Desktop Entry]".to_string(),
            "Type=Application".to_string(),
            "Name=Arbiter".to_string(),
            "Comment=Arbiter desktop shell".to_string(),
            format!("Exec={exec}"),
            "Terminal=false".to_string(),
            "X-GNOME-Autostart-enabled=true".to_string(),
            String::new(),
        ]
        .join("\n")
    }

    pub fn is_enabled(&self) -> bool {
        self.path().is_file()
    }

    pub fn enable(&self) -> io::Result<()> {
        fs::create_dir_all(&self.dir)?;
        let target = self.path();
        let name = target.file_name().and_then(|n| n.to_str()).unwrap_or(LABEL);
        let tmp = self.dir.join(format!(".{name}.tmp"));
        fs::write(&tmp, self.contents())?;
        fs::rename(&tmp, target)
    }

    /// Removing an item that is not there is not an error.
    pub fn disable(&self) -> io::Result<()> {
        match fs::remove_file(self.path()) {
            Err(e) if e.kind() != io::ErrorKind::NotFound => Err(e),
            _ => Ok(()),
        }
    }

    /// Rewrite the login item if the toggle is on and it names a different
    /// program. Returns whether it rewrote anything.
    pub fn refresh(&self) -> io::Result<bool> {
        if !self.is_enabled() {
            return Ok(false);
        }
        if fs::read_to_string(self.path()).is_ok_and(|b| b == self.contents()) {
            return Ok(false);
        }
        self.enable()?;
        Ok(true)
    }
}

/// On Linux, prefer `$APPIMAGE` when running from an AppImage so autostart
/// does not record the ephemeral FUSE mount path under `/tmp/.mount_*`.
pub fn linux_program(appimage: Option<&OsStr>, current_exe: Option<PathBuf>) -> Option<PathBuf> {
    appimage
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or(current_exe)
}

fn xml_escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
}

/// Escape an `Exec=` argument per the XDG Desktop Entry Specification.
fn xdg_exec_escape(s: &str) -> String {
    let field_escaped = s.replace('%', "%%");
    let needs_quotes = field_escaped.is_empty()
        || field_escaped.chars().any(|c| {
            matches!(
                c,
                ' ' | '\t'
                    | '\n'
                    | '"'
                    | '\''
                    | '\\'
                    | '>'
                    | '<'
                    | '~'
                    | '|'
                    | '&'
                    | ';'
                    | '$'
                    | '*'
                    | '?'
                    | '#'
                    | '('
                    | ')'
                    | '`'
            )
        });
    if !needs_quotes {
        return field_escaped;
    }
    let mut out = String::with_capacity(field_escaped.len() + 4);
    out.push('"');
    for ch in field_escaped.chars() {
        if matches!(ch, '"' | '`' | '$' | '\\') {
            out.push('\\');
        }
        out.push(ch);
    }
    out.push('"');
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn item(name: &str) -> (LoginItem, PathBuf) {
        let root = std::env::temp_dir().join(format!("arb-login-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let dir = root.join("Library").join("LaunchAgents");
        (
            LoginItem::new(
                dir,
                PathBuf::from("/Applications/Arbiter.app/Contents/MacOS/arbiter-desktop"),
            ),
            root,
        )
    }

    #[test]
    fn enable_writes_a_run_at_load_agent_and_disable_removes_it() {
        let (it, root) = item("toggle");
        assert!(!it.is_enabled());
        it.enable().unwrap();
        assert!(it.is_enabled());
        let body = fs::read_to_string(it.plist_path()).unwrap();
        assert!(body.contains("<key>Label</key>\n    <string>dev.arbiter.desktop</string>"));
        assert!(body.contains("<key>RunAtLoad</key>\n    <true/>"));
        assert!(body
            .contains("<string>/Applications/Arbiter.app/Contents/MacOS/arbiter-desktop</string>"));
        it.disable().unwrap();
        assert!(!it.is_enabled());
        it.disable().unwrap(); // idempotent
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn the_plist_escapes_xml_in_the_program_path() {
        let it = LoginItem::new(PathBuf::from("/x"), PathBuf::from("/A & B/<app>/bin"));
        let body = it.plist();
        assert!(body.contains("<string>/A &amp; B/&lt;app&gt;/bin</string>"));
        assert!(!body.contains("/A & B"));
    }

    #[test]
    fn enable_is_atomic_and_leaves_no_temp_file_behind() {
        let (it, root) = item("atomic");
        it.enable().unwrap();
        it.enable().unwrap();
        let names: Vec<_> = fs::read_dir(&it.dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        assert_eq!(names, vec![format!("{LABEL}.plist")]);
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn refresh_does_nothing_while_the_toggle_is_off() {
        let (it, root) = item("off");
        assert!(!it.refresh().unwrap());
        assert!(!it.plist_path().exists());
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn refresh_repoints_an_item_whose_app_moved() {
        let (it, root) = item("moved");
        it.enable().unwrap();
        assert!(!it.refresh().unwrap(), "same program: nothing to rewrite");
        let moved = LoginItem::new(
            it.dir.clone(),
            PathBuf::from("/Users/me/Apps/Arbiter.app/Contents/MacOS/arbiter-desktop"),
        );
        assert!(moved.refresh().unwrap());
        let body = fs::read_to_string(moved.plist_path()).unwrap();
        assert!(body.contains("/Users/me/Apps/Arbiter.app"));
        assert!(!body.contains("/Applications/Arbiter.app"));
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn autostart_dir_prefers_xdg_config_home_over_dot_config() {
        let home = Path::new("/home/alice");
        assert_eq!(
            LoginItem::autostart_dir(None, home),
            PathBuf::from("/home/alice/.config/autostart")
        );
        assert_eq!(
            LoginItem::autostart_dir(Some(Path::new("")), home),
            PathBuf::from("/home/alice/.config/autostart")
        );
        assert_eq!(
            LoginItem::autostart_dir(Some(Path::new("/custom/cfg")), home),
            PathBuf::from("/custom/cfg/autostart")
        );
    }

    #[test]
    fn linux_enable_writes_xdg_desktop_entry_and_disable_removes_it() {
        let root = std::env::temp_dir().join(format!("arb-xdg-login-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let dir = LoginItem::autostart_dir(None, &root);
        let it = LoginItem::xdg(dir.clone(), PathBuf::from("/usr/bin/arbiter-desktop"));

        assert!(!it.is_enabled());
        it.enable().unwrap();
        assert!(it.is_enabled());

        let path = dir.join(format!("{LABEL}.desktop"));
        assert_eq!(it.path(), path);
        let body = fs::read_to_string(&path).unwrap();
        assert!(body.contains("[Desktop Entry]\n"), "{body}");
        assert!(body.contains("Type=Application\n"), "{body}");
        assert!(body.contains("Name=Arbiter\n"), "{body}");
        assert!(body.contains("Exec=/usr/bin/arbiter-desktop\n"), "{body}");
        assert!(body.contains("X-GNOME-Autostart-enabled=true\n"), "{body}");

        // Atomic write leaves no temp files behind.
        let names: Vec<_> = fs::read_dir(&dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        assert_eq!(names, vec![format!("{LABEL}.desktop")]);

        // Clean removal + idempotent disable.
        it.disable().unwrap();
        assert!(!it.is_enabled());
        assert!(!path.exists());
        it.disable().unwrap();
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn linux_desktop_entry_escapes_spaces_and_special_chars_in_exec() {
        let it = LoginItem::xdg(
            PathBuf::from("/x"),
            PathBuf::from(r#"/home/a b/100%/$dir/"Arbiter".AppImage"#),
        );
        let body = it.desktop_entry();
        assert!(
            body.contains(r#"Exec="/home/a b/100%%/\$dir/\"Arbiter\".AppImage""#),
            "{body}"
        );
    }

    #[test]
    fn linux_refresh_repoints_a_moved_appimage_and_prefers_appimage_env() {
        let root = std::env::temp_dir().join(format!("arb-xdg-moved-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let dir = LoginItem::autostart_dir(None, &root);

        let prog = linux_program(
            Some(std::ffi::OsStr::new("/home/me/Apps/Arbiter-0.1.0.AppImage")),
            Some(PathBuf::from(
                "/tmp/.mount_Arbite123/usr/bin/arbiter-desktop",
            )),
        );
        assert_eq!(
            prog,
            Some(PathBuf::from("/home/me/Apps/Arbiter-0.1.0.AppImage"))
        );

        let it = LoginItem::xdg(dir.clone(), prog.unwrap());
        it.enable().unwrap();
        assert!(!it.refresh().unwrap());

        let moved = LoginItem::xdg(dir, PathBuf::from("/home/me/Apps/Arbiter-0.2.0.AppImage"));
        assert!(moved.refresh().unwrap());
        let body = fs::read_to_string(moved.path()).unwrap();
        assert!(body.contains("Exec=/home/me/Apps/Arbiter-0.2.0.AppImage\n"));
        assert!(!body.contains("0.1.0"));
        let _ = fs::remove_dir_all(&root);
    }
}
