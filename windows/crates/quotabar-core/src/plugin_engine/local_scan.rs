//! Reads local history without letting a slow first scan cost the provider its refresh.

use std::cell::Cell;
use std::collections::HashSet;
use std::sync::{mpsc, Condvar, Mutex, OnceLock};
use std::time::Instant;

pub(super) const PENDING_WARNING: &str =
    "Still reading your local history. Tokens will appear in a moment.";
const PENDING_RESPONSE: &str = r#"{"status":"scanning","data":{"daily":[]}}"#;

thread_local!(static PENDING: Cell<bool> = const { Cell::new(false) });

/// Clears the flag before a probe starts on this thread.
pub(super) fn begin_probe() {
    PENDING.set(false);
}

/// Whether a scan outlasted the probe that just ran on this thread.
pub(super) fn is_pending() -> bool {
    PENDING.get()
}

fn running() -> &'static (Mutex<HashSet<String>>, Condvar) {
    static RUNNING: OnceLock<(Mutex<HashSet<String>>, Condvar)> = OnceLock::new();
    RUNNING.get_or_init(Default::default)
}

struct Running(String);

impl Drop for Running {
    fn drop(&mut self) {
        let (keys, finished) = running();
        keys.lock().unwrap_or_else(|e| e.into_inner()).remove(&self.0);
        finished.notify_all();
    }
}

/// Runs `scan`, waiting until `limit`. A longer scan carries on in the background and fills
/// the scanner's own cache, so the next refresh gets its result at once.
pub(super) fn run(
    source: &str,
    opts: String,
    limit: Option<Instant>,
    scan: impl FnOnce(&str) -> String + Send + 'static,
) -> String {
    let Some(limit) = limit else { return scan(&opts) };
    let key = format!("{source}\n{opts}");
    let (keys, finished) = running();
    {
        let mut keys = keys.lock().unwrap_or_else(|e| e.into_inner());
        while keys.contains(&key) {
            let left = limit.saturating_duration_since(Instant::now());
            if left.is_zero() {
                PENDING.set(true);
                return PENDING_RESPONSE.into();
            }
            keys = finished.wait_timeout(keys, left).unwrap_or_else(|e| e.into_inner()).0;
        }
        keys.insert(key.clone());
    }
    let guard = Running(key);
    let (send, receive) = mpsc::channel();
    let spawned = std::thread::Builder::new().name(format!("scan-{source}")).spawn(move || {
        let _guard = guard;
        let _ = send.send(scan(&opts));
    });
    if let Err(error) = spawned {
        log::error!("could not start the {source} history scan: {error}");
        return r#"{"status":"runner_failed","data":{"daily":[]}}"#.into();
    }
    match receive.recv_timeout(limit.saturating_duration_since(Instant::now())) {
        Ok(result) => result,
        Err(mpsc::RecvTimeoutError::Timeout) => {
            log::warn!("{source} history scan is still running; showing limits first");
            PENDING.set(true);
            PENDING_RESPONSE.into()
        }
        Err(mpsc::RecvTimeoutError::Disconnected) => {
            log::error!("{source} history scan stopped unexpectedly");
            r#"{"status":"runner_failed","data":{"daily":[]}}"#.into()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn a_slow_scan_finishes_in_the_background_and_is_not_started_twice() {
        let soon = |ms| Some(Instant::now() + Duration::from_millis(ms));
        let (release, wait) = mpsc::channel::<()>();
        begin_probe();
        let first = run("slow-fixture", "{}".into(), soon(20), move |_| {
            let _ = wait.recv();
            "first".into()
        });
        assert_eq!(first, PENDING_RESPONSE);
        assert!(is_pending());
        let blocked = run("slow-fixture", "{}".into(), soon(20), |_| panic!("scan already running"));
        assert_eq!(blocked, PENDING_RESPONSE);

        release.send(()).unwrap();
        begin_probe();
        assert_eq!(run("slow-fixture", "{}".into(), soon(5_000), |_| "second".into()), "second");
        assert!(!is_pending());
    }
}
