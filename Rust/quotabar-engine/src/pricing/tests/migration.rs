//! Legacy Windows feed-cache migration: file conversion, state freshness, and ETag revalidation.

use super::super::codecs;
use super::super::migration::migrate_legacy_windows_caches;
use super::super::{ModelPricing, ModelRates, PricingCatalog, PricingStore, SourceId, StoreConfig};
use crate::context::CancelToken;
use crate::http::{HttpClient, HttpError, Request, Response};
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use tempfile::TempDir;

struct RecordingHttp {
    requests: Arc<Mutex<Vec<(String, Vec<(String, String)>)>>>,
    body: Vec<u8>,
}

impl HttpClient for RecordingHttp {
    fn send(&self, request: &Request, _cancel: &CancelToken) -> Result<Response, HttpError> {
        self.requests
            .lock()
            .unwrap()
            .push((request.url.clone(), request.headers.clone()));
        Ok(Response {
            status: 200,
            headers: vec![("ETag".to_string(), "\"fresh\"".to_string())],
            body: self.body.clone(),
        })
    }
}

fn write_legacy_feed(
    cache: &std::path::Path,
    name: &str,
    retrieved_ms: i64,
    body: serde_json::Value,
) {
    let envelope = serde_json::json!({
        "retrieved_ms": retrieved_ms,
        "etag": "\"legacy\"",
        "body": body
    });
    std::fs::write(
        cache.join(format!("windows-{name}-v1.json")),
        serde_json::to_vec(&envelope).unwrap(),
    )
    .unwrap();
}

#[test]
fn migrated_windows_cache_state_drives_freshness_and_etag_revalidation() {
    let dir = TempDir::new().unwrap();
    let cache = dir.path();
    let base = 1_893_456_000.0; // 2030-01-01T00:00:00Z
    let retrieved_ms = (base * 1000.0) as i64;
    write_legacy_feed(
        cache,
        "litellm",
        retrieved_ms,
        serde_json::json!({
            "fixture/legacy-litellm": {
                "input_cost_per_token": 0.000002,
                "output_cost_per_token": 0.000004
            }
        }),
    );
    migrate_legacy_windows_caches(cache);
    assert!(cache.join("litellm.json").exists());
    assert!(cache.join("state.json").exists());

    let make_store = |now: f64, requests: Arc<Mutex<Vec<(String, Vec<(String, String)>)>>>| {
        let store = PricingStore::new(StoreConfig {
            http: Arc::new(RecordingHttp {
                requests: Arc::clone(&requests),
                body: br#"{"fixture/fresh-litellm":{"input_cost_per_token":0.000004,"output_cost_per_token":0.000008}}"#
                    .to_vec(),
            }),
            cache_dir: Some(cache.to_path_buf()),
            now: Arc::new(move || now),
            source_urls: HashMap::from([(
                SourceId::Litellm,
                "https://litellm.test/prices".to_string(),
            )]),
            bundled: Arc::new(|_| None),
        });
        (store, requests)
    };

    // Within the refresh interval the migrated state must skip the fetch and keep the cache.
    let fresh_requests = Arc::new(Mutex::new(Vec::new()));
    let (fresh, _) = make_store(base + 60.0, Arc::clone(&fresh_requests));
    fresh.refresh_now();
    assert!(
        fresh_requests.lock().unwrap().is_empty(),
        "fresh migrated cache must not fetch"
    );
    assert_eq!(
        fresh
            .current(true)
            .resolve("fixture/legacy-litellm")
            .unwrap()
            .input_per_million,
        2.0
    );

    // After the interval the saved ETag must be sent as If-None-Match.
    let stale_requests = Arc::new(Mutex::new(Vec::new()));
    let (stale, _) = make_store(base + 7_200.0, Arc::clone(&stale_requests));
    stale.refresh_now();
    let requests = stale_requests.lock().unwrap();
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0].0, "https://litellm.test/prices");
    assert!(
        requests[0]
            .1
            .iter()
            .any(|(name, value)| name == "If-None-Match" && value == "\"legacy\""),
        "migrated state must preserve the legacy ETag: {:?}",
        requests[0].1
    );
    drop(requests);
    assert_eq!(
        stale
            .current(true)
            .resolve("fixture/fresh-litellm")
            .unwrap()
            .input_per_million,
        4.0
    );
}

#[test]
fn migration_preserves_existing_shared_caches_and_ignores_corrupt_legacy_files() {
    let dir = TempDir::new().unwrap();
    let cache = dir.path();
    let existing = PricingCatalog::from_entries(HashMap::from([(
        "fixture/shared-openrouter".to_string(),
        ModelRates::new(9.0, 18.0, 9.0, 9.0),
    )]));
    let existing_bytes = codecs::compact_data(&existing);
    std::fs::write(cache.join("openrouter.json"), &existing_bytes).unwrap();
    std::fs::write(
        cache.join("windows-openrouter-v1.json"),
        serde_json::to_vec(&serde_json::json!({
            "fixture/legacy-openrouter": {
                "input_per_million": 1.0,
                "output_per_million": 2.0,
                "cache_write_per_million": 1.0,
                "cache_read_per_million": 1.0
            }
        }))
        .unwrap(),
    )
    .unwrap();
    std::fs::write(cache.join("windows-litellm-v1.json"), b"{not json").unwrap();
    std::fs::write(cache.join("windows-supplement-v1.json"), b"").unwrap();

    migrate_legacy_windows_caches(cache);

    assert_eq!(
        std::fs::read(cache.join("openrouter.json")).unwrap(),
        existing_bytes
    );
    assert!(!cache.join("litellm.json").exists());
    assert!(!cache.join("supplement.json").exists());
    assert!(!cache.join("models_dev.json").exists());
    assert!(!cache.join("state.json").exists());
}

#[test]
fn cached_snapshot_reads_migrated_legacy_cache_without_network() {
    let dir = TempDir::new().unwrap();
    let cache = dir.path();
    write_legacy_feed(
        cache,
        "litellm",
        1_893_456_000_000,
        serde_json::json!({
            "fixture/legacy-litellm": {
                "input_cost_per_token": 0.000002,
                "output_cost_per_token": 0.000004
            }
        }),
    );
    migrate_legacy_windows_caches(cache);
    let store = PricingStore::new(StoreConfig {
        cache_dir: Some(cache.to_path_buf()),
        source_urls: HashMap::new(),
        bundled: Arc::new(|_| None),
        ..StoreConfig::default()
    });
    let snapshot = store.cached();
    assert_eq!(
        snapshot
            .resolve("fixture/legacy-litellm")
            .unwrap()
            .input_per_million,
        2.0
    );
    assert_ne!(snapshot.revision(), ModelPricing::from_bundled().revision());
}
