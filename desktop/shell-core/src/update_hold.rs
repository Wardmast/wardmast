//! The "do not relaunch yet" file an update writes while it replaces the database.
//!
//! The supervisor relaunches a release that exits; that is how an update's
//! restart works (the updater stops the old release and the shell starts
//! `<data home>/current`). A rollback that restores the pre-update database must
//! keep the server down while the file is replaced, so the updater
//! (`WardmastCli.Cmd.ReleaseDeploy.AppUpdate.Hold`) writes
//! `<data home>/desktop-update.hold` = `{"pid":…,"at":<unix secs>}` first and
//! removes it after. The supervisor does not launch while the hold is *live*:
//! its writer's pid is alive and it is younger than [`MAX_AGE_SECS`], so a
//! crashed updater cannot keep the app down for more than a quarter of an hour.

use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

pub const FILE: &str = "desktop-update.hold";
pub const MAX_AGE_SECS: u64 = 15 * 60;

pub fn path(data_home: &Path) -> PathBuf {
    data_home.join(FILE)
}

/// The "try again" marker an update writes after a rollback swap
/// (`WardmastCli.Cmd.ReleaseDeploy.AppUpdate.Hold.signal_retry/0`).
pub const RETRY_FILE: &str = "desktop-update.retry";

pub fn retry_path(data_home: &Path) -> PathBuf {
    data_home.join(RETRY_FILE)
}

/// Consume a fresh retry marker: `true` when the updater re-pointed `current`
/// (a rollback) while the shell had given up on a release that kept crashing at
/// boot, so the shell should launch again instead of waiting for a click. A
/// marker older than [`MAX_AGE_SECS`] is stale and is dropped without effect.
pub fn take_retry(data_home: &Path) -> bool {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    take_retry_at(data_home, now)
}

/// [`take_retry`] with the clock injected.
pub fn take_retry_at(data_home: &Path, now_secs: u64) -> bool {
    let p = retry_path(data_home);
    let Ok(body) = fs::read_to_string(&p) else {
        return false;
    };
    let _ = fs::remove_file(&p);
    serde_json::from_str::<serde_json::Value>(&body)
        .ok()
        .and_then(|v| v.get("at").and_then(|a| a.as_u64()))
        .is_some_and(|at| now_secs.saturating_sub(at) < MAX_AGE_SECS)
}

/// Whether a live hold exists right now.
pub fn active(data_home: &Path) -> bool {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    active_at(data_home, now, pid_alive)
}

/// [`active`] with the clock and the liveness probe injected.
pub fn active_at(data_home: &Path, now_secs: u64, alive: impl Fn(u32) -> bool) -> bool {
    let Ok(body) = fs::read_to_string(path(data_home)) else {
        return false;
    };
    let Ok(v) = serde_json::from_str::<serde_json::Value>(&body) else {
        return false;
    };
    let pid = v.get("pid").and_then(pid_of);
    let at = v.get("at").and_then(|a| a.as_u64());
    let (Some(pid), Some(at)) = (pid, at) else {
        return false;
    };
    now_secs.saturating_sub(at) < MAX_AGE_SECS && alive(pid)
}

// The updater writes its OS pid as a string (`System.pid/0`); accept a number too.
fn pid_of(v: &serde_json::Value) -> Option<u32> {
    v.as_u64()
        .map(|n| n as u32)
        .or_else(|| v.as_str().and_then(|s| s.parse().ok()))
}

fn pid_alive(pid: u32) -> bool {
    if pid == 0 {
        return false;
    }
    // SAFETY: signal 0 only checks that the process exists.
    let rc = unsafe { libc::kill(pid as libc::pid_t, 0) };
    rc == 0 || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn home(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("arb-hold-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn no_file_means_no_hold() {
        assert!(!active_at(&home("none"), 1_000, |_| true));
    }

    #[test]
    fn a_fresh_hold_by_a_live_pid_is_active() {
        let h = home("live");
        fs::write(path(&h), r#"{"pid":"4242","at":1000}"#).unwrap();
        assert!(active_at(&h, 1_100, |p| p == 4242));
    }

    #[test]
    fn a_dead_writer_releases_the_hold() {
        let h = home("dead");
        fs::write(path(&h), r#"{"pid":"4242","at":1000}"#).unwrap();
        assert!(!active_at(&h, 1_100, |_| false));
    }

    #[test]
    fn an_old_hold_expires_even_if_the_pid_is_alive() {
        let h = home("old");
        fs::write(path(&h), r#"{"pid":4242,"at":1000}"#).unwrap();
        assert!(!active_at(&h, 1_000 + MAX_AGE_SECS, |_| true));
    }

    #[test]
    fn garbage_is_no_hold() {
        let h = home("junk");
        fs::write(path(&h), "{nope").unwrap();
        assert!(!active_at(&h, 1_000, |_| true));
    }

    #[test]
    fn a_fresh_retry_marker_is_consumed_once() {
        let h = home("retry");
        fs::write(retry_path(&h), r#"{"at":1000}"#).unwrap();
        assert!(take_retry_at(&h, 1_100));
        assert!(!retry_path(&h).exists());
        assert!(!take_retry_at(&h, 1_100));
    }

    #[test]
    fn a_stale_or_garbled_retry_marker_is_dropped_without_effect() {
        let h = home("retry-old");
        fs::write(retry_path(&h), r#"{"at":1000}"#).unwrap();
        assert!(!take_retry_at(&h, 1_000 + MAX_AGE_SECS));
        assert!(!retry_path(&h).exists());
        fs::write(retry_path(&h), "{nope").unwrap();
        assert!(!take_retry_at(&h, 1_000));
        assert!(!retry_path(&h).exists());
    }

    #[test]
    fn no_retry_marker_is_no_retry() {
        assert!(!take_retry_at(&home("retry-none"), 1_000));
    }

    #[test]
    fn this_process_is_alive() {
        assert!(pid_alive(std::process::id()));
    }
}
