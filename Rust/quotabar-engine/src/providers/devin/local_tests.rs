use super::native_pricing::DevinNativePricing;
use super::sessions::{DevinSessionEntry, DevinSessionUsageReader, FoldKind};
use super::transcripts::{aggregate, parse_bytes, DevinTranscriptUsageScanner};
use crate::context::CancelToken;
use crate::pricing::{ModelPricing, ModelRates, PricingCatalog, PricingSupplement, TokenBreakdown};
use crate::time;
use rusqlite::{params, Connection};
use serde_json::{json, Value};
use std::path::Path;
use std::sync::Arc;

fn create_sessions_db(path: &Path, rows: &[(&str, &str, Value)]) {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).unwrap();
    }
    let conn = Connection::open(path).unwrap();
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS message_nodes (
            row_id INTEGER PRIMARY KEY AUTOINCREMENT,
            session_id TEXT NOT NULL,
            created_at INTEGER NOT NULL,
            chat_message TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_message_nodes_session ON message_nodes(session_id);",
    )
    .unwrap();
    append_rows(&conn, rows);
}

fn append_rows(conn: &Connection, rows: &[(&str, &str, Value)]) {
    for (sess, _role_hint, msg) in rows {
        let text = serde_json::to_string(msg).unwrap();
        conn.execute(
            "INSERT INTO message_nodes (session_id, created_at, chat_message) VALUES (?1, ?2, ?3)",
            params![sess, 1_781_000_000i64, text],
        )
        .unwrap();
    }
}

fn assistant_msg(req: Option<&str>, ts: &str, model: &str, metrics: Value) -> Value {
    let mut meta = serde_json::Map::new();
    if let Some(r) = req {
        meta.insert("request_id".into(), json!(r));
    }
    meta.insert("created_at".into(), json!(ts));
    meta.insert("generation_model".into(), json!(model));
    meta.insert("metrics".into(), metrics);
    json!({ "role": "assistant", "metadata": Value::Object(meta) })
}

#[test]
fn session_reader_verified_incremental_delete_update_and_damage() {
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("cli/sessions.db");
    let cache = dir.path().join("cache");
    let ts = "2026-06-10T10:00:00.000Z";
    create_sessions_db(
        &db,
        &[
            (
                "s1",
                "a",
                assistant_msg(
                    Some("req-a"),
                    ts,
                    "swe-2-max",
                    json!({"input_tokens": 10, "output_tokens": 1}),
                ),
            ),
            (
                "s1",
                "a",
                assistant_msg(
                    Some("req-b"),
                    ts,
                    "swe-2-max",
                    json!({"input_tokens": 20, "output_tokens": 2}),
                ),
            ),
        ],
    );

    let mut r1 = DevinSessionUsageReader::new(Some(cache.clone()));
    let entries = r1.entries(&db).unwrap();
    assert_eq!(r1.last_fold_kind, Some(FoldKind::Full));
    let unchanged = r1.entries(&db).unwrap();
    assert!(std::sync::Arc::ptr_eq(&entries, &unchanged));
    assert_eq!(
        entries.iter().map(|e| e.tokens.total_tokens()).sum::<i64>(),
        33
    );

    // Warm reader verifies from disk without refolding
    let mut r2 = DevinSessionUsageReader::new(Some(cache.clone()));
    let served = r2.entries(&db).unwrap();
    assert!(r2.adopted_disk_record);
    assert_eq!(r2.last_fold_kind, Some(FoldKind::Verified));
    assert_eq!(served, entries);

    // Append newer copy of req-a + req-c
    {
        let conn = Connection::open(&db).unwrap();
        append_rows(
            &conn,
            &[
                (
                    "s1",
                    "a",
                    assistant_msg(
                        Some("req-a"),
                        ts,
                        "swe-2-max",
                        json!({"input_tokens": 99, "output_tokens": 9}),
                    ),
                ),
                (
                    "s1",
                    "a",
                    assistant_msg(Some("req-c"), ts, "swe-2-max", json!({"output_tokens": 5})),
                ),
            ],
        );
    }
    let mut r3 = DevinSessionUsageReader::new(Some(cache.clone()));
    let e3 = r3.entries(&db).unwrap();
    assert_eq!(r3.last_fold_kind, Some(FoldKind::Incremental));
    assert_eq!(e3.iter().map(|e| e.tokens.total_tokens()).sum::<i64>(), 135);

    // In-place update moving request_id forces Full fold and promotes runner-up
    {
        let conn = Connection::open(&db).unwrap();
        let moved = serde_json::to_string(&assistant_msg(
            Some("req-moved"),
            ts,
            "swe-2-max",
            json!({"input_tokens": 99, "output_tokens": 9}),
        ))
        .unwrap();
        conn.execute(
            "UPDATE message_nodes SET chat_message = ?1 WHERE row_id = 3",
            params![moved],
        )
        .unwrap();
    }
    let mut r4 = DevinSessionUsageReader::new(Some(cache.clone()));
    let e4 = r4.entries(&db).unwrap();
    assert_eq!(r4.last_fold_kind, Some(FoldKind::Full));
    assert_eq!(e4.iter().map(|e| e.tokens.total_tokens()).sum::<i64>(), 146);

    // Damaged appended row fails whole read
    {
        let conn = Connection::open(&db).unwrap();
        append_rows(
            &conn,
            &[(
                "s1",
                "a",
                assistant_msg(
                    Some("req-bad"),
                    ts,
                    "swe-2-max",
                    json!({"input_tokens": "bad"}),
                ),
            )],
        );
    }
    let mut r5 = DevinSessionUsageReader::new(Some(cache));
    assert!(r5.entries(&db).is_err());
}

