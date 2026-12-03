//! Which release the shell launches: the app's bundle, or one an update installed.
//!
//! The in-app updater installs a newer server release under
//! `<data home>/releases/<tag>` and points `<data home>/current` at it. The shell
//! runs `current` when it holds a runnable release at least as new as the
//! bundled one, and the bundled one otherwise (a new app package brings a newer
//! bundle than an old update). `WardmastCli.Cmd.ReleaseDeploy.AppUpdate.Bundle`
//! applies the same rule when it chooses the rollback target, so both agree.
//!
//! The choice is made again at every spawn ([`resolve_program`]), so an update's
//! restart (stop the release; the shell relaunches) lands on the new release
//! without the shell being restarted, and so does a rollback.

use crate::release_lock::bundled_version;
use std::path::{Path, PathBuf};

fn version_tuple(v: &str) -> Option<(u64, u64, u64)> {
    let core = v.trim().trim_start_matches('v').split('-').next()?;
    let mut it = core.split('.');
    let t = (
        it.next()?.parse().ok()?,
        it.next()?.parse().ok()?,
        it.next()?.parse().ok()?,
    );
    it.next().is_none().then_some(t)
}

/// The release directory to run: `<data home>/current` or `bundled`.
pub fn pick(bundled: &Path, data_home: Option<&Path>) -> PathBuf {
    let Some(home) = data_home else {
        return bundled.to_path_buf();
    };
    let current = home.join("current");
    if !current.join("bin").join("wardmast").exists() {
        return bundled.to_path_buf();
    }
    let cur = bundled_version(&current).and_then(|v| version_tuple(&v));
    let bun = bundled_version(bundled).and_then(|v| version_tuple(&v));
    match (cur, bun) {
        (Some(c), Some(b)) if c >= b => current,
        (Some(_), None) => current,
        _ => bundled.to_path_buf(),
    }
}

/// `program` (`<bundle>/bin/wardmast`) or, when an update installed a release
/// that should run instead, that release's `bin/wardmast`. A program that is not
/// laid out as a release (the test doubles) is returned unchanged.
pub fn resolve_program(program: &Path, data_home: Option<&Path>) -> PathBuf {
    let is_release_bin = program.file_name().is_some_and(|n| n == "wardmast")
        && program
            .parent()
            .and_then(Path::file_name)
            .is_some_and(|n| n == "bin");
    let Some(bundled) = program
        .parent()
        .and_then(Path::parent)
        .filter(|_| is_release_bin)
    else {
        return program.to_path_buf();
    };
    pick(bundled, data_home).join("bin").join("wardmast")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn release(dir: &Path, version: &str) {
        fs::create_dir_all(dir.join("bin")).unwrap();
        fs::create_dir_all(dir.join("releases")).unwrap();
        fs::write(dir.join("bin").join("wardmast"), "#!/bin/sh\n").unwrap();
        fs::write(
            dir.join("releases").join("start_erl.data"),
            format!("14.0 {version}\n"),
        )
        .unwrap();
    }

    fn root(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("arb-active-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn without_a_current_release_the_bundle_runs() {
        let r = root("nocurrent");
        release(&r.join("bundle"), "2.0.0");
        assert_eq!(
            pick(&r.join("bundle"), Some(&r.join("home"))),
            r.join("bundle")
        );
        assert_eq!(pick(&r.join("bundle"), None), r.join("bundle"));
    }

    #[test]
    fn a_newer_current_release_runs() {
        let r = root("newer");
        release(&r.join("bundle"), "2.0.0");
        release(&r.join("home").join("releases").join("v2.1.0"), "2.1.0");
        std::os::unix::fs::symlink(r.join("home/releases/v2.1.0"), r.join("home/current")).unwrap();
        assert_eq!(
            pick(&r.join("bundle"), Some(&r.join("home"))),
            r.join("home/current")
        );
    }

    #[test]
    fn a_newer_bundle_beats_an_older_update() {
        let r = root("olderupdate");
        release(&r.join("bundle"), "2.2.0");
        release(&r.join("home").join("releases").join("v2.1.0"), "2.1.0");
        std::os::unix::fs::symlink(r.join("home/releases/v2.1.0"), r.join("home/current")).unwrap();
        assert_eq!(
            pick(&r.join("bundle"), Some(&r.join("home"))),
            r.join("bundle")
        );
    }

    #[test]
    fn a_dangling_current_falls_back_to_the_bundle() {
        let r = root("dangling");
        release(&r.join("bundle"), "2.0.0");
        fs::create_dir_all(r.join("home")).unwrap();
        std::os::unix::fs::symlink(r.join("gone"), r.join("home/current")).unwrap();
        assert_eq!(
            pick(&r.join("bundle"), Some(&r.join("home"))),
            r.join("bundle")
        );
    }

    #[test]
    fn versions_compare_numerically() {
        assert!(version_tuple("2.10.0") > version_tuple("2.9.0"));
        assert_eq!(version_tuple("v1.2.3-5-gabc"), Some((1, 2, 3)));
        assert_eq!(version_tuple("nightly"), None);
    }

    #[test]
    fn resolve_program_follows_the_pick_and_leaves_test_doubles_alone() {
        let r = root("resolve");
        release(&r.join("bundle"), "2.0.0");
        release(&r.join("home").join("releases").join("v2.1.0"), "2.1.0");
        std::os::unix::fs::symlink(r.join("home/releases/v2.1.0"), r.join("home/current")).unwrap();
        let program = r.join("bundle/bin/wardmast");
        assert_eq!(
            resolve_program(&program, Some(&r.join("home"))),
            r.join("home/current/bin/wardmast")
        );
        let fake = PathBuf::from("/x/fake_release");
        assert_eq!(resolve_program(&fake, Some(&r.join("home"))), fake);
    }
}
