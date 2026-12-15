//! Opt-in measurement of the engine's real batch and local-scan paths.
//!
//! Run with:
//! `cargo test --release --test efficiency_measure -- --ignored --nocapture --test-threads=1`
//!
//! Fixtures are synthetic temp files; provider credentials are absent so no network is used.
//!
//! `measure_claude_scanner_fresh_process` is the exception: it measures one `scan_result` per
//! process against a persistent synthetic Claude log tree, so phases must run in separate
//! invocations. `script/measure_backend_efficiency.sh` drives it (setup -> cold -> warm ->
//! append -> verify); see that script for the `QUOTABAR_CLAUDE_BENCH_*` knobs.

use quotabar_engine::accounting::{DayZone, UsageHistoryWindow};
use quotabar_engine::context::CancelToken;
use quotabar_engine::context::Scope;
use quotabar_engine::engine::Engine;
use quotabar_engine::paths::{self, Paths};
use quotabar_engine::pricing::{ModelPricing, ModelRates, PricingCatalog, PricingSupplement};
use quotabar_engine::providers;
use quotabar_engine::providers::claude::{
    ClaudeIncrementalScanner, ClaudeLineParser, ClaudeLogConfig, ClaudeLogScanner, ClaudeScanResult,
};
use quotabar_engine::providers::opencode::scanner::{self, FoldSources};
use quotabar_engine::scan::ScanStore;
use serde_json::json;
use std::alloc::{GlobalAlloc, Layout, System};
use std::collections::BTreeSet;
use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::Instant;

struct CountingAllocator;

static ALLOCATIONS: AtomicUsize = AtomicUsize::new(0);
static ALLOCATED_BYTES: AtomicUsize = AtomicUsize::new(0);

unsafe impl GlobalAlloc for CountingAllocator {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        ALLOCATIONS.fetch_add(1, Ordering::Relaxed);
        ALLOCATED_BYTES.fetch_add(layout.size(), Ordering::Relaxed);
        System.alloc(layout)
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        System.dealloc(ptr, layout)
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        ALLOCATIONS.fetch_add(1, Ordering::Relaxed);
        ALLOCATED_BYTES.fetch_add(new_size, Ordering::Relaxed);
        System.realloc(ptr, layout, new_size)
    }
}

#[global_allocator]
static ALLOCATOR: CountingAllocator = CountingAllocator;

fn reset_allocations() {
    ALLOCATIONS.store(0, Ordering::SeqCst);
    ALLOCATED_BYTES.store(0, Ordering::SeqCst);
}

fn allocations() -> (usize, usize) {
    (
        ALLOCATIONS.load(Ordering::SeqCst),
        ALLOCATED_BYTES.load(Ordering::SeqCst),
    )
}

struct Sample {
    wall_ms: f64,
    allocations: usize,
    allocated_bytes: usize,
    reply_bytes: usize,
}

fn sample(reply: String, started: Instant) -> Sample {
    let (allocations, allocated_bytes) = allocations();
    Sample {
        wall_ms: started.elapsed().as_secs_f64() * 1000.0,
        allocations,
        allocated_bytes,
        reply_bytes: reply.len(),
    }
}

fn configure_temp_engine(dir: &tempfile::TempDir) {
    paths::configure(Paths {
        home: dir.path().join("home"),
        app_data: dir.path().join("appdata"),
    });
    std::fs::create_dir_all(dir.path().join("home")).unwrap();
    std::fs::create_dir_all(dir.path().join("appdata")).unwrap();
}

fn opencode_row(index: usize) -> String {
    format!(
        r#"{{"role":"assistant","cost":0.001,"tokens":{{"total":150}},"model":{{"id":"gpt-5.5","providerID":"opencode-go"}},"index":{index}}}"#
    )
}

