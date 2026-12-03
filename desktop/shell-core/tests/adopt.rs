//! A release orphaned by a shell crash must be adopted or replaced, never
//! raced by a second server on the same data home (PKG 26).
mod common;

use arbiter_shell_core::release_lock::{self, Record};
use arbiter_shell_core::supervisor::{State, StopOutcome, Supervisor};
use common::{free_port, spawn_fake, spawn_orphan, spawn_silent_holder, spawn_sleeper, Fake, WAIT};
use std::os::unix::fs::PermissionsExt;
use std::process::Command;
use std::time::Duration;

fn running(s: &State) -> bool {
    matches!(s, State::Running { .. })
}

fn port_of(s: &State) -> u16 {
    match s {
        State::Running { port } => *port,
        other => panic!("not running: {other:?}"),
    }
}

fn starts_in(lines: &[String]) -> usize {
    lines.iter().filter(|l| l.starts_with("start ")).count()
}

#[test]
fn adopts_a_live_release_and_starts_no_second_server() {
    let mut fake = Fake::new("adopt", &[]);
    fake.enable_data_home();
    let orphan = spawn_orphan(&fake, &[]);

    let sup = Supervisor::start(fake.config.clone());
    let state = sup.wait_for(WAIT, running).expect("adopted");

    // It connected to the orphan's port and launched nothing of its own.
    assert_eq!(port_of(&state), orphan.port);
    assert_eq!(fake.starts(), 1, "log: {:?}", fake.log_lines());
    assert_eq!(
        release_lock::read(&fake.data_home).map(|r| r.pid),
        Some(orphan.pid)
    );

    // The adopting shell owns it now: quitting stops that release.
    assert_eq!(sup.stop(), StopOutcome::Graceful);
    assert!(fake.log_lines().contains(&"exit clean".to_string()));
    assert_eq!(release_lock::read(&fake.data_home), None);
}

#[test]
fn a_stale_pidfile_is_cleaned_up_and_a_fresh_release_starts() {
    let mut fake = Fake::new("stale", &[]);
    fake.enable_data_home();
    let mut gone = Command::new("true").spawn().unwrap();
    let dead_pid = gone.id();
    gone.wait().unwrap();
    release_lock::write(
        &fake.data_home,
        &Record {
            pid: dead_pid,
            port: free_port(),
            version: None,
            start_time: None,
        },
    )
    .unwrap();

    let sup = Supervisor::start(fake.config.clone());
    let port = port_of(&sup.wait_for(WAIT, running).expect("fresh release"));

    assert_eq!(fake.starts(), 1);
    let rec = release_lock::read(&fake.data_home).expect("new record");
    assert_ne!(rec.pid, dead_pid);
    assert_eq!(rec.port, port);

    assert_eq!(sup.stop(), StopOutcome::Graceful);
    assert_eq!(release_lock::read(&fake.data_home), None);
}

#[test]
fn a_version_mismatch_stops_the_old_release_before_starting_the_new_one() {
    // The old release takes 300ms to exit after SIGTERM, like a draining server.
    let mut fake = Fake::new(
        "mismatch",
        &[("FAKE_VERSION", "2.0.0"), ("FAKE_TERM_DELAY_MS", "300")],
    );
    fake.enable_data_home();
    fake.config.expected_version = Some("2.0.0".into());
    let old = spawn_orphan(
        &fake,
        &[("FAKE_VERSION", "1.0.0"), ("FAKE_TERM_DELAY_MS", "300")],
    );

    let sup = Supervisor::start(fake.config.clone());
    let state = sup.wait_for(WAIT, running).expect("replacement is up");

    // Old: start, term, exit clean (not killed); only then the new start.
    let lines = fake.log_lines();
    assert_eq!(lines.len(), 4, "log: {lines:?}");
    assert_eq!(lines[0], format!("start port={}", old.port));
    assert_eq!(lines[1], "term");
    assert_eq!(lines[2], "exit clean");
    assert_eq!(lines[3], format!("start port={}", port_of(&state)));
    assert!(!release_lock::pid_alive(old.pid));
    let rec = release_lock::read(&fake.data_home).expect("new record");
    assert_ne!(rec.pid, old.pid);

    assert_eq!(sup.stop(), StopOutcome::Graceful);
}

