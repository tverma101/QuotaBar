//! Store refresh-thread semantics: the scan worker depends on `refresh_now` *joining* an in-flight
//! background refresh rather than returning while the download is still racing process exit.

use super::super::store::{PricingStore, SourceId, StoreConfig};
use crate::context::CancelToken;
use crate::http::{HttpClient, HttpError, Request, Response};
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};
use tempfile::TempDir;

/// A fetch that blocks inside `send` until the test releases it, so the background refresh thread
/// is provably mid-flight when the joining caller arrives.
struct LatchedHttp {
    entered: Arc<AtomicBool>,
    release: Arc<(Mutex<bool>, Condvar)>,
}

impl HttpClient for LatchedHttp {
    fn send(&self, _request: &Request, _cancel: &CancelToken) -> Result<Response, HttpError> {
        self.entered.store(true, Ordering::SeqCst);
        let (lock, condvar) = &*self.release;
        let mut released = lock.lock().unwrap();
        while !*released {
            released = condvar.wait(released).unwrap();
        }
        Ok(Response {
            status: 200,
            headers: vec![],
            body: br#"{"test-model":{"input_cost_per_token":0.000001,"output_cost_per_token":0.000002}}"#
                .to_vec(),
        })
    }
}

fn latch_store(
    dir: &TempDir,
) -> (
    Arc<PricingStore>,
    Arc<AtomicBool>,
    Arc<(Mutex<bool>, Condvar)>,
) {
    let entered = Arc::new(AtomicBool::new(false));
    let release = Arc::new((Mutex::new(false), Condvar::new()));
    let http = LatchedHttp {
        entered: Arc::clone(&entered),
        release: Arc::clone(&release),
    };
    let store = PricingStore::new(StoreConfig {
        http: Arc::new(http),
        cache_dir: Some(dir.path().to_path_buf()),
        now: Arc::new(crate::context::now_timestamp),
        source_urls: HashMap::from([(
            SourceId::Litellm,
            "https://litellm.test/prices".to_string(),
        )]),
        bundled: Arc::new(|_| None),
    });
    (store, entered, release)
}

fn wait_for(flag: &AtomicBool) {
    let deadline = Instant::now() + Duration::from_secs(5);
    while !flag.load(Ordering::SeqCst) {
        assert!(
            Instant::now() < deadline,
            "timed out waiting for background thread"
        );
        std::thread::sleep(Duration::from_millis(5));
    }
}

#[test]
fn refresh_now_joins_an_inflight_background_refresh() {
    let dir = TempDir::new().unwrap();
    let (store, entered, release) = latch_store(&dir);

    // A due source with skip=false starts the detached refresh thread, which blocks in the fetch.
    let _ = store.current(false);
    wait_for(&entered);

    // The joining call must not complete while the download is still in flight: returning early
    // here is exactly what let one-shot scan workers exit before the catalog ever landed.
    let joining = {
        let store = Arc::clone(&store);
        std::thread::spawn(move || {
            store.refresh_now();
        })
    };
    std::thread::sleep(Duration::from_millis(300));
    assert!(
        !joining.is_finished(),
        "refresh_now returned while the in-flight refresh was still downloading"
    );

    let (lock, condvar) = &*release;
    *lock.lock().unwrap() = true;
    condvar.notify_all();
    joining
        .join()
        .expect("joining thread must finish once the download completes");

    assert!(
        !store.status()["refreshRunning"].as_bool().unwrap_or(true),
        "refresh must have completed after the join"
    );
    assert!(
        store.cache_file(SourceId::Litellm).exists(),
        "the joined refresh must land its catalog in the shared disk cache"
    );
}

#[test]
fn refresh_now_deadline_returns_instead_of_waiting_forever() {
    let dir = TempDir::new().unwrap();
    let (store, entered, _release) = latch_store(&dir);
    let _ = store.current(false);
    wait_for(&entered);

    // A deadline that is already reached must not wait at all: the worker exits and the detached
    // thread dies with the process, which is no worse than never having started it.
    store.refresh_now_deadline(Some(Instant::now()));
    assert!(
        store.status()["refreshRunning"].as_bool().unwrap_or(false),
        "the abandoned background refresh is still running (the process would kill it on exit)"
    );
}