#[test]
fn transcript_parser_and_neon_routing_and_db_precedence() {
    let ts = "2026-06-10T10:00:00.000Z";
    let t_json = serde_json::to_vec(&json!({
        "schema_version": "ATIF-v1.7",
        "agent": { "model_name": "SWE-2 Max" },
        "steps": [
            { "source": "user", "timestamp": ts },
            { "source": "agent", "timestamp": ts, "model_name": "swe-2-max", "metrics": { "prompt_tokens": 15836, "completion_tokens": 1813, "cached_tokens": 11776 } }
        ],
        "final_metrics": { "total_prompt_tokens": 99999 }
    })).unwrap();
    let parsed = parse_bytes(&t_json).unwrap();
    assert_eq!(parsed.len(), 1);
    assert_eq!(parsed[0].tokens.input, 4060);
    assert_eq!(parsed[0].tokens.cache_read, 11776);
    assert_eq!(parsed[0].tokens.output, 1813);

    // cached > prompt damages whole file
    let bad = serde_json::to_vec(&json!({ "steps": [{ "timestamp": ts, "metrics": { "prompt_tokens": 100, "cached_tokens": 200 } }] })).unwrap();
    assert!(parse_bytes(&bad).is_none());

    // Foreign JSON fails closed
    assert!(parse_bytes(br#"{"theme":"dark"}"#).is_none());

    // gemini-4-neon-xhigh uses exact OpenRouter route google/gemini-4-neon
    let mut openrouter_entries = std::collections::HashMap::new();
    openrouter_entries.insert(
        "google/gemini-4-neon".to_string(),
        ModelRates::new(3.0, 15.0, 3.0, 0.15),
    );
    let pricing = ModelPricing::new(
        PricingSupplement::default(),
        PricingCatalog::default(),
        PricingCatalog::default(),
        PricingCatalog::from_entries(openrouter_entries),
        None,
    );
    let now = time::parse_iso8601("2026-11-21T12:00:00Z").unwrap();
    let neon = DevinSessionEntry {
        request_id: None,
        timestamp: now,
        model: "gemini-4-neon-xhigh".into(),
        tokens: TokenBreakdown {
            input: 1_000_000,
            cache_read: 1_000_000,
            output: 1_000_000,
            ..Default::default()
        },
    };
    let scan = aggregate(&[neon], 0.0, &pricing);
    let day = &scan.series.daily[0];
    assert!((scan.api_estimate_by_day.unwrap()[&day.date] - 18.15).abs() < 1e-6);
    assert_eq!(day.total_tokens, 3_000_000);
    assert!(day.reported_cost.is_none());

    // Database beats transcripts export without adding them together
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("sessions.db");
    let tr = dir.path().join("transcripts");
    std::fs::create_dir_all(&tr).unwrap();
    std::fs::write(tr.join("exported.json"), &t_json).unwrap();
    create_sessions_db(
        &db,
        &[(
            "s1",
            "a",
            assistant_msg(
                Some("r1"),
                ts,
                "swe-2-max",
                json!({"input_tokens": 10, "output_tokens": 5}),
            ),
        )],
    );
    let scanner = DevinTranscriptUsageScanner::new(tr, Some(db), Some(dir.path().join("c")));
    let now_june = time::parse_iso8601("2026-06-18T12:00:00Z").unwrap();
    let res = scanner
        .scan(
            30,
            now_june,
            &|| Arc::new(ModelPricing::default()),
            &CancelToken::new(),
        )
        .unwrap();
    assert_eq!(res.series.daily[0].total_tokens, 15);
}

#[test]
fn unchanged_transcripts_reuse_shared_cached_rows_across_scans() {
    let dir = tempfile::tempdir().unwrap();
    let tr = dir.path().join("transcripts");
    std::fs::create_dir_all(&tr).unwrap();
    let transcript = tr.join("session.json");
    std::fs::write(
        &transcript,
        serde_json::to_vec(&json!({
            "schema_version": "ATIF-v1.7",
            "agent": { "model_name": "swe-2-max" },
            "steps": [{
                "source": "agent",
                "timestamp": "2026-06-10T10:00:00.000Z",
                "metrics": { "prompt_tokens": 10, "completion_tokens": 5, "cached_tokens": 0 }
            }]
        }))
        .unwrap(),
    )
    .unwrap();
    let missing_db = dir.path().join("missing.db");
    let scanner = DevinTranscriptUsageScanner::new(tr, Some(missing_db), None);
    let now = time::parse_iso8601("2026-06-18T12:00:00Z").unwrap();
    let cancel = CancelToken::new();
    let pricing = || Arc::new(ModelPricing::default());

    assert!(scanner.scan(30, now, &pricing, &cancel).is_some());
    let first = scanner
        .cached_rows_shared_for_test(&transcript)
        .expect("first scan populates the transcript cache");
    assert!(scanner.scan(30, now, &pricing, &cancel).is_some());
    let second = scanner
        .cached_rows_shared_for_test(&transcript)
        .expect("second scan keeps the transcript cache");
    assert!(
        Arc::ptr_eq(&first, &second),
        "unchanged transcript rows must be shared rather than deep-copied"
    );
}

fn metered_tokens() -> TokenBreakdown {
    TokenBreakdown {
        input: 1_000_000,
        cache_read: 1_000_000,
        output: 1_000_000,
        ..Default::default()
    }
}

fn day_of(iso: &str) -> String {
    crate::accounting::day_key(time::parse_iso8601(iso).unwrap())
}

#[test]
fn dated_swe_estimates_group_efforts_and_price_each_day_at_its_own_rates() {
    // Swift `DevinNativePricingTests`: effort spellings fold to one canonical row, and the same
    // model costs a different amount after its published rate change.
    let tokens = metered_tokens();
    let paid = time::parse_iso8601("2026-12-09T20:00:00Z").unwrap();
    let later = time::parse_iso8601("2027-02-01T20:00:00Z").unwrap();
    let before_rates = time::parse_iso8601("2026-11-08T20:00:00Z").unwrap();
    let entries = vec![
        DevinSessionEntry {
            request_id: None,
            timestamp: paid,
            model: "swe-2-1-xhigh".into(),
            tokens,
        },
        DevinSessionEntry {
            request_id: None,
            timestamp: paid,
            model: "SWE-2.1 (Max)".into(),
            tokens,
        },
        DevinSessionEntry {
            request_id: None,
            timestamp: paid,
            model: "swe-2.1-ultrafast-high".into(),
            tokens,
        },
        DevinSessionEntry {
            request_id: None,
            timestamp: later,
            model: "swe-2-1-high".into(),
            tokens,
        },
        DevinSessionEntry {
            request_id: None,
            timestamp: before_rates,
            model: "swe-2-max".into(),
            tokens,
        },
    ];

    // Empty shared catalogue: the native card must price these on its own.
    let scan = aggregate(&entries, 0.0, &ModelPricing::default());
    let paid_day = day_of("2026-12-09T20:00:00Z");
    let later_day = day_of("2027-02-01T20:00:00Z");
    let early_day = day_of("2026-11-08T20:00:00Z");
    let paid_row = scan
        .series
        .daily
        .iter()
        .find(|d| d.date == paid_day)
        .unwrap();
    assert_eq!(paid_row.total_tokens, 9_000_000);
    assert!((paid_row.cost_usd.unwrap() - 36.60).abs() < 1e-6);
    let later_row = scan
        .series
        .daily
        .iter()
        .find(|d| d.date == later_day)
        .unwrap();
    assert!((later_row.cost_usd.unwrap() - 12.20).abs() < 1e-6);
    let early_row = scan
        .series
        .daily
        .iter()
        .find(|d| d.date == early_day)
        .unwrap();
    assert_eq!(early_row.total_tokens, 3_000_000);
    assert_eq!(
        early_row.cost_usd, None,
        "calls before published rates stay unpriced"
    );

    let paid_models = &scan
        .model_usage
        .as_ref()
        .unwrap()
        .daily
        .iter()
        .find(|d| d.date == paid_day)
        .unwrap()
        .models;
    assert_eq!(paid_models.len(), 2);
    let swe21 = paid_models.iter().find(|m| m.model == "swe-2.1").unwrap();
    assert_eq!(swe21.total_tokens, 6_000_000);
    let ultrafast = paid_models
        .iter()
        .find(|m| m.model == "swe-2.1-ultrafast")
        .unwrap();
    assert_eq!(ultrafast.total_tokens, 3_000_000);
    assert!((ultrafast.cost_usd.unwrap() - 30.50).abs() < 1e-6);

    assert!(scan
        .api_estimate_incomplete_days
        .as_ref()
        .unwrap()
        .contains(&early_day));
    assert!(!scan
        .api_estimate_by_day
        .as_ref()
        .unwrap()
        .contains_key(&early_day));
}

#[test]
fn session_database_entries_use_dated_native_rates() {
    // The DB reader and the transcript export share this fold, so both get the dated card.
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("sessions.db");
    let metrics = json!({"input_tokens": 1_000_000, "cache_read_tokens": 1_000_000, "output_tokens": 1_000_000});
    create_sessions_db(
        &db,
        &[
            (
                "s1",
                "a",
                assistant_msg(
                    Some("r1"),
                    "2026-12-01T07:59:59Z",
                    "swe-2-high",
                    metrics.clone(),
                ),
            ),
            (
                "s1",
                "a",
                assistant_msg(Some("r2"), "2026-12-01T08:00:00Z", "swe-2-high", metrics),
            ),
        ],
    );
    let scanner = DevinTranscriptUsageScanner::new(
        dir.path().join("missing-transcripts"),
        Some(db),
        Some(dir.path().join("cache")),
    );
    let now = time::parse_iso8601("2026-12-02T12:00:00Z").unwrap();
    let scan = scanner
        .scan(
            365,
            now,
            &|| Arc::new(ModelPricing::default()),
            &CancelToken::new(),
        )
        .unwrap();

    let total_tokens: i64 = scan.series.daily.iter().map(|d| d.total_tokens).sum();
    let total_cost: f64 = scan.series.daily.iter().filter_map(|d| d.cost_usd).sum();
    assert_eq!(total_tokens, 6_000_000);
    assert!(
        (total_cost - 6.10).abs() < 1e-6,
        "both calls price at the promo card: free windows estimate at the adjacent rates"
    );
    assert!(scan.unknown_models_by_day.is_empty());
    assert!(scan.estimated_cost_days.is_some());
}

#[test]
fn unknown_models_still_fold_through_the_shared_catalogue() {
    let tokens = metered_tokens();
    let timestamp = time::parse_iso8601("2026-12-09T20:00:00Z").unwrap();
    assert_eq!(DevinNativePricing::from_model("gpt-5"), None);

    let mut catalog = std::collections::HashMap::new();
    catalog.insert("gpt-5".to_string(), ModelRates::new(1.0, 4.0, 1.0, 0.1));
    let pricing = ModelPricing::new(
        PricingSupplement::default(),
        PricingCatalog::from_entries(catalog),
        PricingCatalog::default(),
        PricingCatalog::default(),
        None,
    );
    let entries = [
        DevinSessionEntry {
            request_id: None,
            timestamp,
            model: "gpt-5".into(),
            tokens,
        },
        DevinSessionEntry {
            request_id: None,
            timestamp,
            model: "totally-unlisted-model".into(),
            tokens,
        },
    ];
    let scan = aggregate(&entries, 0.0, &pricing);
    let day = day_of("2026-12-09T20:00:00Z");
    // 1M in + 1M cache-read + 1M out at 1/0.1/4 per million = 5.10, plus 0 for the unpriced row.
    assert!((scan.api_estimate_by_day.as_ref().unwrap()[&day] - 5.10).abs() < 1e-6);
    assert!(scan
        .model_usage
        .as_ref()
        .unwrap()
        .daily
        .iter()
        .find(|d| d.date == day)
        .unwrap()
        .models
        .iter()
        .any(|m| m.model == "totally-unlisted-model" && m.cost_usd.is_none()));
}

fn scan_tokens(scan: &crate::accounting::LogUsageScan) -> i64 {
    scan.series.daily.iter().map(|d| d.total_tokens).sum()
}

#[test]
fn unchanged_db_scan_reuses_priced_aggregate_until_source_pricing_or_window_changes() {
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("sessions.db");
    let ts = "2026-06-10T10:00:00.000Z";
    create_sessions_db(
        &db,
        &[(
            "s1",
            "a",
            assistant_msg(
                Some("req-a"),
                ts,
                "gpt-5",
                json!({"input_tokens": 1000, "output_tokens": 500}),
            ),
        )],
    );
    let scanner = DevinTranscriptUsageScanner::new(
        dir.path().join("missing-transcripts"),
        Some(db.clone()),
        Some(dir.path().join("cache")),
    );
    let now = time::parse_iso8601("2026-06-18T12:00:00Z").unwrap();
    let cancel = CancelToken::new();
    let unpriced = Arc::new(ModelPricing::default());
    let unpriced_provider = || Arc::clone(&unpriced);

    let first = scanner.scan(30, now, &unpriced_provider, &cancel).unwrap();
    assert_eq!(scan_tokens(&first), 1500);
    assert!(first.series.daily[0].cost_usd.is_none());
    let second = scanner.scan(30, now, &unpriced_provider, &cancel).unwrap();
    assert_eq!(second, first);
    assert_eq!(scanner.aggregate_cache_hits_for_test(), 1);

    // A new metered row changes the source and forces one repriced fold.
    {
        let conn = Connection::open(&db).unwrap();
        append_rows(
            &conn,
            &[(
                "s1",
                "a",
                assistant_msg(Some("req-b"), ts, "gpt-5", json!({"output_tokens": 500})),
            )],
        );
    }
    let appended = scanner.scan(30, now, &unpriced_provider, &cancel).unwrap();
    assert_eq!(scan_tokens(&appended), 2000);
    assert_eq!(scanner.aggregate_cache_hits_for_test(), 1);
    assert!(scanner.scan(30, now, &unpriced_provider, &cancel).is_some());
    assert_eq!(scanner.aggregate_cache_hits_for_test(), 2);

    // A pricing snapshot change also forces a fold, now with priced rows.
    let mut catalog = std::collections::HashMap::new();
    catalog.insert("gpt-5".to_string(), ModelRates::new(1.0, 4.0, 1.0, 0.1));
    let priced = Arc::new(ModelPricing::new(
        PricingSupplement::default(),
        PricingCatalog::from_entries(catalog),
        PricingCatalog::default(),
        PricingCatalog::default(),
        None,
    ));
    let priced_provider = || Arc::clone(&priced);
    let repriced = scanner.scan(30, now, &priced_provider, &cancel).unwrap();
    assert_eq!(scan_tokens(&repriced), 2000);
    assert!((repriced.series.daily[0].cost_usd.unwrap() - 0.005).abs() < 1e-9);
    assert_eq!(scanner.aggregate_cache_hits_for_test(), 2);
    assert!(scanner.scan(30, now, &priced_provider, &cancel).is_some());
    assert_eq!(scanner.aggregate_cache_hits_for_test(), 3);

    // A narrower window never serves the wider cached fold, and vice versa.
    let narrow = scanner.scan(1, now, &priced_provider, &cancel).unwrap();
    assert_eq!(scan_tokens(&narrow), 0);
    assert_eq!(scanner.aggregate_cache_hits_for_test(), 3);
    let wide = scanner.scan(30, now, &priced_provider, &cancel).unwrap();
    assert_eq!(scan_tokens(&wide), 2000);
    assert_eq!(scanner.aggregate_cache_hits_for_test(), 3);
}

#[test]
fn unchanged_transcripts_reuse_priced_aggregate_until_a_file_changes() {
    let dir = tempfile::tempdir().unwrap();
    let tr = dir.path().join("transcripts");
    std::fs::create_dir_all(&tr).unwrap();
    let transcript = tr.join("session.json");
    let write_transcript = |prompt: i64| {
        std::fs::write(
            &transcript,
            serde_json::to_vec(&json!({
                "schema_version": "ATIF-v1.7",
                "agent": { "model_name": "swe-2-max" },
                "steps": [{
                    "source": "agent",
                    "timestamp": "2026-06-10T10:00:00.000Z",
                    "metrics": { "prompt_tokens": prompt, "completion_tokens": 5, "cached_tokens": 0 }
                }]
            }))
            .unwrap(),
        )
        .unwrap();
    };
    write_transcript(10);
    let scanner = DevinTranscriptUsageScanner::new(tr, Some(dir.path().join("missing.db")), None);
    let now = time::parse_iso8601("2026-06-18T12:00:00Z").unwrap();
    let cancel = CancelToken::new();
    let pricing = Arc::new(ModelPricing::default());
    let provider = || Arc::clone(&pricing);

    let first = scanner.scan(30, now, &provider, &cancel).unwrap();
    assert_eq!(scan_tokens(&first), 15);
    assert_eq!(
        scan_tokens(&scanner.scan(30, now, &provider, &cancel).unwrap()),
        15
    );
    assert_eq!(scanner.aggregate_cache_hits_for_test(), 1);

    write_transcript(100);
    let changed = scanner.scan(30, now, &provider, &cancel).unwrap();
    assert_eq!(scan_tokens(&changed), 105);
    assert_eq!(scanner.aggregate_cache_hits_for_test(), 1);
    assert_eq!(
        scan_tokens(&scanner.scan(30, now, &provider, &cancel).unwrap()),
        105
    );
    assert_eq!(scanner.aggregate_cache_hits_for_test(), 2);
}

#[test]
fn incremental_band_update_and_winner_delete_are_reflected() {
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("sessions.db");
    let cache = dir.path().join("cache");
    let ts = "2026-06-10T10:00:00.000Z";
    create_sessions_db(
        &db,
        &[
            (
                "s1",
                "a",
                assistant_msg(
                    Some("req-a"),
                    ts,
                    "swe-2-max",
                    json!({"input_tokens": 10, "output_tokens": 1}),
                ),
            ),
            (
                "s1",
                "a",
                assistant_msg(Some("req-x"), ts, "swe-2-max", json!({"input_tokens": 100})),
            ),
            (
                "s1",
                "a",
                assistant_msg(
                    Some("req-x"),
                    ts,
                    "swe-2-max",
                    json!({"input_tokens": 7, "output_tokens": 3}),
                ),
            ),
        ],
    );
    let total = |entries: &[DevinSessionEntry]| {
        entries.iter().map(|e| e.tokens.total_tokens()).sum::<i64>()
    };

    let mut r1 = DevinSessionUsageReader::new(Some(cache.clone()));
    // req-a contributes 11 and the newest req-x contributes 10. The older copy is superseded.
    assert_eq!(total(&r1.entries(&db).unwrap()), 21);
    assert_eq!(r1.last_fold_kind, Some(FoldKind::Full));

    // In-place update of the current req-x winner inside the re-verification band: the
    // incremental fold must pick up the new metrics without a full rescan.
    {
        let conn = Connection::open(&db).unwrap();
        let updated = serde_json::to_string(&assistant_msg(
            Some("req-x"),
            ts,
            "swe-2-max",
            json!({"input_tokens": 70}),
        ))
        .unwrap();
        conn.execute(
            "UPDATE message_nodes SET chat_message = ?1 WHERE row_id = 3",
            params![updated],
        )
        .unwrap();
    }
    let mut r2 = DevinSessionUsageReader::new(Some(cache.clone()));
    assert_eq!(total(&r2.entries(&db).unwrap()), 81);
    assert_eq!(r2.last_fold_kind, Some(FoldKind::Incremental));

    // The updated winners were persisted: a cold reader adopts them as Verified.
    let mut r3 = DevinSessionUsageReader::new(Some(cache.clone()));
    assert_eq!(total(&r3.entries(&db).unwrap()), 81);
    assert!(r3.adopted_disk_record);
    assert_eq!(r3.last_fold_kind, Some(FoldKind::Verified));

    // Deleting the winning copy promotes the older req-x row via a full fold.
    {
        let conn = Connection::open(&db).unwrap();
        conn.execute("DELETE FROM message_nodes WHERE row_id = 3", [])
            .unwrap();
    }
    let mut r4 = DevinSessionUsageReader::new(Some(cache));
    assert_eq!(total(&r4.entries(&db).unwrap()), 111);
    assert_eq!(r4.last_fold_kind, Some(FoldKind::Full));
}
