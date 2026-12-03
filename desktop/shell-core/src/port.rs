use std::io;
use std::net::TcpListener;

/// The loopback port the release should bind: `preferred` when it is free,
/// otherwise an OS-assigned free one.
///
/// This is check-then-use, so another process can still take the port between
/// the probe and the release binding it; the supervisor treats a release that
/// dies at boot as a boot failure and re-picks on the next attempt.
pub fn pick_port(preferred: u16) -> io::Result<u16> {
    if preferred != 0 {
        if let Ok(l) = TcpListener::bind(("127.0.0.1", preferred)) {
            drop(l);
            return Ok(preferred);
        }
    }
    let l = TcpListener::bind(("127.0.0.1", 0))?;
    Ok(l.local_addr()?.port())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    // Sibling tests (and the OS) hand out ephemeral ports concurrently, so a
    // port released by one test can be re-bound by another before this test
    // reuses it. Each test therefore retries with a fresh port; a failed
    // attempt means a sibling raced us, not that `pick_port` is wrong.
    const ATTEMPTS: usize = 50;

    #[test]
    fn returns_preferred_when_free() {
        for _ in 0..ATTEMPTS {
            let probe = TcpListener::bind("127.0.0.1:0").unwrap();
            let free = probe.local_addr().unwrap().port();
            drop(probe);
            if pick_port(free).unwrap() == free {
                return;
            }
        }
        panic!("pick_port never returned a free preferred port in {ATTEMPTS} attempts");
    }

    #[test]
    fn falls_back_to_another_loopback_port_when_taken() {
        // `taken` stays held for the whole test, so the preferred port is
        // never free and `picked != busy` is deterministic.
        let taken = TcpListener::bind("127.0.0.1:0").unwrap();
        let busy = taken.local_addr().unwrap().port();
        for _ in 0..ATTEMPTS {
            let picked = pick_port(busy).unwrap();
            assert_ne!(picked, busy);
            assert_ne!(picked, 0);
            // pick_port released the fallback; a sibling may have grabbed it
            // since, so retry with a fresh pick if so.
            if TcpListener::bind(("127.0.0.1", picked)).is_ok() {
                return;
            }
        }
        panic!("fallback port was never bindable in {ATTEMPTS} attempts");
    }
}
