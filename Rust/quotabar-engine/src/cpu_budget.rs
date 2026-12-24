//! One CPU allowance for every scan in this process.
//!
//! Scanners never ask for a budget. [`CancelToken::is_cancelled`](crate::context::CancelToken) and
//! SQLite's progress hook both call [`checkpoint`], so any loop that can be cancelled, and any query
//! that runs long enough to matter, is charged here. A new scanner is covered without extra code.
//!
//! Threads are charged for the CPU time they used, never for waiting on a disk or a server, and
//! share one ledger per priority: four scan threads get one core between them, not one each.
//!
//! The macOS scan worker is limited from outside by the app, which can also stop code that never
//! reaches a checkpoint (`ProcessTreeCPUGovernor`). It sets [`GOVERNED_ENV`], and this module then
//! stands aside so work is not slowed twice.

use std::cell::Cell;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

/// Holds the core fraction an outside governor enforces on this process.
pub const GOVERNED_ENV: &str = "QUOTABAR_CPU_GOVERNED";

/// A refresh someone is waiting for may use one core.
const INTERACTIVE: Allowance = Allowance {
    core_fraction: 1.0,
    burst: Duration::from_millis(500),
};
/// Scheduled work keeps to a quarter of one core. Matches `ScanCPUBudget.background` in Swift.
const BACKGROUND: Allowance = Allowance {
    core_fraction: 0.25,
    burst: Duration::from_millis(100),
};

/// Reading the thread clock costs a system call, so charge in slices rather than per line.
const SLICE: Duration = Duration::from_millis(4);
/// A paused scan still notices cancellation this quickly.
const MAX_NAP: Duration = Duration::from_millis(50);

#[derive(Clone, Copy)]
struct Allowance {
    core_fraction: f64,
    /// CPU time available at once after an idle spell, so a warm refresh is not delayed.
    burst: Duration,
}

/// Tracks when the CPU time already used will have been paid for.
struct Ledger {
    allowance: Allowance,
    paid_until: Mutex<Option<Instant>>,
}

impl Ledger {
    const fn new(allowance: Allowance) -> Ledger {
        Ledger {
            allowance,
            paid_until: Mutex::new(None),
        }
    }

    /// Record `used` CPU time and return the instant the caller may continue.
    fn charge(&self, used: Duration, now: Instant) -> Instant {
        let fraction = self.allowance.core_fraction;
        let burst = self.allowance.burst.div_f64(fraction);
        let mut paid_until = self.paid_until.lock().unwrap_or_else(|e| e.into_inner());
        let start = paid_until.map_or(now, |until| until.max(now));
        let end = start + used.div_f64(fraction);
        *paid_until = Some(end);
        end.checked_sub(burst).unwrap_or(now)
    }
}

static INTERACTIVE_LEDGER: Ledger = Ledger::new(INTERACTIVE);
static BACKGROUND_LEDGER: Ledger = Ledger::new(BACKGROUND);

#[derive(Clone, Copy)]
struct Meter {
    background: bool,
    reading: Option<(Instant, Duration)>,
}

thread_local! {
    static METER: Cell<Meter> = const { Cell::new(Meter { background: false, reading: None }) };
    static WAITED: Cell<Duration> = const { Cell::new(Duration::ZERO) };
}

/// Charge this thread for its work since the last checkpoint and wait out any overdraft. Returns
/// the time spent waiting.
pub(crate) fn checkpoint(background: bool, stopped: impl Fn() -> bool) -> Duration {
    METER.with(|meter| {
        let state = meter.get();
        if state.background != background {
            meter.set(Meter {
                background,
                ..state
            });
        }
    });
    settle(stopped)
}

/// [`checkpoint`] for code without a cancel token. The thread keeps the priority it last scanned at.
pub(crate) fn checkpoint_inherited() {
    settle(|| false);
}

