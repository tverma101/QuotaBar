//! Native Codex CLI session log scanner (ports upstream CodexLogUsageScanner).

use crate::codex_pricing::{self, CodexCostInput};
use crate::log_usage_types::{
    DailyUsageRow, DiscoveredFile, LogScanStatus, ModelDayUsage, ScanResultCache,
    USAGE_FILE_CACHE_MAX_FILES, UsageFileCache, UsageScanFiles, cap_log_files_by_mtime,
    expand_tilde, file_mtime_in_window, host_query_response, local_day_key_from_offset,
    merge_daily_rows, since_from_compact,
};
use crate::model_pricing::{ModelPricing, default_pricing};
use chrono::{DateTime, Utc};
use serde_json::Value;
use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::SystemTime;

#[path = "codex_usage_scanner/parse.rs"]
mod parse;
use parse::parse_file;
#[cfg(test)]
use parse::{RawUsage, is_child_session_meta, resolve_model};

static FILE_CACHE: Mutex<Option<UsageFileCache<CodexEvent>>> = Mutex::new(None);
static SCAN_RESULT_CACHE: Mutex<Option<ScanResultCache>> = Mutex::new(None);

#[derive(Clone)]
struct CodexEvent {
    timestamp: DateTime<Utc>,
    model: String,
    /// Dated Codex model used only to price `codex-auto-review` rows (#1085).
    pricing_model: Option<String>,
    input: i32,
    cached: i32,
    output: i32,
    reasoning: i32,
    total: i32,
    service_tier: Option<Arc<str>>,
    service_tier_is_valid: bool,
}

pub fn query_daily_since(
    since_compact: &str,
    home_path: Option<&str>,
) -> (LogScanStatus, Vec<DailyUsageRow>) {
    let since = parse_since(since_compact);
    let pricing = default_pricing();
    let native = scan_since(since, home_path, pricing).unwrap_or_default();
    let pi = crate::pi_usage_scanner::query_daily_for_card("codex", since_compact);
    let rows = merge_daily_rows(native, pi);
    if rows.is_empty() {
        (LogScanStatus::NoData, vec![])
    } else {
        (LogScanStatus::Ok, rows)
    }
}

pub fn query_daily_host_json(opts_json: &str) -> String {
    let v: serde_json::Value = serde_json::from_str(opts_json).unwrap_or(serde_json::json!({}));
    let since = v.get("since").and_then(|s| s.as_str()).unwrap_or("");
    let home_path = v.get("homePath").and_then(|s| s.as_str());
    if v.get("isolatedHome").and_then(|flag| flag.as_bool()) == Some(true) {
        let daily = home_path
            .filter(|path| !path.trim().is_empty())
            .and_then(|path| {
                scan_homes_since(&[expand_tilde(path)], parse_since(since), default_pricing())
            })
            .unwrap_or_default();
        let status = if daily.is_empty() {
            LogScanStatus::NoData
        } else {
            LogScanStatus::Ok
        };
        return host_query_response(status, daily);
    }
    let (status, daily) = query_daily_since(since, home_path);
    host_query_response(status, daily)
}

/// The queried `YYYYMMDD` is a local calendar date (plugins format it from
/// their local today), so its cutoff is that date's local midnight. Missing
/// or impossible dates fall back to a bounded 30-day-back local window.
fn parse_since(since: &str) -> DateTime<Utc> {
    since_from_compact(since, 30)
}

fn scan_since(
    since: DateTime<Utc>,
    home_path: Option<&str>,
    pricing: &ModelPricing,
) -> Option<Vec<DailyUsageRow>> {
    scan_homes_since(&codex_homes(home_path), since, pricing)
}

#[cfg(test)]
fn scan_homes(
    homes: &[PathBuf],
    days_back: i32,
    pricing: &ModelPricing,
) -> Option<Vec<DailyUsageRow>> {
    scan_homes_since(
        homes,
        crate::log_usage_types::since_local_midnight(days_back),
        pricing,
    )
}