#[test]
#[ignore = "opt-in offline measurement"]
fn measure_opencode_row_reuse_offline() {
    let directory = tempfile::tempdir().unwrap();
    let now = 1_800_000_000.0;
    let rows = 100_000;
    let repeats = 5;
    create_opencode_database(directory.path(), rows, (now * 1000.0) as i64);
    let paths = [directory.path().join("opencode.db")];
    let pricing = Arc::new(ModelPricing::default());
    let sources = FoldSources::default();
    let scan = || {
        scanner::scan(
            &paths,
            30,
            now,
            pricing.clone(),
            &sources,
            &CancelToken::new(),
        )
        .unwrap()
        .unwrap()
    };
    let mut cold = Vec::new();
    let mut warm = Vec::new();
    for _ in 0..repeats {
        scanner::clear_database_cache();
        reset_allocations();
        let started = Instant::now();
        let first = scan();
        cold.push((started.elapsed().as_secs_f64() * 1000.0, allocations().1));
        reset_allocations();
        let started = Instant::now();
        let second = scan();
        warm.push((started.elapsed().as_secs_f64() * 1000.0, allocations().1));
        assert_eq!(first, second);
        assert_eq!(
            second
                .log_scan
                .series
                .daily
                .iter()
                .map(|day| day.total_tokens)
                .sum::<i64>(),
            rows as i64 * 150
        );
    }
    let averages = |samples: &[(f64, usize)]| {
        (
            samples.iter().map(|sample| sample.0).sum::<f64>() / f64::from(repeats),
            samples.iter().map(|sample| sample.1).sum::<usize>() / repeats as usize,
        )
    };
    let (cold_ms, cold_bytes) = averages(&cold);
    let (warm_ms, warm_bytes) = averages(&warm);
    println!(
        "OpenCode {rows} synthetic rows, {repeats} pairs: cold {cold_ms:.2} ms / {cold_bytes} allocated bytes; warm {warm_ms:.2} ms / {warm_bytes} allocated bytes"
    );
}

fn create_opencode_database(data_directory: &std::path::Path, rows: usize, now_ms: i64) {
    std::fs::create_dir_all(data_directory).unwrap();
    let connection = rusqlite::Connection::open(data_directory.join("opencode.db")).unwrap();
    connection
        .execute_batch(
            "CREATE TABLE session_message (id TEXT PRIMARY KEY, type TEXT, time_created INTEGER, data TEXT);",
        )
        .unwrap();
    let transaction = connection.unchecked_transaction().unwrap();
    {
        let mut statement = transaction
            .prepare("INSERT INTO session_message VALUES (?1, 'assistant', ?2, ?3)")
            .unwrap();
        for index in 0..rows {
            let id = format!("m{index}");
            let timestamp = now_ms - (index as i64 % 10) * 1000;
            statement
                .execute(rusqlite::params![id, timestamp, opencode_row(index)])
                .unwrap();
        }
    }
    transaction.commit().unwrap();
}

fn batch_request(items: Vec<serde_json::Value>, now: f64, scope: &str) -> String {
    json!({
        "method": "refreshBatch",
        "params": {
            "scope": scope,
            "items": items,
            "skipModelCatalogRefresh": true,
            "now": now,
            "perProviderTimeoutSeconds": 30.0
        }
    })
    .to_string()
}