#[test]
fn join_pricing_activity_waits_for_inflight_discovery() {
    let dir = TempDir::new().unwrap();
    let (_, _, _) = latch_store(&dir);

    // Discovery only fetches when OpenRouter is a configured source.
    {
        // latch_store wires only Litellm; reconfigure through a dedicated store for this test.
    }
    let entered2 = Arc::new(AtomicBool::new(false));
    let release2 = Arc::new((Mutex::new(false), Condvar::new()));
    let http = LatchedHttp {
        entered: Arc::clone(&entered2),
        release: Arc::clone(&release2),
    };
    let store = PricingStore::new(StoreConfig {
        http: Arc::new(http),
        cache_dir: Some(dir.path().to_path_buf()),
        now: Arc::new(crate::context::now_timestamp),
        source_urls: HashMap::from([(
            SourceId::OpenRouter,
            "https://openrouter.test/models".to_string(),
        )]),
        bundled: Arc::new(|_| None),
    });
    let entered = entered2;
    let release = release2;
    let _ = entered;
    // An unknown model reported during a fold queues discovery, which starts its own detached
    // OpenRouter download. The worker's join must cover it too, not just the hourly refresh.
    store.report_unknown_models(["brand-new-model"]);
    store.schedule_discovery_if_queued(false);
    wait_for(&entered);

    let joining = {
        let store = Arc::clone(&store);
        std::thread::spawn(move || {
            store.join_pricing_activity(None);
        })
    };
    std::thread::sleep(Duration::from_millis(300));
    assert!(
        !joining.is_finished(),
        "join_pricing_activity returned while discovery was still downloading"
    );

    let (lock, condvar) = &*release;
    *lock.lock().unwrap() = true;
    condvar.notify_all();
    joining
        .join()
        .expect("joining thread must finish once discovery completes");
    assert!(
        !store.status()["discoveryRunning"].as_bool().unwrap_or(true),
        "discovery must have completed after the join"
    );
}

/// Serves one OpenRouter model and counts requests.
struct CountingHttp(Arc<std::sync::atomic::AtomicUsize>);

impl HttpClient for CountingHttp {
    fn send(&self, _request: &Request, _cancel: &CancelToken) -> Result<Response, HttpError> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(Response {
            status: 200,
            headers: vec![],
            body: br#"{"data":[{"id":"anthropic/claude-next-7.8","pricing":{"prompt":"0.000004","completion":"0.00002"}}],"total_count":1,"links":{"next":null}}"#
                .to_vec(),
        })
    }
}

#[test]
fn discovery_limits_hold_across_short_lived_workers() {
    let dir = TempDir::new().unwrap();
    let fetches = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    // Each call is a new scan worker: a fresh store over the same cache directory.
    let worker = |now: f64, model: &str| {
        let store = PricingStore::new(StoreConfig {
            http: Arc::new(CountingHttp(Arc::clone(&fetches))),
            cache_dir: Some(dir.path().to_path_buf()),
            now: Arc::new(move || now),
            source_urls: HashMap::from([(
                SourceId::OpenRouter,
                "https://openrouter.test/models".to_string(),
            )]),
            bundled: Arc::new(|_| None),
        });
        // Load the disk state without starting the hourly refresh this test does not cover.
        let _ = store.status();
        store.report_unknown_models([model]);
        store.run_discovery_now(false);
        let priced = store.current(true).resolve(model).is_some();
        (fetches.load(Ordering::SeqCst), priced)
    };
    let start = 1_800_000_000.0;
    assert_eq!(worker(start, "claude-next-7-8"), (1, true));
    assert_eq!(
        worker(start + 60.0, "mystery"),
        (1, false),
        "five-minute floor"
    );
    for attempt in 1..=3 {
        let now = start + 400.0 * attempt as f64;
        assert_eq!(worker(now, "mystery"), (1 + attempt, false));
    }
    assert_eq!(
        worker(start + 2_000.0, "mystery"),
        (4, false),
        "three misses stop the name for later workers too"
    );
}