fn scan_homes_since(
    homes: &[PathBuf],
    since: DateTime<Utc>,
    pricing: &ModelPricing,
) -> Option<Vec<DailyUsageRow>> {
    let files = session_files(homes);
    if files.is_empty() {
        return None;
    }
    let scan_files = UsageScanFiles::new(&files, since);
    let result_key = scan_files.result_key(pricing.revision());
    if let Some(rows) = ScanResultCache::lookup(&SCAN_RESULT_CACHE, &result_key) {
        return Some(rows);
    }
    let mut cached_event_files = Vec::new();
    if let Ok(mut guard) = FILE_CACHE.lock() {
        let cache = guard.get_or_insert_with(|| {
            UsageFileCache::with_heap_bytes(|entry| {
                entry.model.capacity()
                    + entry.pricing_model.as_ref().map_or(0, String::capacity)
                    + entry.service_tier.as_ref().map_or(0, |tier| tier.len())
            })
        });
        let mut scanned_paths = HashSet::new();
        for entry in scan_files.files() {
            let file = entry.file;
            scanned_paths.insert(file.path.to_string_lossy().to_string());
            let file_events = cache.get_or_parse_with_fingerprint(
                &file.path,
                file.size,
                file.mtime,
                entry.fingerprint,
                || parse_file(&file.path),
            );
            cached_event_files.push(file_events);
        }
        cache.finish_scan(
            &scanned_paths,
            |mtime| file_mtime_in_window(mtime, since),
            USAGE_FILE_CACHE_MAX_FILES,
        );
    }
    let events = cached_event_files
        .iter()
        .flat_map(|events| events.iter().filter(|event| event.timestamp >= since));
    let rows = aggregate(dedup_events(events), since, pricing);
    ScanResultCache::store(&SCAN_RESULT_CACHE, result_key, &rows);
    Some(rows)
}

fn codex_homes(home_path: Option<&str>) -> Vec<PathBuf> {
    let raw = home_path
        .filter(|s| !s.trim().is_empty())
        .map(str::to_string)
        .or_else(|| std::env::var("CODEX_HOME").ok());
    if let Some(raw) = raw.filter(|s| !s.trim().is_empty()) {
        return raw
            .split(',')
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(expand_tilde)
            .collect();
    }
    dirs::home_dir()
        .map(|h| vec![h.join(".codex")])
        .unwrap_or_default()
}

fn session_files(homes: &[PathBuf]) -> Vec<DiscoveredFile> {
    let default_home = dirs::home_dir().map(|home| home.join(".codex"));
    session_files_with_default(homes, default_home.as_deref())
}

fn session_files_with_default(
    homes: &[PathBuf],
    default_home: Option<&Path>,
) -> Vec<DiscoveredFile> {
    let default_home = default_home.and_then(|home| fs::canonicalize(home).ok());
    let mut homes: Vec<_> = homes
        .iter()
        .map(|home| fs::canonicalize(home).unwrap_or_else(|_| home.clone()))
        .collect();
    homes.sort_by_key(|home| Some(home) != default_home.as_ref());
    let mut files = Vec::new();
    let mut seen_relative: HashSet<(String, String)> = HashSet::new();
    let mut seen_dirs = HashSet::new();
    let mut seen_rollouts = HashSet::new();
    let mut seen_files = HashSet::new();
    for home_resolved in homes {
        let mut home_files = Vec::new();
        for sub in ["sessions", "archived_sessions"] {
            let dir = home_resolved.join(sub);
            let dir = fs::canonicalize(&dir).unwrap_or(dir);
            if !dir.is_dir() || !seen_dirs.insert(dir.clone()) {
                continue;
            }
            let home_key = home_resolved.to_string_lossy().to_string();
            collect_session_files(
                &dir,
                &dir,
                &home_key,
                sub,
                &mut home_files,
                &mut seen_relative,
            );
        }
        // No `sessions/` or `archived_sessions/` directory means this home holds no
        // rollouts (router homes carry auth + plugins only). Walking the whole home
        // would churn unrelated trees on every scan and could attribute stray JSONL
        // outside the session dirs to Codex spend; Swift discovery skips such homes.
        for file in home_files {
            let name = file.path.file_name().unwrap_or_default().to_string_lossy();
            let base_name = rollout_base_name(&name);
            let is_rollout = base_name.starts_with("rollout-");
            if is_rollout && seen_rollouts.contains(base_name) {
                continue;
            }
            if let Ok(identity) = same_file::Handle::from_path(&file.path) {
                if !seen_files.insert(identity) {
                    continue;
                }
            }
            if is_rollout {
                seen_rollouts.insert(base_name.to_string());
            }
            files.push(file);
        }
    }
    cap_log_files_by_mtime(&mut files, |f| f.mtime, |f| f.size);
    files.sort_by(|a, b| a.path.cmp(&b.path));
    files
}