#[test]
#[ignore = "opt-in backend measurement"]
fn measure_full_batch_and_opencode_scan() {
    let rows = std::env::var("QUOTABAR_BENCH_ROWS")
        .ok()
        .and_then(|value| value.parse::<usize>().ok())
        .unwrap_or(100_000);
    let iterations = std::env::var("QUOTABAR_BENCH_ITERATIONS")
        .ok()
        .and_then(|value| value.parse::<usize>().ok())
        .unwrap_or(5);

    let dir = tempfile::tempdir().unwrap();
    configure_temp_engine(&dir);
    let engine = Engine::new(providers::all());
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs_f64();
    let now_ms = (now * 1000.0) as i64;

    let all_ids: Vec<String> = engine
        .providers()
        .iter()
        .map(|provider| provider.info().id.clone())
        .collect();
    let all_items: Vec<_> = all_ids
        .iter()
        .map(|id| json!({ "providerId": id }))
        .collect();
    let all_request = batch_request(all_items.clone(), now, "full");
    let all_fold_request = batch_request(all_items, now, "localAccounting");

    reset_allocations();
    let started = Instant::now();
    let all_reply = engine.call(&all_request);
    let all = sample(all_reply, started);
    let mut all_warm = Vec::new();
    for _ in 0..iterations {
        reset_allocations();
        let started = Instant::now();
        let reply = engine.call(&all_request);
        all_warm.push(sample(reply, started));
    }
    let warm = |select: fn(&Sample) -> f64| {
        all_warm.iter().map(select).sum::<f64>() / all_warm.len().max(1) as f64
    };
    println!(
        "BENCH batch_all_providers scope=full providers={} cold_wall_ms={:.2} cold_allocations={} cold_allocated_bytes={} warm_wall_ms={:.2} warm_allocations={:.1} warm_allocated_bytes={:.0} reply_bytes={}",
        all_ids.len(),
        all.wall_ms,
        all.allocations,
        all.allocated_bytes,
        warm(|sample| sample.wall_ms),
        warm(|sample| sample.allocations as f64),
        warm(|sample| sample.allocated_bytes as f64),
        all.reply_bytes
    );

    let mut fold_warm = Vec::new();
    for _ in 0..iterations {
        reset_allocations();
        let started = Instant::now();
        let reply = engine.call(&all_fold_request);
        fold_warm.push(sample(reply, started));
    }
    println!(
        "BENCH batch_all_providers scope=localAccounting providers={} warm_wall_ms={:.2} warm_allocations={:.1} warm_allocated_bytes={:.0} reply_bytes={}",
        all_ids.len(),
        fold_warm.iter().map(|s| s.wall_ms).sum::<f64>() / fold_warm.len().max(1) as f64,
        fold_warm.iter().map(|s| s.allocations).sum::<usize>() as f64
            / fold_warm.len().max(1) as f64,
        fold_warm.iter().map(|s| s.allocated_bytes).sum::<usize>() as f64
            / fold_warm.len().max(1) as f64,
        fold_warm.first().map_or(0, |s| s.reply_bytes)
    );

    let data_directory = dir.path().join("opencode-data");
    create_opencode_database(&data_directory, rows, now_ms);
    let opencode_items = vec![json!({
        "providerId": "opencode",
        "config": {
            "dataDirectory": data_directory,
            "gatewayClaude": false,
            "gatewayCodex": false,
            "gatewayHermes": false,
            "gatewayMuse": false
        }
    })];
    let opencode_request = batch_request(opencode_items, now, "full");

    let mut cold_samples = Vec::new();
    let mut warm_samples = Vec::new();
    for _ in 0..iterations {
        // Clearing the parsed-row cache makes each even iteration behave like the pre-cache
        // implementation, which reparsed every row on every refresh.
        quotabar_engine::providers::opencode::scanner::clear_database_cache();
        reset_allocations();
        let started = Instant::now();
        let reply = engine.call(&opencode_request);
        cold_samples.push(sample(reply, started));
        reset_allocations();
        let started = Instant::now();
        let reply = engine.call(&opencode_request);
        warm_samples.push(sample(reply, started));
    }
    let average_ms = |samples: &[Sample]| {
        samples.iter().map(|s| s.wall_ms).sum::<f64>() / samples.len().max(1) as f64
    };
    let average_allocations = |samples: &[Sample]| {
        samples.iter().map(|s| s.allocations).sum::<usize>() / samples.len().max(1)
    };
    let average_bytes = |samples: &[Sample]| {
        samples.iter().map(|s| s.allocated_bytes).sum::<usize>() / samples.len().max(1)
    };
    println!(
        "BENCH opencode_scan rows={} cold_wall_ms={:.2} cold_allocations={} cold_allocated_bytes={} warm_wall_ms={:.2} warm_allocations={} warm_allocated_bytes={} reply_bytes={} scope={:?}",
        rows,
        average_ms(&cold_samples),
        average_allocations(&cold_samples),
        average_bytes(&cold_samples),
        average_ms(&warm_samples),
        average_allocations(&warm_samples),
        average_bytes(&warm_samples),
        warm_samples.first().map_or(0, |s| s.reply_bytes),
        Scope::Full
    );
}

