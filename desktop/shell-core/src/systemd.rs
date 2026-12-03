//! Guard against running alongside an existing systemd-user `wardmast.service`
//! (or another Wardmast server) on the same data home.
//!
//! When the user already runs `wardmast.service` via `systemctl --user` (e.g.
//! installed with `arb install-service`), that server did not write
//! `desktop-release.json`. Without a check here, the desktop shell would see no
//! pidfile, find the preferred port busy, pick another free port, and launch a
//! **second** server against the same SQLite database.
//!
//! Policy: **refuse**. The shell never stops or hijacks a systemd-managed unit;
//! it surfaces `State::BootFailed` naming `wardmast.service` and the data home
//! so the user can stop/uninstall the service (or choose another
//! `WARDMAST_DATA_HOME`) and click *Try again*.

use crate::data_home;
use crate::release_lock;
use std::collections::HashMap;
use std::fs;
use std::path::{Component, Path, PathBuf};
use std::process::{Command, Stdio};

pub const UNIT_NAME: &str = "wardmast.service";
pub const SERVER_PIDFILE: &str = "wardmast.pid";

/// Check whether `wardmast.service` (systemd `--user`) or another Wardmast
/// server (`<data_home>/wardmast.pid`) already owns `data_home`.
///
/// Pass `systemctl = Some(path)` to use a specific `systemctl` binary (used in
/// tests); `None` uses `"systemctl"` on Linux and skips systemd on other OSes.
pub fn check_conflict(data_home: &Path, systemctl: Option<&Path>) -> Option<String> {
    let home = std::env::var_os("HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from);
    if !cfg!(target_os = "linux") && systemctl.is_none() {
        return check_pidfile(data_home);
    }
    let bin = systemctl.unwrap_or_else(|| Path::new("systemctl"));
    check_conflict_with(data_home, &|args| run_systemctl(bin, args), home.as_deref())
}

fn run_systemctl(bin: &Path, args: &[&str]) -> Option<String> {
    let out = Command::new(bin)
        .args(args)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    out.status
        .success()
        .then(|| String::from_utf8_lossy(&out.stdout).into_owned())
}

pub fn check_conflict_with(
    data_home: &Path,
    systemctl: &dyn Fn(&[&str]) -> Option<String>,
    user_home: Option<&Path>,
) -> Option<String> {
    let args = [
        "--user",
        "show",
        UNIT_NAME,
        "--property=LoadState,ActiveState,SubState,MainPID,Environment,EnvironmentFiles,WorkingDirectory,FragmentPath",
    ];
    if let Some(stdout) = systemctl(&args) {
        if let Some(msg) = check_systemd_output(data_home, &stdout, user_home) {
            return Some(msg);
        }
    }
    check_pidfile(data_home)
}

fn check_systemd_output(
    data_home: &Path,
    stdout: &str,
    user_home: Option<&Path>,
) -> Option<String> {
    let props = parse_properties(stdout);
    let active_state = props.get("ActiveState").map(String::as_str).unwrap_or("");
    if !matches!(
        active_state,
        "active" | "activating" | "reloading" | "deactivating"
    ) {
        return None;
    }

    let main_pid = props
        .get("MainPID")
        .and_then(|v| v.trim().parse::<u32>().ok())
        .filter(|&p| p > 1);
    let pidfile_matches_main = main_pid.is_some_and(|p| read_pidfile(data_home) == Some(p));
    let svc_home = resolve_service_data_home(&props, user_home);

    let same_home = pidfile_matches_main
        || svc_home
            .as_deref()
            .is_some_and(|h| paths_equal(h, data_home));
    if !same_home {
        return None;
    }

    let pid_note = main_pid.map(|p| format!(" (pid {p})")).unwrap_or_default();
    Some(format!(
        "systemd user service {UNIT_NAME} is already {active_state} on data home {}{pid_note}. \
         Stop it with `systemctl --user stop {UNIT_NAME}` (or `arb install-service --uninstall`), \
         or set WARDMAST_DATA_HOME to use a separate database",
        data_home.display()
    ))
}

fn check_pidfile(data_home: &Path) -> Option<String> {
    let pid_path = data_home.join(SERVER_PIDFILE);
    let pid = read_pidfile(data_home)?;
    if !release_lock::pid_alive(pid) || !looks_like_wardmast_process(pid) {
        return None;
    }
    Some(format!(
        "another Wardmast server (pid {pid}, recorded in {}) is already running on data home {}. \
         Stop it before launching the desktop app, or set WARDMAST_DATA_HOME to use a separate database",
        pid_path.display(),
        data_home.display()
    ))
}

fn read_pidfile(data_home: &Path) -> Option<u32> {
    fs::read_to_string(data_home.join(SERVER_PIDFILE))
        .ok()?
        .trim()
        .parse::<u32>()
        .ok()
        .filter(|&p| p > 1)
}

#[cfg(target_os = "linux")]
fn looks_like_wardmast_process(pid: u32) -> bool {
    let Ok(raw) = fs::read(format!("/proc/{pid}/cmdline")) else {
        // If /proc/<pid>/cmdline cannot be read (permissions / hidepid), fall
        // back to pid_alive(pid) so we fail safe instead of racing the DB.
        return true;
    };
    if raw.is_empty() {
        return false;
    }
    let cmdline = String::from_utf8_lossy(&raw).to_lowercase();
    if ["wardmast", "beam", "erlexec", "fake_release"]
        .iter()
        .any(|needle| cmdline.contains(needle))
    {
        return true;
    }
    fs::read_to_string(format!("/proc/{pid}/comm"))
        .ok()
        .is_some_and(|c| {
            let c = c.to_lowercase();
            ["wardmast", "beam", "erlexec", "fake_release"]
                .iter()
                .any(|n| c.contains(n))
        })
}

#[cfg(not(target_os = "linux"))]
fn looks_like_wardmast_process(_pid: u32) -> bool {
    true
}

fn parse_properties(stdout: &str) -> HashMap<String, String> {
    let mut map = HashMap::new();
    for line in stdout.lines() {
        if let Some((k, v)) = line.split_once('=') {
            map.insert(k.trim().to_string(), v.trim().to_string());
        }
    }
    map
}

fn resolve_service_data_home(
    props: &HashMap<String, String>,
    user_home: Option<&Path>,
) -> Option<PathBuf> {
    if let Some(env_str) = props.get("Environment") {
        if let Some(p) = data_home_from_env_list(env_str) {
            return Some(p);
        }
    }
    if let Some(env_files) = props.get("EnvironmentFiles") {
        if let Some(p) = data_home_from_env_files(env_files) {
            return Some(p);
        }
    }
    if let Some(unit_path) = props.get("FragmentPath").filter(|s| !s.is_empty()) {
        if let Ok(body) = fs::read_to_string(unit_path) {
            if let Some(p) = data_home_from_unit_file(&body) {
                return Some(p);
            }
        }
    }
    user_home.map(|h| data_home::default_for("linux", h))
}

fn data_home_from_env_list(env_str: &str) -> Option<PathBuf> {
    let tokens = split_systemd_tokens(env_str);
    for key in ["WARDMAST_DATA_HOME", "ARB_DATA_HOME"] {
        for tok in &tokens {
            if let Some(val) = tok.strip_prefix(&format!("{key}=")) {
                if !val.is_empty() {
                    return Some(PathBuf::from(val));
                }
            }
        }
    }
    None
}

fn data_home_from_env_files(env_files: &str) -> Option<PathBuf> {
    for tok in split_systemd_tokens(env_files) {
        if tok.starts_with('(') {
            continue;
        }
        let path = Path::new(tok.trim_start_matches('-'));
        if path.file_name().and_then(|n| n.to_str()) == Some("wardmast.env") {
            if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
                return Some(parent.to_path_buf());
            }
        }
    }
    None
}