/// Codex compresses finished rollouts to `.jsonl.zst`; the compressed form is the same
/// rollout as the plain `.jsonl` name, so dedup keys use the stripped base name.
fn rollout_base_name(name: &str) -> &str {
    name.strip_suffix(".jsonl.zst")
        .or_else(|| name.strip_suffix(".jsonl"))
        .unwrap_or(name)
}

fn is_zstd_log(path: &Path) -> bool {
    path.file_name()
        .is_some_and(|name| name.to_string_lossy().ends_with(".jsonl.zst"))
}

fn collect_session_files(
    root: &Path,
    dir: &Path,
    home_key: &str,
    source: &str,
    out: &mut Vec<DiscoveredFile>,
    seen: &mut HashSet<(String, String)>,
) {
    let Ok(rd) = fs::read_dir(dir) else {
        return;
    };
    let mut entries: Vec<_> = rd.flatten().collect();
    entries.sort_by_key(|entry| entry.file_name());
    for entry in entries {
        let path = entry.path();
        if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
            collect_session_files(root, &path, home_key, source, out, seen);
        } else if path.extension().is_some_and(|e| e == "jsonl") || is_zstd_log(&path) {
            // Dedup by home + path relative to resolved sessions root (symlink-safe).
            // A `.jsonl.zst` archive keys like its plain `.jsonl` twin, so a compressed
            // copy never shadows or duplicates the same rollout in sessions/archived.
            let rel = path
                .strip_prefix(root)
                .map(|p| p.to_string_lossy().to_string())
                .unwrap_or_else(|_| path.to_string_lossy().to_string());
            let rel = rel.strip_suffix(".zst").unwrap_or(&rel).to_string();
            let key = (home_key.to_string(), rel);
            if source == "archived_sessions" && seen.contains(&key) {
                continue;
            }
            if !seen.insert(key) {
                continue;
            }
            if let Ok(meta) = entry.metadata() {
                out.push(DiscoveredFile {
                    path,
                    size: meta.len(),
                    mtime: meta.modified().unwrap_or(SystemTime::UNIX_EPOCH),
                });
            }
        }
    }
}

pub const AUTO_REVIEW_MODEL: &str = "codex-auto-review";
/// Guardian auto-review stopped billing API tokens on 2026-10-06T00:00:00Z (#1362).
pub const AUTO_REVIEW_FREE_SINCE_UNIX: i64 = 1_791_244_800;
const RESERVE_MODEL: &str = "gpt-reserve";
const RESERVE_PRICING_MODEL: &str = "gpt-5.6-luna";

/// `codex-auto-review` release timeline (newest first). A line dated on/after a
/// release prices as that Codex model; the usage slug stays `codex-auto-review`.
const AUTO_REVIEW_FALLBACKS: &[(&str, &str)] = &[
    ("2026-07-09", "gpt-5.6-luna"),
    ("2026-04-23", "gpt-5.5"),
    ("2026-03-05", "gpt-5.4"),
    ("2026-02-05", "gpt-5.3-codex"),
    ("2025-12-11", "gpt-5.2-codex"),
    ("2025-11-13", "gpt-5.1-codex"),
    ("2025-09-15", "gpt-5-codex"),
    ("2025-08-07", "gpt-5"),
];