// MARK: Claude log scanner, fresh-process baseline
//
// One `ClaudeLogScanner::scan_result` per process against a persistent synthetic tree:
// setup -> cold (no scan store) -> warm (fresh process, durable caches hit) -> append
// (one file grows; only its tail re-parses, the fold re-runs) -> verify (fresh process
// again). The known model is priced through an injected supplement entry; the unknown
// model (configurable) must count its tokens with incomplete spend. Every scan phase
// asserts the full expected totals, so a cross-process mismatch fails instead of
// silently producing a faster-but-wrong number.

const CLAUDE_BENCH_KNOWN_TOKENS: i64 = 135; // 100 input + 5 cache-create + 20 cache-read + 10 output
const CLAUDE_BENCH_UNKNOWN_TOKENS: i64 = 66; // 60 input + 6 output
const CLAUDE_BENCH_MAX_BYTES: u64 = 500 * 1024 * 1024;

struct ClaudeBenchParams {
    dir: PathBuf,
    rows: usize,
    files: usize,
    append_rows: usize,
    unknown_every: usize,
    known_model: String,
    unknown_model: String,
}

fn bench_env_usize(name: &str, default: usize) -> usize {
    match std::env::var(name) {
        Ok(value) => value
            .trim()
            .parse()
            .unwrap_or_else(|_| panic!("{name} must be a non-negative integer, got {value:?}")),
        Err(_) => default,
    }
}

fn bench_env_model(name: &str, default: &str) -> String {
    let value = std::env::var(name).unwrap_or_else(|_| default.to_string());
    assert!(
        !value.trim().is_empty() && value.chars().all(|c| !c.is_whitespace() && c != '='),
        "{name} must be a non-empty model name without whitespace or '='"
    );
    value
}

impl ClaudeBenchParams {
    fn from_env(dir: PathBuf) -> ClaudeBenchParams {
        ClaudeBenchParams {
            dir,
            rows: bench_env_usize("QUOTABAR_CLAUDE_BENCH_ROWS", 200_000),
            files: bench_env_usize("QUOTABAR_CLAUDE_BENCH_FILES", 20),
            append_rows: bench_env_usize("QUOTABAR_CLAUDE_BENCH_APPEND_ROWS", 1_000),
            unknown_every: bench_env_usize("QUOTABAR_CLAUDE_BENCH_UNKNOWN_EVERY", 10),
            known_model: bench_env_model("QUOTABAR_CLAUDE_BENCH_KNOWN_MODEL", "claude-sonnet-4"),
            unknown_model: bench_env_model(
                "QUOTABAR_CLAUDE_BENCH_UNKNOWN_MODEL",
                "quotabar-bench-unknown-model",
            ),
        }
    }

    fn projects(&self) -> PathBuf {
        self.dir.join("home").join(".claude").join("projects")
    }

    fn log_file(&self, file: usize) -> PathBuf {
        self.projects()
            .join(format!("bench-session-{file:02}.jsonl"))
    }

    fn store_path(&self) -> PathBuf {
        self.dir.join("scan-cache.sqlite3")
    }

    fn is_unknown(&self, index: usize) -> bool {
        self.unknown_every > 0 && index % self.unknown_every == self.unknown_every - 1
    }
}

fn claude_expected_tokens(params: &ClaudeBenchParams, rows: usize) -> (i64, i64, i64) {
    let (mut known, mut unknown) = (0i64, 0i64);
    for index in 0..rows {
        if params.is_unknown(index) {
            unknown += CLAUDE_BENCH_UNKNOWN_TOKENS;
        } else {
            known += CLAUDE_BENCH_KNOWN_TOKENS;
        }
    }
    (known + unknown, known, unknown)
}

fn claude_bench_line(params: &ClaudeBenchParams, now: f64, index: usize) -> String {
    let unknown = params.is_unknown(index);
    let (input, cache_creation, cache_read, output) = if unknown {
        (60, 0, 0, 6)
    } else {
        (100, 5, 20, 10)
    };
    let timestamp =
        quotabar_engine::time::format_iso8601(now - (index % 29) as f64 * 86_400.0 - 3_600.0);
    json!({
        "type": "assistant",
        "timestamp": timestamp,
        "sessionId": format!("bench-session-{index}"),
        "requestId": format!("req-{index}"),
        "isSidechain": false,
        "message": {
            "id": format!("msg-{index}"),
            "model": if unknown { &params.unknown_model } else { &params.known_model },
            "usage": {
                "input_tokens": input,
                "output_tokens": output,
                "cache_creation_input_tokens": cache_creation,
                "cache_read_input_tokens": cache_read,
            },
        },
    })
    .to_string()
}