#[test]
fn a_release_that_ignores_sigterm_is_killed_only_after_the_grace() {
    let mut fake = Fake::new("mismatch-kill", &[("FAKE_VERSION", "2.0.0")]);
    fake.enable_data_home();
    fake.config.expected_version = Some("2.0.0".into());
    fake.config.stop_grace = Duration::from_millis(500);
    let old = spawn_orphan(
        &fake,
        &[("FAKE_VERSION", "1.0.0"), ("FAKE_IGNORE_TERM", "1")],
    );

    let sup = Supervisor::start(fake.config.clone());
    sup.wait_for(WAIT, running).expect("replacement is up");

    assert!(!release_lock::pid_alive(old.pid));
    assert_eq!(fake.starts(), 2, "log: {:?}", fake.log_lines());
    assert_eq!(sup.stop(), StopOutcome::Graceful);
}

#[test]
fn a_live_holder_that_never_answers_is_refused_not_raced() {
    let mut fake = Fake::new("refuse", &[]);
    fake.enable_data_home();
    fake.config.ready_timeout = Duration::from_millis(300);
    fake.config.max_boot_failures = 1;
    let holder = spawn_silent_holder(&fake);

    let sup = Supervisor::start(fake.config.clone());
    let state = sup
        .wait_for(WAIT, |s| matches!(s, State::BootFailed { .. }))
        .expect("refused");

    match state {
        State::BootFailed { reason, .. } => {
            assert!(reason.contains(&holder.pid.to_string()), "{reason}")
        }
        other => panic!("{other:?}"),
    }
    assert_eq!(fake.starts(), 0, "no second server was started");
    // The record is not ours to delete.
    assert_eq!(
        release_lock::read(&fake.data_home).map(|r| r.pid),
        Some(holder.pid)
    );
    sup.stop();
}

#[test]
fn two_shells_launched_at_once_start_exactly_one_server() {
    let mut fake = Fake::new("two-shells", &[]);
    fake.enable_data_home();

    let a = Supervisor::start(fake.config.clone());
    let b = Supervisor::start(fake.config.clone());
    let port_a = port_of(&a.wait_for(WAIT, running).expect("a is up"));
    let port_b = port_of(&b.wait_for(WAIT, running).expect("b is up"));

    assert_eq!(port_a, port_b, "both shells show the same server");
    assert_eq!(
        starts_in(&fake.log_lines()),
        1,
        "log: {:?}",
        fake.log_lines()
    );

    // Whichever one stops first takes the server down; the other may relaunch
    // before it is stopped too. Both end up stopped either way.
    b.stop();
    a.stop();
}

/// The recorded release died and an unrelated process reused its pid, while a
/// different server (`foreign_version`) answers on the recorded port. The shell
/// must treat the record as stale: signal neither the reused pid nor the
/// foreign server, adopt nothing, and start its own release.
fn assert_reused_pid_is_not_touched(name: &str, expected: &str, foreign_version: &str) {
    let mut fake = Fake::new(name, &[("FAKE_VERSION", expected)]);
    fake.enable_data_home();
    fake.config.expected_version = Some(expected.into());
    let foreign_log = fake.log.with_file_name("foreign.log");
    let _ = std::fs::remove_file(&foreign_log);

    let foreign = spawn_fake(&foreign_log, &[("FAKE_VERSION", foreign_version)]);
    let reused = spawn_sleeper();
    release_lock::write(
        &fake.data_home,
        &Record {
            pid: reused.pid,
            port: foreign.port,
            version: None,
            // Not the start time of `reused`: the pid now belongs to someone else.
            start_time: Some("start-time-of-the-dead-release".into()),
        },
    )
    .unwrap();

    let sup = Supervisor::start(fake.config.clone());
    let port = port_of(&sup.wait_for(WAIT, running).expect("its own release"));

    assert_ne!(port, foreign.port, "adopted a server it did not start");
    assert_eq!(fake.starts(), 1, "log: {:?}", fake.log_lines());
    let rec = release_lock::read(&fake.data_home).expect("new record");
    assert_ne!(rec.pid, reused.pid);
    assert_ne!(rec.pid, foreign.pid);
    assert_eq!(rec.port, port);

    // Nothing was signalled: both are still running and the foreign server
    // never saw SIGTERM.
    assert!(
        release_lock::pid_alive(reused.pid),
        "reused pid was signalled"
    );
    assert!(
        release_lock::pid_alive(foreign.pid),
        "foreign server was signalled"
    );
    let foreign_lines: Vec<String> = std::fs::read_to_string(&foreign_log)
        .unwrap()
        .lines()
        .map(str::to_string)
        .collect();
    assert_eq!(
        foreign_lines,
        vec![format!("start port={}", foreign.port)],
        "foreign server was told to stop"
    );

    assert_eq!(sup.stop(), StopOutcome::Graceful);
    assert!(
        release_lock::pid_alive(reused.pid),
        "reused pid killed on quit"
    );
    assert!(
        release_lock::pid_alive(foreign.pid),
        "foreign server killed on quit"
    );
}