fn settle(stopped: impl Fn() -> bool) -> Duration {
    if governed_fraction().is_some() {
        return Duration::ZERO;
    }
    METER.with(|meter| {
        let state = meter.get();
        let now = Instant::now();
        if let Some((at, _)) = state.reading {
            if now.duration_since(at) < SLICE {
                return Duration::ZERO;
            }
        }
        let Some(cpu) = clock::thread_cpu_time() else {
            return Duration::ZERO;
        };
        meter.set(Meter {
            reading: Some((now, cpu)),
            ..state
        });
        // A thread's first reading is only a baseline: earlier work may not have been a scan.
        let Some((_, previous)) = state.reading else {
            return Duration::ZERO;
        };
        let ledger = if state.background {
            &BACKGROUND_LEDGER
        } else {
            &INTERACTIVE_LEDGER
        };
        let used = cpu.saturating_sub(previous);
        if used.is_zero() {
            return Duration::ZERO;
        }
        let resume_at = ledger.charge(used, now);
        while !stopped() {
            let left = resume_at.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            std::thread::sleep(left.min(MAX_NAP));
        }
        let waited = now.elapsed();
        WAITED.set(WAITED.get() + waited);
        waited
    })
}

/// How long this thread has been held to its allowance so far, wherever that happened.
pub(crate) fn thread_waited() -> Duration {
    WAITED.get()
}

/// Stands in for a pause, without the CPU work that would earn one.
#[cfg(test)]
pub(crate) fn pause_for_test(duration: Duration) {
    std::thread::sleep(duration);
    WAITED.set(WAITED.get() + duration);
}

/// A wall-clock limit that allows for the time an outside governor keeps this process paused.
pub(crate) fn stretch(limit: Duration) -> Duration {
    governed_fraction().map_or(limit, |fraction| limit.div_f64(fraction))
}

fn governed_fraction() -> Option<f64> {
    static FRACTION: OnceLock<Option<f64>> = OnceLock::new();
    *FRACTION.get_or_init(|| parse_fraction(&std::env::var(GOVERNED_ENV).ok()?))
}

fn parse_fraction(raw: &str) -> Option<f64> {
    let fraction: f64 = raw.parse().ok()?;
    (fraction > 0.0).then(|| fraction.clamp(0.1, 1.0))
}

#[cfg(target_os = "macos")]
mod clock {
    use std::time::Duration;

    extern "C" {
        fn clock_gettime_nsec_np(clock: std::os::raw::c_int) -> u64;
        fn pthread_main_np() -> std::os::raw::c_int;
    }
    const CLOCK_THREAD_CPUTIME_ID: std::os::raw::c_int = 16;

    /// `None` on the main thread, which draws the UI and must never be made to wait.
    pub fn thread_cpu_time() -> Option<Duration> {
        // SAFETY: both calls take no pointers and have no preconditions.
        unsafe {
            (pthread_main_np() == 0)
                .then(|| Duration::from_nanos(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)))
        }
    }
}

#[cfg(windows)]
mod clock {
    use std::time::Duration;

    #[repr(C)]
    #[derive(Default)]
    struct FileTime {
        low: u32,
        high: u32,
    }

    impl FileTime {
        fn hundred_nanos(&self) -> u64 {
            (u64::from(self.high) << 32) | u64::from(self.low)
        }
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn GetCurrentThread() -> *mut std::ffi::c_void;
        fn GetThreadTimes(
            thread: *mut std::ffi::c_void,
            creation: *mut FileTime,
            exit: *mut FileTime,
            kernel: *mut FileTime,
            user: *mut FileTime,
        ) -> i32;
    }

    pub fn thread_cpu_time() -> Option<Duration> {
        let (mut creation, mut exit) = (FileTime::default(), FileTime::default());
        let (mut kernel, mut user) = (FileTime::default(), FileTime::default());
        // SAFETY: the pseudo-handle is always valid and every pointer is a live local.
        let ok = unsafe {
            GetThreadTimes(
                GetCurrentThread(),
                &mut creation,
                &mut exit,
                &mut kernel,
                &mut user,
            )
        };
        (ok != 0)
            .then(|| Duration::from_nanos((kernel.hundred_nanos() + user.hundred_nanos()) * 100))
    }
}

#[cfg(target_os = "linux")]
mod clock {
    use std::{mem::MaybeUninit, time::Duration};