fn claude_fixture_bytes(params: &ClaudeBenchParams) -> u64 {
    (0..params.files)
        .map(|file| {
            std::fs::metadata(params.log_file(file))
                .map(|m| m.len())
                .unwrap_or(0)
        })
        .sum()
}

fn remove_claude_bench_store(params: &ClaudeBenchParams) {
    for suffix in ["", "-wal", "-shm"] {
        let _ = std::fs::remove_file(params.dir.join(format!("scan-cache.sqlite3{suffix}")));
    }
}

fn claude_store_bytes(params: &ClaudeBenchParams) -> u64 {
    ["", "-wal", "-shm"]
        .iter()
        .map(|suffix| {
            std::fs::metadata(params.dir.join(format!("scan-cache.sqlite3{suffix}")))
                .map(|m| m.len())
                .unwrap_or(0)
        })
        .sum()
}

fn claude_bench_setup(params: &ClaudeBenchParams) {
    let projects = params.projects();
    std::fs::create_dir_all(&projects).unwrap();
    // Drop session files from an earlier setup that used more files.
    if let Ok(entries) = std::fs::read_dir(&projects) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path
                .file_name()
                .is_some_and(|name| name.to_string_lossy().starts_with("bench-session-"))
            {
                let _ = std::fs::remove_file(path);
            }
        }
    }
    remove_claude_bench_store(params);
    let _ = std::fs::remove_file(params.dir.join("bench-appended.txt"));
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs();
    std::fs::write(params.dir.join("bench-now.txt"), format!("{now}\n")).unwrap();
    let now = now as f64;

    let (base, remainder) = (params.rows / params.files, params.rows % params.files);
    let (mut start, mut lines) = (0usize, 0usize);
    for file in 0..params.files {
        let count = base + usize::from(file < remainder);
        let mut content = String::with_capacity(count * 300);
        for index in start..start + count {
            let line = claude_bench_line(params, now, index);
            content.push_str(&line);
            content.push('\n');
            lines += 1;
            if index % 100 == 99 {
                // A replayed turn: dedup must collapse it back to one row.
                content.push_str(&line);
                content.push('\n');
                lines += 1;
            }
        }
        std::fs::write(params.log_file(file), content).unwrap();
        start += count;
    }
    let fixture_bytes = claude_fixture_bytes(params);
    assert!(
        fixture_bytes < CLAUDE_BENCH_MAX_BYTES,
        "fixture is {fixture_bytes} bytes; keep it under 500 MiB by lowering QUOTABAR_CLAUDE_BENCH_ROWS"
    );
    let (expected_total, _, _) = claude_expected_tokens(params, params.rows);
    println!(
        "BENCH_CLAUDE phase=setup rows={} files={} lines={} fixture_bytes={} expected_total_tokens={} known_model={} unknown_model={}",
        params.rows, params.files, lines, fixture_bytes, expected_total,
        params.known_model, params.unknown_model
    );
}

fn claude_bench_append_rows(params: &ClaudeBenchParams, now: f64) {
    let marker = params.dir.join("bench-appended.txt");
    assert!(
        !marker.exists(),
        "append phase already ran for this fixture; rerun the setup phase first"
    );
    let mut file = std::fs::OpenOptions::new()
        .append(true)
        .open(params.log_file(0))
        .unwrap();
    for index in params.rows..params.rows + params.append_rows {
        let line = claude_bench_line(params, now, index);
        writeln!(file, "{line}").unwrap();
        if index % 100 == 99 {
            writeln!(file, "{line}").unwrap();
        }
    }
    drop(file);
    std::fs::write(marker, "appended\n").unwrap();
}