#[test]
fn a_reused_pid_with_another_version_on_its_port_is_not_signalled() {
    assert_reused_pid_is_not_touched("reused-mismatch", "2.0.0", "1.0.0");
}

#[test]
fn a_reused_pid_with_the_same_version_on_its_port_is_not_adopted() {
    assert_reused_pid_is_not_touched("reused-same", "1.0.0", "1.0.0");
}

#[test]
fn quit_during_a_version_mismatch_replacement_is_answered_at_once() {
    // The old release takes far longer to drain than the test is willing to wait.
    let mut fake = Fake::new("mismatch-quit", &[("FAKE_VERSION", "2.0.0")]);
    fake.enable_data_home();
    fake.config.expected_version = Some("2.0.0".into());
    fake.config.stop_grace = Duration::from_secs(30);
    let old = spawn_orphan(
        &fake,
        &[("FAKE_VERSION", "1.0.0"), ("FAKE_TERM_DELAY_MS", "2000")],
    );

    let sup = Supervisor::start(fake.config.clone());
    // The shell is replacing the old release: it has sent SIGTERM and waits.
    sup.wait_for(WAIT, |s| matches!(s, State::Restarting { .. }))
        .expect("replacing");

    let started = std::time::Instant::now();
    assert_eq!(sup.stop(), StopOutcome::NotRunning);
    assert!(
        started.elapsed() < Duration::from_secs(10),
        "Quit waited out the grace period: {:?}",
        started.elapsed()
    );
    // No second server was started, and the draining one was not SIGKILLed.
    assert_eq!(fake.starts(), 1, "log: {:?}", fake.log_lines());
    drop(old);
}

#[test]
fn existing_systemd_user_service_on_same_data_home_is_refused() {
    let mut fake = Fake::new("systemd-same", &[]);
    fake.enable_data_home();
    std::fs::create_dir_all(&fake.data_home).unwrap();

    // Stand-in for a running systemd-user `wardmast.service` on the same data home.
    let service_log = fake.log.with_file_name("service.log");
    let _ = std::fs::remove_file(&service_log);
    let service = spawn_fake(&service_log, &[]);
    let wardmast_pid = fake.data_home.join("wardmast.pid");
    std::fs::write(&wardmast_pid, format!("{}\n", service.pid)).unwrap();

    // Real `systemctl` shim script reporting wardmast.service active on fake.data_home.
    let bin_dir = fake.log.with_file_name("bin");
    std::fs::create_dir_all(&bin_dir).unwrap();
    let systemctl = bin_dir.join("systemctl");
    let state_file = fake.log.with_file_name("svc_active");
    std::fs::write(&state_file, "active").unwrap();
    let script = format!(
        "#!/bin/sh\n\
         state=$(cat \"{}\")\n\
         if [ \"$state\" = \"active\" ]; then\n\
           echo \"LoadState=loaded\"\n\
           echo \"ActiveState=active\"\n\
           echo \"SubState=running\"\n\
           echo \"MainPID={}\"\n\
           echo \"Environment=WARDMAST_DATA_HOME={}\"\n\
           echo \"WorkingDirectory={}\"\n\
         else\n\
           echo \"LoadState=loaded\"\n\
           echo \"ActiveState=inactive\"\n\
           echo \"SubState=dead\"\n\
           echo \"MainPID=0\"\n\
         fi\n",
        state_file.display(),
        service.pid,
        fake.data_home.display(),
        fake.data_home.display()
    );
    std::fs::write(&systemctl, script).unwrap();
    std::fs::set_permissions(&systemctl, std::fs::Permissions::from_mode(0o755)).unwrap();
    fake.config.systemctl = Some(systemctl);

    let sup = Supervisor::start(fake.config.clone());
    let state = sup
        .wait_for(WAIT, |s| matches!(s, State::BootFailed { .. }))
        .expect("refused because wardmast.service is active");

    match state {
        State::BootFailed { reason, .. } => {
            assert!(reason.contains("wardmast.service"), "{reason}");
            assert!(
                reason.contains(&fake.data_home.display().to_string()),
                "{reason}"
            );
        }
        other => panic!("{other:?}"),
    }
    assert_eq!(fake.starts(), 0, "no second server was started");
    assert!(release_lock::pid_alive(service.pid), "service untouched");
    assert_eq!(
        std::fs::read_to_string(&service_log).unwrap().trim(),
        format!("start port={}", service.port)
    );

    // Stopping wardmast.service lets `retry()` start the bundled release.
    std::fs::write(&state_file, "inactive").unwrap();
    let _ = std::fs::remove_file(&wardmast_pid);
    drop(service);
    sup.retry();
    sup.wait_for(WAIT, running)
        .expect("starts once service stops");
    assert_eq!(fake.starts(), 1);
    assert_eq!(sup.stop(), StopOutcome::Graceful);
}