pub(crate) fn event_day_key(ts: &DateTime<Utc>) -> String {
    ts.format("%Y-%m-%d").to_string()
}

pub(crate) fn auto_review_fallback(date: &str) -> String {
    if date.len() != 10
        || !date.as_bytes().iter().enumerate().all(|(i, b)| {
            if i == 4 || i == 7 {
                *b == b'-'
            } else {
                b.is_ascii_digit()
            }
        })
    {
        return "gpt-5".to_string();
    }
    AUTO_REVIEW_FALLBACKS
        .iter()
        .find(|(released, _)| date >= *released)
        .map(|(_, model)| (*model).to_string())
        .unwrap_or_else(|| "gpt-5".to_string())
}

fn dedup_events<'a>(events: impl IntoIterator<Item = &'a CodexEvent>) -> Vec<&'a CodexEvent> {
    let mut seen: HashSet<(i128, &str, Option<&str>, i32, i32, i32, i32)> = HashSet::new();
    let mut out = Vec::new();
    for e in events {
        let key = (
            i128::from(e.timestamp.timestamp()) * 1_000_000_000
                + i128::from(e.timestamp.timestamp_subsec_nanos()),
            e.model.as_str(),
            e.pricing_model.as_deref(),
            e.input,
            e.cached,
            e.output,
            e.reasoning,
        );
        if seen.insert(key) {
            out.push(e);
        }
    }
    out
}

fn aggregate<'a>(
    events: impl IntoIterator<Item = &'a CodexEvent>,
    since: DateTime<Utc>,
    pricing: &ModelPricing,
) -> Vec<DailyUsageRow> {
    let mut days: BTreeMap<String, DailyUsageRow> = BTreeMap::new();
    for event in events {
        if event.timestamp < since {
            continue;
        }
        let day = local_day_key_from_offset(&event.timestamp);
        // A model without a known price still used tokens; only its cost is unknown.
        let cost = if event.model == AUTO_REVIEW_MODEL && event.pricing_model.is_none() {
            Some(0.0)
        } else if !event.service_tier_is_valid {
            None
        } else {
            let pricing_model = event.pricing_model.as_deref().unwrap_or(&event.model);
            codex_pricing::estimated_cost_dollars_at(
                pricing,
                &CodexCostInput {
                    model: pricing_model,
                    input: event.input,
                    cached: event.cached,
                    output: event.output,
                    is_fast: matches!(event.service_tier.as_deref(), Some("fast" | "priority")),
                    service_tier: event.service_tier.as_deref(),
                },
                Some(event.timestamp.with_timezone(&Utc)),
            )
        };
        let row = days.entry(day).or_insert_with_key(|date| DailyUsageRow {
            date: date.clone(),
            ..Default::default()
        });
        let input = i64::from(event.input);
        // Reasoning tokens are already part of the output count.
        let output = i64::from(event.output);
        row.record(
            &event.model,
            ModelDayUsage {
                input_tokens: input,
                output_tokens: output,
                cache_read_tokens: i64::from(event.cached),
                total_tokens: if event.total > 0 {
                    i64::from(event.total)
                } else {
                    input + output
                },
                total_cost: cost,
                cost_incomplete: !event.service_tier_is_valid && cost.is_none(),
                ..Default::default()
            },
        );
    }
    days.into_values().rev().collect()
}

#[cfg(test)]
#[path = "codex_usage_scanner/archive_tests.rs"]
mod archive_tests;
#[cfg(test)]
#[path = "codex_usage_scanner/service_tier_tests.rs"]
mod service_tier_tests;
#[cfg(test)]
#[path = "codex_usage_scanner/tests.rs"]
mod tests;