fn claude_bench_scanner(params: &ClaudeBenchParams) -> (ClaudeLogScanner, ModelPricing) {
    let mut supplement = PricingSupplement::default();
    supplement.pricing.insert(
        params.known_model.clone(),
        ModelRates::new(3.0, 15.0, 3.75, 0.30),
    );
    let pricing = ModelPricing::new(
        supplement,
        PricingCatalog::default(),
        PricingCatalog::default(),
        PricingCatalog::default(),
        None,
    );
    assert!(
        pricing.is_priced(&params.known_model),
        "known model {:?} must be priced by the injected supplement",
        params.known_model
    );
    assert!(
        !pricing.is_priced(&params.unknown_model),
        "unknown model {:?} resolved to a price; pick a name no catalog entry matches",
        params.unknown_model
    );

    let store: &'static ScanStore = Box::leak(Box::new(ScanStore::at(params.store_path())));
    let incremental = Arc::new(ClaudeIncrementalScanner::new(
        ClaudeLineParser::new(),
        "claude-efficiency-bench",
        Some(store),
    ));
    let mut config = ClaudeLogConfig::new(params.dir.join("home"));
    config.env = Arc::new(|_| None);
    config.incremental = Some(incremental);
    config.fold_store = Some(store);
    (ClaudeLogScanner::new(config), pricing)
}

fn claude_bench_scan(params: &ClaudeBenchParams, phase: &str, expected_rows: usize) {
    let now_text = std::fs::read_to_string(params.dir.join("bench-now.txt"))
        .expect("bench-now.txt missing; run the setup phase first");
    let now: f64 = now_text
        .trim()
        .parse()
        .expect("bench-now.txt must hold seconds");
    match phase {
        "cold" => assert!(
            !params.store_path().exists(),
            "cold phase needs no scan store; rerun setup (it deletes the store)"
        ),
        "warm" | "append" | "verify" => assert!(
            params.store_path().exists(),
            "{phase} phase needs the populated scan store; run setup then cold first"
        ),
        _ => unreachable!("phase validated by the caller"),
    }
    if phase == "append" {
        claude_bench_append_rows(params, now);
    }

    let (scanner, pricing) = claude_bench_scanner(params);
    // The Claude provider's production window (`append_local_usage`).
    let days_back = UsageHistoryWindow::lifetime_days(now, DayZone::Local);
    let cancel = CancelToken::new();
    reset_allocations();
    let started = Instant::now();
    let result = scanner.scan_result(days_back, now, &pricing, &cancel);
    let wall_ms = started.elapsed().as_secs_f64() * 1000.0;
    let (alloc_count, allocated_bytes) = allocations();

    let ClaudeScanResult::Complete(Some(scan)) = result else {
        panic!("Claude bench phase={phase}: scan incomplete");
    };
    let (expected_total, expected_known, expected_unknown) =
        claude_expected_tokens(params, expected_rows);
    let total_tokens: i64 = scan.series.daily.iter().map(|day| day.total_tokens).sum();
    assert_eq!(
        total_tokens, expected_total,
        "phase={phase} measured total tokens"
    );

    let model_usage = scan
        .model_usage
        .as_ref()
        .expect("aggregate builds model usage");
    let (mut known_tokens, mut unknown_tokens, mut known_cost) = (0i64, 0i64, 0.0f64);
    let mut model_tokens = 0i64;
    for day in &model_usage.daily {
        for model in &day.models {
            model_tokens += model.total_tokens;
            if model.model == params.known_model {
                known_tokens += model.total_tokens;
                known_cost += model.cost_usd.unwrap_or(0.0);
            } else if model.model == params.unknown_model {
                unknown_tokens += model.total_tokens;
                assert!(
                    model.cost_usd.is_none(),
                    "unknown model must carry no priced cost"
                );
                assert_eq!(model.cost_is_complete, Some(false));
            }
        }
    }
    assert_eq!(model_tokens, total_tokens, "phase={phase} model breakdown");
    assert_eq!(known_tokens, expected_known, "phase={phase} known tokens");
    assert_eq!(
        unknown_tokens, expected_unknown,
        "phase={phase} unknown-model tokens must still be counted"
    );

    let unknown_union: BTreeSet<String> = scan
        .unknown_models_by_day
        .values()
        .flatten()
        .cloned()
        .collect();
    if expected_unknown > 0 {
        assert_eq!(
            unknown_union,
            BTreeSet::from([params.unknown_model.clone()]),
            "phase={phase} unknown models by day"
        );
    } else {
        assert!(
            unknown_union.is_empty(),
            "phase={phase} unexpected unknowns"
        );
    }
    let api_incomplete = scan
        .api_estimate_incomplete_days
        .as_ref()
        .expect("aggregate reports incomplete API-estimate days");
    for day in scan.unknown_models_by_day.keys() {
        assert!(
            api_incomplete.contains(day),
            "phase={phase}: unknown-model day {day} must be an incomplete estimate day"
        );
    }
    for day in &scan.series.daily {
        if scan.unknown_models_by_day.contains_key(&day.date) {
            assert!(
                !day.cost_is_complete,
                "phase={phase}: day {} has unpriced rows, its cost cannot be complete",
                day.date
            );
        }
    }

    let daily_cost: f64 = scan
        .series
        .daily
        .iter()
        .map(|day| day.cost_usd.unwrap_or(0.0))
        .sum();
    let api_estimate: f64 = scan
        .api_estimate_by_day
        .as_ref()
        .map(|by_day| by_day.values().sum())
        .unwrap_or(0.0);
    if expected_known > 0 {
        assert!(daily_cost > 0.0, "phase={phase}: known rows must price");
        let tolerance = 1e-6 * daily_cost.max(1.0);
        assert!(
            (daily_cost - known_cost).abs() <= tolerance,
            "phase={phase}: daily cost {daily_cost} vs known-model cost {known_cost}"
        );
        assert!(
            (api_estimate - known_cost).abs() <= tolerance,
            "phase={phase}: API estimate {api_estimate} vs known-model cost {known_cost}"
        );
    } else {
        assert_eq!(
            daily_cost, 0.0,
            "phase={phase}: no priced rows, cost must be $0/none"
        );
    }

    let result_bytes = serde_json::to_vec(&scan)
        .map(|bytes| bytes.len())
        .unwrap_or(0);
    println!(
        "BENCH_CLAUDE phase={phase} rows={expected_rows} files={} days_back={days_back} fixture_bytes={} store_bytes={} wall_ms={wall_ms:.2} allocations={alloc_count} allocated_bytes={allocated_bytes} result_bytes={result_bytes} total_tokens={total_tokens} known_tokens={known_tokens} unknown_tokens={unknown_tokens} unknown_model={} unknown_days={} days={} cost_usd={daily_cost:.6} api_estimate_usd={api_estimate:.6}",
        params.files,
        claude_fixture_bytes(params),
        claude_store_bytes(params),
        params.unknown_model,
        scan.unknown_models_by_day.len(),
        scan.series.daily.len(),
    );
}