    /// Every thread is charged, including the main one: the Linux CLI's probes run on worker
    /// threads, so there is no UI thread to exempt. A GUI shell that scans on its GTK main
    /// thread would need the macOS-style exemption.
    pub fn thread_cpu_time() -> Option<Duration> {
        // libc supplies the target's time_t/timespec ABI, including 32-bit time64 targets.
        let mut timespec = MaybeUninit::<libc::timespec>::zeroed();
        // SAFETY: clock_gettime writes one libc::timespec through a valid local pointer.
        let ok =
            unsafe { libc::clock_gettime(libc::CLOCK_THREAD_CPUTIME_ID, timespec.as_mut_ptr()) };
        if ok != 0 {
            return None;
        }
        // SAFETY: a successful clock_gettime initialized the timespec.
        let timespec = unsafe { timespec.assume_init() };
        // Reject invalid times rather than normalizing or fabricating a duration.
        let seconds = u64::try_from(timespec.tv_sec).ok()?;
        let nanos = u32::try_from(timespec.tv_nsec).ok()?;
        (nanos < 1_000_000_000).then(|| Duration::new(seconds, nanos))
    }
}

#[cfg(not(any(target_os = "macos", windows, target_os = "linux")))]
mod clock {
    /// No shipped app runs here.
    pub fn thread_cpu_time() -> Option<std::time::Duration> {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::context::CancelToken;

    #[test]
    fn a_ledger_spends_its_burst_then_holds_the_average() {
        let ledger = Ledger::new(BACKGROUND);
        let now = Instant::now();
        // The burst is free.
        assert!(ledger.charge(Duration::from_millis(100), now) <= now);
        // After it, a quarter of a core means 10 ms of work costs 40 ms of wall time.
        assert_eq!(
            ledger.charge(Duration::from_millis(10), now),
            now + Duration::from_millis(40)
        );
        // Threads share the ledger, so the next one queues behind the first.
        assert_eq!(
            ledger.charge(Duration::from_millis(10), now),
            now + Duration::from_millis(80)
        );
        // An idle spell restores the burst but never banks more than that.
        let later = now + Duration::from_secs(3600);
        assert!(ledger.charge(Duration::from_millis(100), later) <= later);
        assert!(ledger.charge(Duration::from_millis(10), later) > later);
    }

    #[test]
    fn governed_fractions_are_parsed_and_bounded() {
        assert_eq!(parse_fraction("0.25"), Some(0.25));
        assert_eq!(parse_fraction("0.0001"), Some(0.1));
        assert_eq!(parse_fraction("8"), Some(1.0));
        assert_eq!(parse_fraction("0"), None);
        assert_eq!(parse_fraction("NaN"), None);
        assert_eq!(parse_fraction("no"), None);
    }

    /// The contract scanners rely on: a loop that only checks for cancellation is limited, however
    /// many threads run it.
    #[cfg(any(target_os = "macos", windows, target_os = "linux"))]
    #[test]
    fn a_loop_that_only_checks_cancellation_stays_inside_the_shared_allowance() {
        let mut cancel = CancelToken::new();
        cancel.background = true;
        let started = Instant::now();
        let used: Duration = std::thread::scope(|scope| {
            let threads: Vec<_> = (0..4)
                .map(|_| {
                    scope.spawn(|| {
                        let before = clock::thread_cpu_time().unwrap();
                        while started.elapsed() < Duration::from_millis(2_000) {
                            std::hint::black_box((0..2_000u64).sum::<u64>());
                            let _ = cancel.is_cancelled();
                        }
                        clock::thread_cpu_time().unwrap() - before
                    })
                })
                .collect();
            threads.into_iter().map(|t| t.join().unwrap()).sum()
        });
        let share = used.as_secs_f64() / started.elapsed().as_secs_f64();
        // Four free-running threads would use about 4.0.
        assert!(share < 0.6, "four background threads used {share:.2} cores");
    }

    #[cfg(any(target_os = "macos", windows, target_os = "linux"))]
    #[test]
    fn cancelling_ends_a_long_wait() {
        let mut cancel = CancelToken::new();
        cancel.background = true;
        // Owe far more than the test may wait for.
        BACKGROUND_LEDGER.charge(Duration::from_millis(1), Instant::now());
        let waiter = cancel.clone();
        let thread = std::thread::spawn(move || {
            while !waiter.is_cancelled() {
                std::hint::black_box((0..2_000u64).sum::<u64>());
            }
        });
        std::thread::sleep(Duration::from_millis(300));
        let cancelled = Instant::now();
        cancel.cancel();
        thread.join().unwrap();
        assert!(cancelled.elapsed() < Duration::from_millis(500));
    }
}