#[test]
fn existing_systemd_user_service_on_different_data_home_does_not_block() {
    let mut fake = Fake::new("systemd-other", &[]);
    fake.enable_data_home();
    let other_home = fake.log.with_file_name("other-data-home");
    std::fs::create_dir_all(&other_home).unwrap();

    let bin_dir = fake.log.with_file_name("bin-other");
    std::fs::create_dir_all(&bin_dir).unwrap();
    let systemctl = bin_dir.join("systemctl");
    let script = format!(
        "#!/bin/sh\n\
         echo \"LoadState=loaded\"\n\
         echo \"ActiveState=active\"\n\
         echo \"SubState=running\"\n\
         echo \"MainPID=999999\"\n\
         echo \"Environment=WARDMAST_DATA_HOME={}\"\n\
         echo \"WorkingDirectory={}\"\n",
        other_home.display(),
        other_home.display()
    );
    std::fs::write(&systemctl, script).unwrap();
    std::fs::set_permissions(&systemctl, std::fs::Permissions::from_mode(0o755)).unwrap();
    fake.config.systemctl = Some(systemctl);

    let sup = Supervisor::start(fake.config.clone());
    sup.wait_for(WAIT, running)
        .expect("different data home must not block launch");
    assert_eq!(fake.starts(), 1);
    assert_eq!(sup.stop(), StopOutcome::Graceful);
}

#[test]
fn live_wardmast_pid_without_systemd_bus_still_refuses_second_server() {
    let mut fake = Fake::new("wardmast-pid", &[]);
    fake.enable_data_home();
    std::fs::create_dir_all(&fake.data_home).unwrap();

    let service_log = fake.log.with_file_name("service.log");
    let _ = std::fs::remove_file(&service_log);
    let service = spawn_fake(&service_log, &[]);
    std::fs::write(
        fake.data_home.join("wardmast.pid"),
        format!("{}\n", service.pid),
    )
    .unwrap();
    // Point systemctl at a missing binary so only wardmast.pid can catch it.
    fake.config.systemctl = Some(fake.log.with_file_name("no-such-systemctl"));

    let sup = Supervisor::start(fake.config.clone());
    let state = sup
        .wait_for(WAIT, |s| matches!(s, State::BootFailed { .. }))
        .expect("refused via wardmast.pid");
    match state {
        State::BootFailed { reason, .. } => {
            assert!(reason.contains(&service.pid.to_string()), "{reason}");
        }
        other => panic!("{other:?}"),
    }
    assert_eq!(fake.starts(), 0);
    assert!(release_lock::pid_alive(service.pid));
    sup.stop();
}