#[test]
#[ignore = "opt-in offline Claude scanner measurement; driven fresh-process by script/measure_backend_efficiency.sh"]
fn measure_claude_scanner_fresh_process() {
    let Some(dir) = std::env::var_os("QUOTABAR_CLAUDE_BENCH_DIR").filter(|v| !v.is_empty()) else {
        println!("BENCH_CLAUDE skipped: set QUOTABAR_CLAUDE_BENCH_DIR (script/measure_backend_efficiency.sh does)");
        return;
    };
    let params = ClaudeBenchParams::from_env(PathBuf::from(dir));
    assert!(
        params.rows > 0 && params.files > 0 && params.files <= params.rows,
        "need 0 < files <= rows, got rows={} files={}",
        params.rows,
        params.files
    );
    let phase = std::env::var("QUOTABAR_CLAUDE_BENCH_PHASE").unwrap_or_default();
    match phase.as_str() {
        "setup" => claude_bench_setup(&params),
        "cold" | "warm" => claude_bench_scan(&params, &phase, params.rows),
        "append" | "verify" => claude_bench_scan(&params, &phase, params.rows + params.append_rows),
        _ => panic!(
            "QUOTABAR_CLAUDE_BENCH_PHASE must be setup|cold|warm|append|verify, got {phase:?}"
        ),
    }
}