fn data_home_from_unit_file(body: &str) -> Option<PathBuf> {
    for line in body.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("Environment=") {
            if let Some(p) = data_home_from_env_list(rest) {
                return Some(p);
            }
        } else if let Some(rest) = trimmed.strip_prefix("EnvironmentFile=") {
            if let Some(p) = data_home_from_env_files(rest) {
                return Some(p);
            }
        }
    }
    None
}

/// Split space-separated systemd property tokens, respecting `"..."` quotes.
fn split_systemd_tokens(s: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut in_quotes = false;
    let mut escape = false;
    for ch in s.chars() {
        if escape {
            cur.push(ch);
            escape = false;
        } else if ch == '\\' && in_quotes {
            escape = true;
        } else if ch == '"' {
            in_quotes = !in_quotes;
        } else if ch.is_whitespace() && !in_quotes {
            if !cur.is_empty() {
                out.push(std::mem::take(&mut cur));
            }
        } else {
            cur.push(ch);
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

fn paths_equal(a: &Path, b: &Path) -> bool {
    if let (Ok(ca), Ok(cb)) = (fs::canonicalize(a), fs::canonicalize(b)) {
        return ca == cb;
    }
    normalize_path(a) == normalize_path(b)
}

fn normalize_path(p: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for comp in p.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            other => out.push(other.as_os_str()),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("arb-systemd-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn active_wardmast_service_on_same_data_home_is_refused() {
        let home = tmp("active-same");
        let show = format!(
            "LoadState=loaded\nActiveState=active\nSubState=running\nMainPID=4242\n\
             Environment=WARDMAST_DATA_HOME={} OTHER=1\n",
            home.display()
        );
        let msg = check_conflict_with(&home, &|_| Some(show.clone()), None)
            .expect("must refuse active service on same data home");
        assert!(msg.contains("wardmast.service"), "{msg}");
        assert!(msg.contains("pid 4242"), "{msg}");
        assert!(msg.contains(&home.display().to_string()), "{msg}");
        let _ = fs::remove_dir_all(&home);
    }

    #[test]
    fn activating_service_via_environment_file_on_same_home_is_refused() {
        let home = tmp("activating-envfile");
        let show = format!(
            "LoadState=loaded\nActiveState=activating\nSubState=start-pre\nMainPID=0\n\
             EnvironmentFiles={}/wardmast.env (ignore_errors=yes)\n",
            home.display()
        );
        let msg = check_conflict_with(&home, &|_| Some(show.clone()), None)
            .expect("must refuse activating service");
        assert!(msg.contains("activating"), "{msg}");
        assert!(msg.contains("wardmast.service"), "{msg}");
        let _ = fs::remove_dir_all(&home);
    }

    #[test]
    fn active_service_defaulting_to_dot_wardmast_matches_default_data_home() {
        let root = tmp("default-home");
        let user_home = root.join("alice");
        let data_home = user_home.join(".wardmast");
        fs::create_dir_all(&data_home).unwrap();
        let show = "LoadState=loaded\nActiveState=active\nMainPID=555\nEnvironment=\n".to_string();
        let msg = check_conflict_with(&data_home, &|_| Some(show.clone()), Some(&user_home))
            .expect("default ~/.wardmast must match");
        assert!(msg.contains("wardmast.service"), "{msg}");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn active_service_on_different_data_home_is_allowed() {
        let home = tmp("diff-home");
        let other = tmp("other-home");
        let show = format!(
            "LoadState=loaded\nActiveState=active\nMainPID=4242\n\
             Environment=WARDMAST_DATA_HOME={}\n",
            other.display()
        );
        assert_eq!(
            check_conflict_with(&home, &|_| Some(show.clone()), None),
            None
        );
        let _ = fs::remove_dir_all(&home);
        let _ = fs::remove_dir_all(&other);
    }

    #[test]
    fn inactive_service_and_unreachable_systemctl_allow_when_no_pidfile() {
        let home = tmp("inactive");
        let show = format!(
            "LoadState=loaded\nActiveState=inactive\nMainPID=0\n\
             Environment=WARDMAST_DATA_HOME={}\n",
            home.display()
        );
        assert_eq!(
            check_conflict_with(&home, &|_| Some(show.clone()), None),
            None
        );
        assert_eq!(check_conflict_with(&home, &|_| None, None), None);
        let _ = fs::remove_dir_all(&home);
    }

    #[test]
    fn fragment_path_unit_file_is_parsed_when_environment_property_is_empty() {
        let root = tmp("fragment");
        let data_home = root.join("custom data");
        fs::create_dir_all(&data_home).unwrap();
        let unit = root.join("wardmast.service");
        fs::write(
            &unit,
            format!(
                "[Service]\nEnvironment=\"WARDMAST_DATA_HOME={}\"\n",
                data_home.display()
            ),
        )
        .unwrap();
        let show = format!(
            "LoadState=loaded\nActiveState=active\nMainPID=777\nFragmentPath={}\n",
            unit.display()
        );
        let msg = check_conflict_with(&data_home, &|_| Some(show.clone()), None)
            .expect("must match FragmentPath unit");
        assert!(msg.contains("wardmast.service"), "{msg}");
        let _ = fs::remove_dir_all(&root);
    }
}