/// One shared cache directory used by two independent stores (the main app and a scan worker).
struct GateHttp {
    requests: Arc<std::sync::atomic::AtomicUsize>,
    entered: Arc<AtomicBool>,
    release: Arc<(Mutex<bool>, Condvar)>,
}

impl HttpClient for GateHttp {
    fn send(&self, _request: &Request, _cancel: &CancelToken) -> Result<Response, HttpError> {
        let index = self.requests.fetch_add(1, Ordering::SeqCst);
        if index == 0 {
            self.entered.store(true, Ordering::SeqCst);
            let (lock, condvar) = &*self.release;
            let mut released = lock.lock().unwrap();
            while !*released {
                released = condvar.wait(released).unwrap();
            }
        }
        Ok(Response {
            status: 200,
            headers: vec![("etag".to_string(), "\"v1\"".to_string())],
            body: br#"{"test-model":{"input_cost_per_token":0.000001,"output_cost_per_token":0.000002}}"#
                .to_vec(),
        })
    }
}

#[test]
fn second_store_over_shared_cache_reloads_state_instead_of_duplicating_fetch() {
    let dir = TempDir::new().unwrap();
    let requests = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let entered = Arc::new(AtomicBool::new(false));
    let release = Arc::new((Mutex::new(false), Condvar::new()));
    let make_store = || {
        PricingStore::new(StoreConfig {
            http: Arc::new(GateHttp {
                requests: Arc::clone(&requests),
                entered: Arc::clone(&entered),
                release: Arc::clone(&release),
            }),
            cache_dir: Some(dir.path().to_path_buf()),
            now: Arc::new(crate::context::now_timestamp),
            source_urls: HashMap::from([(
                SourceId::Litellm,
                "https://litellm.test/prices".to_string(),
            )]),
            bundled: Arc::new(|_| None),
        })
    };

    let first = make_store();
    let _ = first.current(false);
    wait_for(&entered);

    let second = make_store();
    let joining = {
        let second = Arc::clone(&second);
        std::thread::spawn(move || {
            second.refresh_now();
        })
    };
    // While the first store holds the single fetch, the second store must be waiting on the shared
    // lock rather than issuing a duplicate request.
    std::thread::sleep(Duration::from_millis(150));

    {
        let (lock, condvar) = &*release;
        *lock.lock().unwrap() = true;
        condvar.notify_all();
    }
    joining.join().unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    while first.status()["refreshRunning"].as_bool().unwrap_or(false) {
        assert!(Instant::now() < deadline, "first refresh did not finish");
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(
        requests.load(Ordering::SeqCst),
        1,
        "second store must re-read state and skip duplicate pricing feeds"
    );
}

#[test]
fn concurrent_discovery_rechecks_shared_state_under_refresh_lock() {
    let dir = TempDir::new().unwrap();
    let fetches = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let make_store = || {
        PricingStore::new(StoreConfig {
            http: Arc::new(CountingHttp(Arc::clone(&fetches))),
            cache_dir: Some(dir.path().to_path_buf()),
            now: Arc::new(crate::context::now_timestamp),
            source_urls: HashMap::from([(
                SourceId::OpenRouter,
                "https://openrouter.test/models".to_string(),
            )]),
            bundled: Arc::new(|_| None),
        })
    };
    let first = make_store();
    let second = make_store();
    // Both stores loaded the same stale disk state, before either attempts discovery.
    let _ = first.status();
    let _ = second.status();
    let file = first.acquire_refresh_lock(None).unwrap();
    for store in [&first, &second] {
        store.report_unknown_models(["mystery"]);
        store.schedule_discovery_if_queued(false);
    }
    assert_eq!(first.status()["discoveryRunning"], true);
    assert_eq!(second.status()["discoveryRunning"], true);
    assert_eq!(
        fetches.load(Ordering::SeqCst),
        0,
        "discovery must honor the shared lock"
    );
    drop(file);
    let deadline = Instant::now() + Duration::from_secs(5);
    first.join_pricing_activity(Some(deadline));
    second.join_pricing_activity(Some(deadline));
    assert_eq!(first.status()["discoveryRunning"], false);
    assert_eq!(second.status()["discoveryRunning"], false);
    assert_eq!(
        fetches.load(Ordering::SeqCst),
        1,
        "stale workers must not duplicate discovery"
    );
    let misses: serde_json::Value =
        serde_json::from_slice(&std::fs::read(dir.path().join("discovery_misses.json")).unwrap())
            .unwrap();
    assert_eq!(misses["mystery"], 1);
}

struct DeadlineHttp {
    saw_cancellation: Arc<AtomicBool>,
}

impl HttpClient for DeadlineHttp {
    fn send(&self, request: &Request, cancel: &CancelToken) -> Result<Response, HttpError> {
        assert!(request.timeout <= Duration::from_millis(150));
        let fallback = Instant::now() + Duration::from_secs(1);
        while !cancel.is_cancelled() && Instant::now() < fallback {
            std::thread::sleep(Duration::from_millis(2));
        }
        self.saw_cancellation
            .store(cancel.is_cancelled(), Ordering::SeqCst);
        Err(HttpError::Cancelled)
    }
}

#[test]
fn discovery_deadline_bounds_lock_wait_and_inflight_request() {
    let dir = TempDir::new().unwrap();
    let cancelled = Arc::new(AtomicBool::new(false));
    let store = PricingStore::new(StoreConfig {
        http: Arc::new(DeadlineHttp {
            saw_cancellation: Arc::clone(&cancelled),
        }),
        cache_dir: Some(dir.path().to_path_buf()),
        now: Arc::new(crate::context::now_timestamp),
        source_urls: HashMap::from([(
            SourceId::OpenRouter,
            "https://openrouter.test/models".to_string(),
        )]),
        bundled: Arc::new(|_| None),
    });
    let file = store.acquire_refresh_lock(None).unwrap();
    store.report_unknown_models(["mystery"]);
    let start = Instant::now();
    store.run_discovery_now_deadline(false, Some(start + Duration::from_millis(150)));
    assert!(start.elapsed() < Duration::from_millis(750));
    assert!(!cancelled.load(Ordering::SeqCst));
    assert_eq!(store.status()["discoveryRunning"], false);
    drop(file);
    // The expired lock wait must not reserve the discovery floor or consume the pending name.
    let start = Instant::now();
    store.run_discovery_now_deadline(false, Some(start + Duration::from_millis(150)));
    assert!(start.elapsed() < Duration::from_millis(750));
    assert!(cancelled.load(Ordering::SeqCst));
    assert_eq!(store.status()["discoveryRunning"], false);
    assert!(
        !dir.path().join("discovery_misses.json").exists(),
        "an interrupted request must not burn an unknown model miss"
    );
}

#[test]
fn discovery_preserves_newer_unrelated_source_state() {
    let dir = TempDir::new().unwrap();
    let fetches = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let discovery = PricingStore::new(StoreConfig {
        http: Arc::new(CountingHttp(Arc::clone(&fetches))),
        cache_dir: Some(dir.path().to_path_buf()),
        now: Arc::new(crate::context::now_timestamp),
        source_urls: HashMap::from([(
            SourceId::OpenRouter,
            "https://openrouter.test/models".to_string(),
        )]),
        bundled: Arc::new(|_| None),
    });
    // Cache state is loaded before a different worker updates LiteLLM.
    let _ = discovery.status();
    let (refresh, _, release) = latch_store(&dir);
    *release.0.lock().unwrap() = true;
    refresh.refresh_now();
    let fetched = refresh.status()["sources"]["litellm"]["fetchedAt"].clone();
    assert!(fetched.is_number());
    discovery.report_unknown_models(["mystery"]);
    discovery.run_discovery_now(false);
    assert_eq!(fetches.load(Ordering::SeqCst), 1);
    let (reader, _, _) = latch_store(&dir);
    assert_eq!(reader.status()["sources"]["litellm"]["fetchedAt"], fetched);
    assert!(reader.status()["sources"]["openrouter"]["fetchedAt"].is_number());
}

struct RetryBudgetHttp {
    calls: Arc<std::sync::atomic::AtomicUsize>,
    early_transport_timeout: bool,
}

impl HttpClient for RetryBudgetHttp {
    fn send(&self, request: &Request, cancel: &CancelToken) -> Result<Response, HttpError> {
        if self.calls.load(Ordering::SeqCst) == 0 {
            self.calls.fetch_add(1, Ordering::SeqCst);
            assert!(request.timeout <= Duration::from_millis(150));
            if self.early_transport_timeout {
                // The HTTP client's truncated timeout can fire just before the caller deadline.
                std::thread::sleep(request.timeout.saturating_sub(Duration::from_millis(5)));
                return Err(HttpError::Transport("The request timed out.".to_string()));
            }
            let fallback = Instant::now() + Duration::from_secs(1);
            while !cancel.is_cancelled() && Instant::now() < fallback {
                std::thread::sleep(Duration::from_millis(2));
            }
            assert!(cancel.is_cancelled());
            return Err(HttpError::Cancelled);
        }
        CountingHttp(Arc::clone(&self.calls)).send(request, cancel)
    }
}

#[test]
fn aborted_hourly_openrouter_refresh_does_not_consume_miss_or_source_backoff() {
    for early_transport_timeout in [false, true] {
        let dir = TempDir::new().unwrap();
        let calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let store = PricingStore::new(StoreConfig {
            http: Arc::new(RetryBudgetHttp {
                calls: Arc::clone(&calls),
                early_transport_timeout,
            }),
            cache_dir: Some(dir.path().to_path_buf()),
            now: Arc::new(crate::context::now_timestamp),
            source_urls: HashMap::from([(
                SourceId::OpenRouter,
                "https://openrouter.test/models".to_string(),
            )]),
            bundled: Arc::new(|_| None),
        });
        // Put the unresolved name in the local pending queue without fetching.
        let file = store.acquire_refresh_lock(None).unwrap();
        store.report_unknown_models(["mystery"]);
        store.run_discovery_now_deadline(false, Some(Instant::now() + Duration::from_millis(30)));
        drop(file);
        assert_eq!(calls.load(Ordering::SeqCst), 0);

        store.refresh_now_deadline(Some(Instant::now() + Duration::from_millis(150)));
        assert_eq!(calls.load(Ordering::SeqCst), 1);
        assert!(store.status()["sources"]["openrouter"]["failedAt"].is_null());
        assert!(store.status()["sources"]["openrouter"]["fetchedAt"].is_null());
        assert!(!dir.path().join("discovery_misses.json").exists());

        // A follow-up genuine discovery can retry immediately, rather than being blocked by
        // either the failed-source cool-off or a falsely reserved discovery floor.
        store.run_discovery_now(false);
        assert_eq!(calls.load(Ordering::SeqCst), 2);
        assert!(store.status()["sources"]["openrouter"]["fetchedAt"].is_number());
        let misses: serde_json::Value = serde_json::from_slice(
            &std::fs::read(dir.path().join("discovery_misses.json")).unwrap(),
        )
        .unwrap();
        assert_eq!(
            misses["mystery"], 1,
            "only the completed retry burns one miss"
        );
    }
}

struct UpstreamFailureHttp(&'static str);

impl HttpClient for UpstreamFailureHttp {
    fn send(&self, _request: &Request, _cancel: &CancelToken) -> Result<Response, HttpError> {
        Err(HttpError::Transport(self.0.to_string()))
    }
}

#[test]
fn genuine_upstream_failure_retains_source_backoff_without_false_model_miss() {
    for error in ["Could not connect to the server.", "The request timed out."] {
        let dir = TempDir::new().unwrap();
        let store = PricingStore::new(StoreConfig {
            http: Arc::new(UpstreamFailureHttp(error)),
            cache_dir: Some(dir.path().to_path_buf()),
            now: Arc::new(crate::context::now_timestamp),
            source_urls: HashMap::from([(
                SourceId::OpenRouter,
                "https://openrouter.test/models".to_string(),
            )]),
            bundled: Arc::new(|_| None),
        });
        store.report_unknown_models(["mystery"]);
        store.run_discovery_now_deadline(false, Some(Instant::now() + Duration::from_secs(2)));
        assert!(store.status()["sources"]["openrouter"]["failedAt"].is_number());
        assert!(!dir.path().join("discovery_misses.json").exists());
    }
}
