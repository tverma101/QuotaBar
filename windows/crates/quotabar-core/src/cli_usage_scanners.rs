//! Native local-log usage scanners for CLI agents that do not run a custom JS scanner during probe:
//! OpenCode, Amp, Kimi, and GitHub Copilot.
//!
//! Replaces the external `ccusage` Node/npm/bunx subprocess runner with offline, zero-dependency
//! Rust parsers sharing `log_usage_types` and bundled `model_pricing`.

use crate::claude_usage_scanner::parse_iso_timestamp;
use crate::log_usage_types::{
    DailyUsageRow, LogScanStatus, ModelDayUsage, ScanResultCache, TokenBreakdown, UsageFileCache,
    USAGE_FILE_CACHE_MAX_FILES, bounded_token_count, cap_log_files_by_mtime, contains_bytes,
    expand_tilde, for_each_line, since_local_midnight, usage_scan_file_token, usage_scan_result_key,
    warn_unreadable_usage_file,
};
use crate::model_pricing::{ModelPricing, default_pricing};
use chrono::{DateTime, NaiveDate, Utc};
use rusqlite::{Connection, OpenFlags};
use serde_json::Value;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::io::BufReader;
use std::path::{Component, Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};

const DEFAULT_LOOKBACK_DAYS: i32 = 31;
const KIMI_DEFAULT_MODEL: &str = "kimi-for-coding";

static OPENCODE_JSON_CACHE: Mutex<Option<UsageFileCache<UsageEntry>>> = Mutex::new(None);
static AMP_THREAD_CACHE: Mutex<Option<UsageFileCache<UsageEntry>>> = Mutex::new(None);
static KIMI_WIRE_CACHE: Mutex<Option<UsageFileCache<UsageEntry>>> = Mutex::new(None);
static COPILOT_SESSION_CACHE: Mutex<Option<UsageFileCache<CopilotSessionParsed>>> = Mutex::new(None);
static COPILOT_OTEL_CACHE: Mutex<Option<UsageFileCache<CopilotOtelCandidate>>> = Mutex::new(None);

static OPENCODE_SCAN_RESULT_CACHE: Mutex<Option<ScanResultCache>> = Mutex::new(None);
static AMP_SCAN_RESULT_CACHE: Mutex<Option<ScanResultCache>> = Mutex::new(None);
static KIMI_SCAN_RESULT_CACHE: Mutex<Option<ScanResultCache>> = Mutex::new(None);
static COPILOT_SCAN_RESULT_CACHE: Mutex<Option<ScanResultCache>> = Mutex::new(None);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum LocalCliProvider {
    OpenCode,
    Amp,
    Kimi,
    Copilot,
}

impl LocalCliProvider {
    pub fn from_plugin_id(plugin_id: &str) -> Option<Self> {
        let base = plugin_id.split(':').next().unwrap_or(plugin_id);
        match base.trim().to_ascii_lowercase().as_str() {
            "opencode" | "opencode-go" => Some(Self::OpenCode),
            "amp" => Some(Self::Amp),
            "kimi" => Some(Self::Kimi),
            "copilot" => Some(Self::Copilot),
            _ => None,
        }
    }

    fn key(self) -> &'static str {
        match self {
            Self::OpenCode => "opencode",
            Self::Amp => "amp",
            Self::Kimi => "kimi",
            Self::Copilot => "copilot",
        }
    }
}

/// True when QuotaBar has a built-in post-probe native log scanner for this plugin id.
pub fn local_cli_scanner_supported(plugin_id: &str) -> bool {
    LocalCliProvider::from_plugin_id(plugin_id).is_some()
}

fn active_scan_registry() -> &'static Mutex<HashSet<String>> {
    static ACTIVE: OnceLock<Mutex<HashSet<String>>> = OnceLock::new();
    ACTIVE.get_or_init(|| Mutex::new(HashSet::new()))
}

struct ActiveScanGuard {
    key: String,
}

impl ActiveScanGuard {
    fn try_acquire(provider: LocalCliProvider) -> Option<Self> {
        let mut active = active_scan_registry().lock().ok()?;
        let key = provider.key().to_string();
        if !active.insert(key.clone()) {
            return None;
        }
        Some(Self { key })
    }
}

impl Drop for ActiveScanGuard {
    fn drop(&mut self) {
        if let Ok(mut active) = active_scan_registry().lock() {
            active.remove(&self.key);
        }
    }
}

/// After a successful probe, scan local CLI logs natively and ingest daily rows into `usage_daily`.
pub fn post_probe_local_usage_daily(
    app_data_dir: &Path,
    plugin_id: &str,
    display_name: &str,
    commit: impl FnOnce(&str) -> rusqlite::Result<()>,
) {
    if !crate::usage_history::persist_usage_history_enabled(app_data_dir) {
        return;
    }
    let Some(provider) = LocalCliProvider::from_plugin_id(plugin_id) else {
        return;
    };
    let Some(_guard) = ActiveScanGuard::try_acquire(provider) else {
        log::debug!(
            "[plugin:{}] local usage post-probe skipped: scan already running",
            plugin_id
        );
        return;
    };

    let (status, daily) = query_provider_daily(provider, DEFAULT_LOOKBACK_DAYS);
    if status != LogScanStatus::Ok || daily.is_empty() {
        return;
    }

    let payload = serde_json::json!({
        "displayName": display_name,
        "source": "local_logs",
        "daily": daily,
    });
    if let Err(e) = commit(&payload.to_string()) {
        log::debug!(
            "[plugin:{}] local usage post-probe ingest failed: {}",
            plugin_id,
            e
        );
    }
}

pub fn query_provider_daily(
    provider: LocalCliProvider,
    days_back: i32,
) -> (LogScanStatus, Vec<DailyUsageRow>) {
    let since = since_local_midnight(days_back);
    let pricing = default_pricing();
    let rows = match provider {
        LocalCliProvider::OpenCode => scan_opencode(&opencode_dirs(), since, pricing),
        LocalCliProvider::Amp => scan_amp(&amp_dirs(), since, pricing),
        LocalCliProvider::Kimi => scan_kimi(&kimi_dirs(), since, pricing),
        LocalCliProvider::Copilot => {
            scan_copilot(&copilot_sources(), since, pricing)
        }
    };
    if rows.is_empty() {
        (LogScanStatus::NoData, Vec::new())
    } else {
        (LogScanStatus::Ok, rows)
    }
}

// ---------------------------------------------------------------------------
// Shared entry, timestamp, file discovery, and aggregation helpers
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct UsageEntry {
    dedup_id: Option<String>,
    timestamp: DateTime<Utc>,
    model: String,
    tokens: TokenBreakdown,
    carried_cost: Option<f64>,
    source_id: Option<std::sync::Arc<str>>,
}

impl UsageEntry {
    fn heap_bytes(&self) -> usize {
        self.model.capacity()
            + self.dedup_id.as_ref().map_or(0, String::capacity)
            // This identifier may be shared across rows. Counting it per row is conservative.
            + self.source_id.as_ref().map_or(0, |id| id.len())
    }
}

#[derive(Debug, Clone)]
pub(crate) struct DiscoveredFile {
    path: PathBuf,
    size: u64,
    mtime: SystemTime,
}

fn assign_entry_source(entries: &mut [UsageEntry], path: &Path) {
    let source: std::sync::Arc<str> = path.to_string_lossy().into();
    for entry in entries {
        entry.source_id = Some(source.clone());
    }
}

fn file_mtime_before(mtime: &SystemTime, since: DateTime<Utc>) -> bool {
    let Ok(dur) = mtime.duration_since(UNIX_EPOCH) else {
        return false;
    };
    let Some(dt) = DateTime::<Utc>::from_timestamp(dur.as_secs() as i64, dur.subsec_nanos()) else {
        return false;
    };
    dt < since
}

fn file_modified_utc(path: &Path) -> DateTime<Utc> {
    fs::metadata(path)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .and_then(|d| DateTime::<Utc>::from_timestamp(d.as_secs() as i64, d.subsec_nanos()))
        .unwrap_or_else(Utc::now)
}

fn collect_files_with_extension(dir: &Path, ext: &str, out: &mut Vec<DiscoveredFile>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if ft.is_symlink() {
            continue;
        }
        let path = entry.path();
        if ft.is_dir() {
            collect_files_with_extension(&path, ext, out);
        } else if ft.is_file()
            && path.extension().and_then(|e| e.to_str()) == Some(ext)
        {
            if let Ok(meta) = entry.metadata() {
                let mtime = meta.modified().unwrap_or(UNIX_EPOCH);
                out.push(DiscoveredFile {
                    path,
                    size: meta.len(),
                    mtime,
                });
            }
        }
    }
}

fn parse_env_dir_list(var: &str) -> Option<Vec<PathBuf>> {
    let raw = std::env::var(var).ok()?;
    let mut dirs = Vec::new();
    let mut seen = HashSet::new();
    for item in raw.split(',').map(str::trim).filter(|s| !s.is_empty()) {
        let p = expand_tilde(item);
        if p.is_dir() && seen.insert(p.clone()) {
            dirs.push(p);
        }
    }
    Some(dirs)
}

fn epoch_number_to_utc(raw: f64) -> Option<DateTime<Utc>> {
    if !raw.is_finite() || raw <= 0.0 {
        return None;
    }
    // Nanoseconds (>= 1e17), microseconds (>= 1e14), milliseconds (>= 1e11), otherwise seconds.
    let (secs, nanos) = if raw >= 1e17 {
        let ns = raw as i128;
        ((ns / 1_000_000_000) as i64, (ns % 1_000_000_000).unsigned_abs() as u32)
    } else if raw >= 1e14 {
        let us = raw as i128;
        ((us / 1_000_000) as i64, ((us % 1_000_000).unsigned_abs() * 1000) as u32)
    } else if raw >= 1e11 {
        let ms = raw as i64;
        (ms / 1000, ((ms % 1000).unsigned_abs() * 1_000_000) as u32)
    } else {
        let secs = raw.trunc() as i64;
        let nanos = ((raw.fract().abs()) * 1_000_000_000.0) as u32;
        (secs, nanos.min(999_999_999))
    };
    DateTime::<Utc>::from_timestamp(secs, nanos)
}

fn parse_timestamp_value(v: Option<&Value>) -> Option<DateTime<Utc>> {
    let v = v?;
    if let Some(s) = v.as_str() {
        let trimmed = s.trim();
        if trimmed.is_empty() {
            return None;
        }
        if let Some(dt) = parse_iso_timestamp(trimmed) {
            return Some(dt);
        }
        if let Ok(num) = trimmed.parse::<f64>() {
            return epoch_number_to_utc(num);
        }
        if let Ok(date) = NaiveDate::parse_from_str(trimmed, "%Y-%m-%d") {
            return date.and_hms_opt(0, 0, 0).map(|ndt| ndt.and_utc());
        }
        return None;
    }
    if let Some(n) = v.as_i64() {
        return epoch_number_to_utc(n as f64);
    }
    if let Some(f) = v.as_f64() {
        return epoch_number_to_utc(f);
    }
    // OpenTelemetry hrTime `[seconds, nanos]` tuple
    if let Some(arr) = v.as_array() {
        if arr.len() >= 2 {
            let secs = arr[0].as_i64().or_else(|| arr[0].as_f64().map(|f| f as i64))?;
            let nanos = arr[1]
                .as_u64()
                .or_else(|| arr[1].as_f64().map(|f| f.max(0.0) as u64))
                .unwrap_or(0)
                .min(999_999_999) as u32;
            return DateTime::<Utc>::from_timestamp(secs, nanos);
        }
    }
    None
}

fn json_u64(v: Option<&Value>) -> u64 {
    let Some(v) = v else { return 0 };
    if let Some(n) = v.as_u64() {
        return n;
    }
    if let Some(n) = v.as_i64() {
        return n.max(0) as u64;
    }
    if let Some(f) = v.as_f64() {
        if f.is_finite() && f > 0.0 {
            return f.min(u64::MAX as f64) as u64;
        }
    }
    if let Some(s) = v.as_str() {
        if let Ok(n) = s.trim().parse::<u64>() {
            return n;
        }
    }
    0
}

fn json_non_empty_str(v: Option<&Value>) -> Option<String> {
    v.and_then(|val| val.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

fn json_non_negative_f64(v: Option<&Value>) -> Option<f64> {
    let val = v?.as_f64()?;
    if val.is_finite() && val >= 0.0 {
        Some(val)
    } else {
        None
    }
}

fn build_tokens(
    input: u64,
    output: u64,
    cache_write: u64,
    cache_read: u64,
    reasoning: u64,
    total: u64,
) -> Option<TokenBreakdown> {
    let mut out = output.saturating_add(reasoning);
    let known = input
        .saturating_add(out)
        .saturating_add(cache_write)
        .saturating_add(cache_read);
    if total > known {
        out = out.saturating_add(total - known);
    }
    let breakdown = TokenBreakdown {
        input: bounded_token_count(input.min(i64::MAX as u64) as i64),
        cache_write5m: bounded_token_count(cache_write.min(i64::MAX as u64) as i64),
        cache_write1h: 0,
        cache_read: bounded_token_count(cache_read.min(i64::MAX as u64) as i64),
        output: bounded_token_count(out.min(i64::MAX as u64) as i64),
        is_fast: false,
    };
    (breakdown.total_tokens() > 0).then_some(breakdown)
}

fn scan_result_key(
    since: DateTime<Utc>,
    pricing: &ModelPricing,
    file_tokens: impl Iterator<Item = String>,
) -> String {
    usage_scan_result_key(since, pricing.revision(), file_tokens)
}

fn aggregate_entries<'a>(
    entries: impl IntoIterator<Item = &'a UsageEntry>,
    since: DateTime<Utc>,
    pricing: &ModelPricing,
) -> Vec<DailyUsageRow> {
    #[derive(Default)]
    struct DayAcc {
        input: i64,
        output: i64,
        cache_write: i64,
        cache_read: i64,
        cost: f64,
        has_cost: bool,
        models: BTreeMap<String, ModelAcc>,
    }

    #[derive(Default)]
    struct ModelAcc {
        input: i64,
        output: i64,
        cache_write: i64,
        cache_read: i64,
        cost: f64,
        has_cost: bool,
    }

    let mut by_day: BTreeMap<NaiveDate, DayAcc> = BTreeMap::new();
    let mut seen_ids: HashSet<&str> = HashSet::new();
    // Large local histories repeat one model thousands of times. Canonical alias matching walks
    // regex rules and price resolution locks the shared catalog cache; memoize both per scan.
    let mut canonical_by_model: HashMap<&str, Option<String>> = HashMap::new();
    let mut rates_by_model: HashMap<&str, Option<crate::model_pricing::ModelRates>> = HashMap::new();
    // Entries without a provider ID still get a content fingerprint. Identical rows are
    // deduplicated only across different source files, so repeated legitimate events inside
    // one log continue to count while copied/overlapping exports do not double-count.
    let mut auto_fingerprint_sources = HashMap::new();
    let mut cost_by_request_shape = HashMap::new();

    for entry in entries {
        if entry.timestamp < since {
            continue;
        }
        if let Some(ref id) = entry.dedup_id {
            if !seen_ids.insert(id.as_str()) {
                continue;
            }
        } else if let Some(source) = &entry.source_id {
            let fingerprint = (
                entry.timestamp.timestamp_nanos_opt().unwrap_or(i64::MAX),
                entry.model.as_str(),
                entry.tokens.input,
                entry.tokens.cache_write5m,
                entry.tokens.cache_write1h,
                entry.tokens.cache_read,
                entry.tokens.output,
                entry.tokens.is_fast,
                entry.carried_cost.map_or(u64::MAX, f64::to_bits),
            );
            match auto_fingerprint_sources.get(&fingerprint) {
                Some(existing) if *existing != source.as_ref() => continue,
                Some(_) => {}
                None => {
                    auto_fingerprint_sources.insert(fingerprint, source.as_ref());
                }
            }
        }
        let day_key = entry.timestamp.with_timezone(&chrono::Local).date_naive();
        let canonical = canonical_by_model
            .entry(entry.model.as_str())
            .or_insert_with(|| pricing.canonical_name(&entry.model));
        let model_name = canonical.as_deref().unwrap_or(entry.model.as_str());
        let entry_cost = if let Some(cost) = entry.carried_cost {
            Some(cost)
        } else {
            let cost_key = (
                entry.timestamp.timestamp_nanos_opt().unwrap_or(i64::MAX),
                entry.model.as_str(),
                entry.tokens.input,
                entry.tokens.cache_write5m,
                entry.tokens.cache_write1h,
                entry.tokens.cache_read,
                entry.tokens.output,
                entry.tokens.is_fast,
            );
            if let Some(cost) = cost_by_request_shape.get(&cost_key) {
                *cost
            } else {
                let cost = rates_by_model
                    .entry(entry.model.as_str())
                    .or_insert_with(|| pricing.resolve(&entry.model))
                    .as_ref()
                    .map(|rate| rate.cost_dollars_at(&entry.tokens, Some(entry.timestamp), true));
                cost_by_request_shape.insert(cost_key, cost);
                cost
            }
        };

        let day = by_day.entry(day_key).or_default();
        let cache_w = i64::from(entry.tokens.cache_write5m) + i64::from(entry.tokens.cache_write1h);
        day.input += i64::from(entry.tokens.input);
        day.output += i64::from(entry.tokens.output);
        day.cache_write += cache_w;
        day.cache_read += i64::from(entry.tokens.cache_read);
        if let Some(c) = entry_cost.filter(|v| v.is_finite() && *v >= 0.0) {
            day.cost += c;
            day.has_cost = true;
        }

        if !day.models.contains_key(model_name) {
            day.models.insert(model_name.to_string(), ModelAcc::default());
        }
        let m = day.models.get_mut(model_name).expect("model accumulator inserted");
        m.input += i64::from(entry.tokens.input);
        m.output += i64::from(entry.tokens.output);
        m.cache_write += cache_w;
        m.cache_read += i64::from(entry.tokens.cache_read);
        if let Some(c) = entry_cost.filter(|v| v.is_finite() && *v >= 0.0) {
            m.cost += c;
            m.has_cost = true;
        }
    }

    by_day
        .into_iter()
        .rev()
        .map(|(day_date, day)| {
            let date = day_date.format("%Y-%m-%d").to_string();
            let input_tokens = bounded_token_count(day.input);
            let output_tokens = bounded_token_count(day.output);
            let cache_creation_tokens = bounded_token_count(day.cache_write);
            let cache_read_tokens = bounded_token_count(day.cache_read);
            let total_tokens = bounded_token_count(
                day.input + day.output + day.cache_write + day.cache_read,
            );
            let total_cost = day.has_cost.then_some(day.cost);
            let models = day
                .models
                .into_iter()
                .map(|(name, m)| {
                    let mt = bounded_token_count(
                        m.input + m.output + m.cache_write + m.cache_read,
                    );
                    (
                        name,
                        ModelDayUsage {
                            input_tokens: bounded_token_count(m.input),
                            output_tokens: bounded_token_count(m.output),
                            cache_creation_tokens: bounded_token_count(m.cache_write),
                            cache_read_tokens: bounded_token_count(m.cache_read),
                            total_tokens: mt,
                            total_cost: m.has_cost.then_some(m.cost),
                        },
                    )
                })
                .collect();
            DailyUsageRow {
                date,
                input_tokens,
                output_tokens,
                cache_creation_tokens,
                cache_read_tokens,
                total_tokens,
                total_cost,
                cost_usd: total_cost,
                models,
            }
        })
        .collect()
}

// ---------------------------------------------------------------------------
// 1. OpenCode scanner (SQLite opencode.db + legacy storage/message/**/*.json)
// ---------------------------------------------------------------------------

// Windows history uses the same ordered roots in the native daily scanner and the Go plugin.
// Credential lookup stays anchored on the single primary root in the plugin.
#[cfg(any(windows, test))]
fn resolve_windows_opencode_history_dirs(
    explicit: Option<&str>,
    xdg: Option<&Path>,
    home: Option<&Path>,
    local_data: Option<&Path>,
    additional: Option<&str>,
) -> Result<Vec<PathBuf>, &'static str> {
    let mut roots = Vec::new();
    let mut seen = HashSet::new();
    let mut push = |path: PathBuf| {
        if path.is_dir() {
            // Keep the original spelling for the scanner, but suppress directory aliases.
            let identity = path.canonicalize().unwrap_or_else(|_| path.clone());
            if seen.insert(identity) {
                roots.push(path);
            }
        }
    };
    if let Some(explicit) = explicit.map(str::trim).filter(|value| !value.is_empty()) {
        let literal = if explicit == "~" {
            home.map(Path::to_path_buf).unwrap_or_else(|| PathBuf::from(explicit))
        } else if let Some(relative) = explicit.strip_prefix("~/").or_else(|| explicit.strip_prefix("~\\")) {
            home.map(|path| path.join(relative)).unwrap_or_else(|| PathBuf::from(explicit))
        } else {
            PathBuf::from(explicit)
        };
        if literal.is_dir() {
            // A comma can be part of an ordinary directory name. The literal wins.
            push(literal);
        } else {
            // Legacy native history accepted comma-separated OPENCODE_DATA_DIR. Retain
            // it only when every entry is an existing absolute directory. Never use
            // these legacy extra roots to obtain Go credentials.
            let legacy: Vec<_> = explicit.split(',').map(str::trim).map(PathBuf::from).collect();
            if legacy.len() > 1 && legacy.iter().all(|path| path.is_absolute() && path.is_dir()) {
                for path in legacy { push(path); }
            }
        }
    } else if let Some(xdg) = xdg {
        // An explicit XDG root takes precedence; don't look in another profile.
        if !xdg.is_absolute() {
            return Err("OpenCode XDG data directory must be an absolute path");
        }
        push(xdg.join("opencode"));
    } else {
        if let Some(home) = home { push(home.join(".local").join("share").join("opencode")); }
        if let Some(local_data) = local_data { push(local_data.join("opencode")); }
    }

    // These are history-only profile directories, as in the shared Token Speed engine.
    let additional: Vec<_> = additional.unwrap_or_default().split([',', '\n'])
        .map(str::trim).filter(|value| !value.is_empty()).map(PathBuf::from).collect();
    if additional.iter().any(|path| !path.is_absolute()) {
        return Err("OpenCode additional history directories must be absolute paths");
    }
    for path in additional { push(path); }
    Ok(roots)
}

#[cfg(any(windows, test))]
pub(crate) fn windows_opencode_history_inputs_match(
    explicit: &str,
    xdg: &str,
    process_explicit: Option<&str>,
    process_xdg: Option<&str>,
) -> bool {
    let primary = process_explicit.unwrap_or_default().trim();
    explicit == primary && (!primary.is_empty() || xdg == process_xdg.unwrap_or_default().trim())
}

// Unlike the generic plugin listDir, this history-only enumerator propagates
// both opening and per-entry failures instead of yielding a partial listing.
#[cfg(any(windows, test))]
pub(crate) fn windows_opencode_history_list_dir(path: &Path) -> std::io::Result<Vec<String>> {
    let mut names = std::fs::read_dir(path)?
        .map(|entry| {
            entry?.file_name().into_string().map_err(|_| {
                std::io::Error::new(std::io::ErrorKind::InvalidData, "unrepresentable history directory entry")
            })
        })
        .collect::<std::io::Result<Vec<_>>>()?;
    names.sort();
    Ok(names)
}

#[cfg(windows)]
pub(crate) fn windows_opencode_history_dirs_from_inputs(
    explicit: Option<&str>,
    xdg: Option<&str>,
) -> Result<Vec<PathBuf>, &'static str> {
    let xdg = xdg.map(str::trim).filter(|value| !value.is_empty()).map(PathBuf::from);
    let additional = std::env::var("QUOTABAR_OPENCODE_HISTORY_DIRS").ok();
    // Match the plugin host's home expansion, including its Windows fallback.
    let home = dirs::home_dir()
        .or_else(|| std::env::var_os("HOME").map(PathBuf::from))
        .or_else(|| std::env::var_os("USERPROFILE").map(PathBuf::from));
    resolve_windows_opencode_history_dirs(
        explicit, xdg.as_deref(), home.as_deref(),
        dirs::data_local_dir().as_deref(), additional.as_deref(),
    )
}

#[cfg(windows)]
pub(crate) fn windows_opencode_history_dirs() -> Result<Vec<PathBuf>, &'static str> {
    let explicit = std::env::var("OPENCODE_DATA_DIR").ok();
    let xdg = std::env::var("XDG_DATA_HOME").ok();
    windows_opencode_history_dirs_from_inputs(explicit.as_deref(), xdg.as_deref())
}

#[cfg(windows)]
fn opencode_dirs() -> Vec<PathBuf> {
    windows_opencode_history_dirs().unwrap_or_else(|error| {
        log::warn!("[opencode] {error}");
        Vec::new()
    })
}

#[cfg(not(windows))]
fn opencode_dirs() -> Vec<PathBuf> {
    if let Some(dirs) = parse_env_dir_list("OPENCODE_DATA_DIR") {
        return dirs;
    }
    let mut dirs = Vec::new();
    let mut seen = HashSet::new();

    if let Some(xdg) = std::env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
    {
        let p = xdg.join("opencode");
        if p.is_dir() && seen.insert(p.clone()) {
            dirs.push(p);
        }
    }
    if let Some(home) = dirs::home_dir() {
        let p = home.join(".local").join("share").join("opencode");
        if p.is_dir() && seen.insert(p.clone()) {
            dirs.push(p);
        }
    }
    if let Some(local_data) = dirs::data_local_dir() {
        let p = local_data.join("opencode");
        if p.is_dir() && seen.insert(p.clone()) {
            dirs.push(p);
        }
    }
    dirs
}

/// Every `opencode*.db` channel store in the directory (stable `opencode.db`, preview
/// `opencode-next.db`, ...), path-sorted for deterministic reads. All channels union:
/// picking only the default file drops a preview/channel user's history entirely.
fn find_opencode_dbs(dir: &Path) -> Vec<PathBuf> {
    let mut candidates: Vec<PathBuf> = match fs::read_dir(dir) {
        Ok(entries) => entries
            .flatten()
            .map(|e| e.path())
            .filter(|p| {
                p.is_file()
                    && p.file_name()
                        .and_then(|n| n.to_str())
                        .is_some_and(|name| name.starts_with("opencode") && name.ends_with(".db"))
            })
            .collect(),
        Err(_) => Vec::new(),
    };
    candidates.sort();
    candidates.dedup();
    candidates
}

fn parse_opencode_message_json(
    data: &Value,
    fallback_id: Option<&str>,
    fallback_ts: Option<DateTime<Utc>>,
) -> Option<UsageEntry> {
    let tokens_obj = data.get("tokens").and_then(Value::as_object)?;
    let input = json_u64(tokens_obj.get("input"));
    let output = json_u64(tokens_obj.get("output"));
    let reasoning = json_u64(tokens_obj.get("reasoning"));
    let total = json_u64(tokens_obj.get("total"));
    let cache = tokens_obj.get("cache").and_then(Value::as_object);
    let cache_read = cache.map(|c| json_u64(c.get("read"))).unwrap_or(0);
    let cache_write = cache.map(|c| json_u64(c.get("write"))).unwrap_or(0);
    // A provider-reported zero cost is a known cost, not an unknown to re-price.
    let carried_cost = json_non_negative_f64(data.get("cost"));
    let tokens = match build_tokens(input, output, cache_write, cache_read, reasoning, total) {
        Some(tokens) => tokens,
        // Positive reported spend with no token counts is still recorded spend;
        // zero-token zero-cost rows carry nothing and stay dropped.
        None if matches!(carried_cost, Some(cost) if cost > 0.0) => TokenBreakdown {
            input: 0,
            cache_write5m: 0,
            cache_write1h: 0,
            cache_read: 0,
            output: 0,
            is_fast: false,
        },
        None => return None,
    };

    let model = json_non_empty_str(data.get("modelID"))
        .or_else(|| {
            data.get("model").and_then(|m| {
                json_non_empty_str(m.get("modelID")).or_else(|| json_non_empty_str(m.get("id")))
            })
        })
        .unwrap_or_else(|| "unknown".to_string());

    let timestamp = parse_timestamp_value(data.get("time").and_then(|t| t.get("created")))
        .or_else(|| parse_timestamp_value(data.get("createdAt")))
        .or(fallback_ts)?;

    let dedup_id = json_non_empty_str(data.get("id"))
        .or_else(|| fallback_id.map(str::to_string));

    Some(UsageEntry {
        dedup_id,
        timestamp,
        model,
        tokens,
        carried_cost,
        source_id: None,
    })
}

fn opencode_table_exists(conn: &Connection, name: &str) -> rusqlite::Result<bool> {
    conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1)",
        [name],
        |row| row.get(0),
    )
}

fn opencode_column_exists(conn: &Connection, table: &str, column: &str) -> bool {
    // `table` is an internal literal, never user input.
    let Ok(mut stmt) = conn.prepare(&format!("PRAGMA table_info({table})")) else {
        return false;
    };
    let Ok(rows) = stmt.query_map([], |row| row.get::<_, String>(1)) else {
        return false;
    };
    rows.flatten().any(|name| name == column)
}

fn sqlite_id_string(value: &rusqlite::types::Value) -> Option<String> {
    match value {
        rusqlite::types::Value::Text(text) => Some(text.clone()),
        rusqlite::types::Value::Blob(bytes) => Some(String::from_utf8_lossy(bytes).into_owned()),
        rusqlite::types::Value::Integer(number) => Some(number.to_string()),
        rusqlite::types::Value::Real(number) => Some(number.to_string()),
        rusqlite::types::Value::Null => None,
    }
}

fn sqlite_data_string(value: &rusqlite::types::Value) -> Option<String> {
    match value {
        rusqlite::types::Value::Text(text) => Some(text.clone()),
        rusqlite::types::Value::Blob(bytes) => Some(String::from_utf8_lossy(bytes).into_owned()),
        _ => None,
    }
}

fn sqlite_time_created(value: &rusqlite::types::Value) -> Option<DateTime<Utc>> {
    match value {
        rusqlite::types::Value::Integer(number) => epoch_number_to_utc(*number as f64),
        rusqlite::types::Value::Real(number) => epoch_number_to_utc(*number),
        rusqlite::types::Value::Text(text) => text
            .trim()
            .parse::<f64>()
            .ok()
            .and_then(epoch_number_to_utc),
        _ => None,
    }
}

/// Read assistant rows from one OpenCode message table (`message` v1 or `session_message` v2;
/// both are internal literals). Rows are deduplicated against `seen_ids` as they are read, so
/// reading v2 first makes the newer migrated copy win over its v1 duplicate. Deterministically
/// malformed rows (NULL/non-text `data`, invalid JSON) are skipped like invalid JSON always
/// was; only query-step errors mark the read incomplete.
fn read_opencode_table(
    conn: &Connection,
    table: &str,
    assistant_type_column: bool,
    db_path: &Path,
    since: DateTime<Utc>,
    seen_ids: &mut HashSet<String>,
) -> (Vec<UsageEntry>, bool) {
    let has_time_created = opencode_column_exists(conn, table, "time_created");

    // Push the window down using the scale `MAX(time_created)` proves for this table.
    // Sampling the first row is brittle: old databases can begin with legacy low-resolution
    // rows and then append millisecond rows for years. `MAX` reflects current append-only
    // data, and bounds every row: if the maximum is seconds-scaled, no in-window
    // millisecond row can exist (it would exceed the maximum), and vice versa. NULL
    // timestamps are always kept for the JSON-level date filter to judge, since a NULL
    // column can still carry a valid in-window JSON timestamp.
    let since_ms = since.timestamp_millis().saturating_sub(86_400_000);
    let since_seconds = since.timestamp().saturating_sub(86_400);
    let sample_max: Option<i64> = if has_time_created {
        conn.query_row(
            &format!("SELECT MAX(time_created) FROM {table} WHERE time_created IS NOT NULL"),
            [],
            |row| row.get::<_, Option<i64>>(0),
        )
        .ok()
        .flatten()
    } else {
        None
    };

    let mut clauses: Vec<String> = Vec::new();
    let mut params: Vec<i64> = Vec::new();
    if assistant_type_column && opencode_column_exists(conn, table, "type") {
        clauses.push("type = 'assistant'".to_string());
    }
    if has_time_created {
        match sample_max {
            Some(max) if max >= 100_000_000_000 => {
                clauses.push(
                    "(time_created >= ?1 OR (time_created >= ?2 AND time_created < 100000000000) OR time_created IS NULL)"
                        .to_string(),
                );
                params.push(since_ms);
                params.push(since_seconds);
            }
            Some(max) if max >= 1_000_000_000 => {
                clauses.push("(time_created >= ?1 OR time_created IS NULL)".to_string());
                params.push(since_seconds);
            }
            _ => {}
        }
    }

    let time_expr = if has_time_created {
        "time_created"
    } else {
        "NULL"
    };
    let mut sql = format!("SELECT id, data, {time_expr} FROM {table}");
    if !clauses.is_empty() {
        sql.push_str(" WHERE ");
        sql.push_str(&clauses.join(" AND "));
    }

    let Ok(mut stmt) = conn.prepare(&sql) else {
        return (Vec::new(), false);
    };

    let mut entries = Vec::new();
    let mut complete = true;
    let rows = stmt.query_map(rusqlite::params_from_iter(params.iter().copied()), |row| {
        Ok((
            row.get::<_, rusqlite::types::Value>(0)?,
            row.get::<_, rusqlite::types::Value>(1)?,
            row.get::<_, rusqlite::types::Value>(2)?,
        ))
    });
    match rows {
        Ok(rows) => {
            for row in rows {
                let (id_value, data_value, time_value) = match row {
                    Ok(values) => values,
                    Err(_) => {
                        complete = false;
                        continue;
                    }
                };
                let Some(raw_data) = sqlite_data_string(&data_value) else {
                    continue;
                };
                let Ok(val) = serde_json::from_str::<Value>(&raw_data) else {
                    continue;
                };
                let id_string = sqlite_id_string(&id_value);
                let Some(mut entry) = parse_opencode_message_json(
                    &val,
                    id_string.as_deref(),
                    sqlite_time_created(&time_value),
                ) else {
                    continue;
                };
                entry.source_id = Some(db_path.to_string_lossy().into());
                // The column id is the migration identity (and the legacy JSON file stem);
                // fall back to the entry id when the column carries none.
                let dedup_key = id_string.or_else(|| entry.dedup_id.clone());
                if let Some(key) = dedup_key {
                    if !seen_ids.insert(key) {
                        continue;
                    }
                }
                entries.push(entry);
            }
        }
        Err(_) => complete = false,
    }

    (entries, complete)
}

/// Read in-window rows from one OpenCode database, across both message-table layouts.
/// The returned flag is false when the database could not be opened or queried completely,
/// so callers must not persist the resulting rows as a completed scan.
fn read_opencode_db(
    db_path: &Path,
    since: DateTime<Utc>,
    seen_ids: &mut HashSet<String>,
) -> (Vec<UsageEntry>, bool) {
    let Ok(conn) = Connection::open_with_flags(
        db_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    ) else {
        warn_unreadable_usage_file(db_path);
        return (Vec::new(), false);
    };
    let _ = conn.busy_timeout(std::time::Duration::from_millis(500));

    let has_session_message = match opencode_table_exists(&conn, "session_message") {
        Ok(has) => has,
        Err(_) => return (Vec::new(), false),
    };
    let has_message = match opencode_table_exists(&conn, "message") {
        Ok(has) => has,
        Err(_) => return (Vec::new(), false),
    };
    if !has_session_message && !has_message {
        return (Vec::new(), true);
    }

    // v2 first: during migration the newer copy wins (see read_opencode_table).
    let mut entries = Vec::new();
    let mut complete = true;
    if has_session_message {
        let (mut table_entries, table_complete) =
            read_opencode_table(&conn, "session_message", true, db_path, since, seen_ids);
        complete &= table_complete;
        entries.append(&mut table_entries);
    }
    if has_message {
        let (mut table_entries, table_complete) =
            read_opencode_table(&conn, "message", false, db_path, since, seen_ids);
        complete &= table_complete;
        entries.append(&mut table_entries);
    }

    (entries, complete)
}

fn parse_opencode_json_file(path: &Path) -> Vec<UsageEntry> {
    let Ok(bytes) = fs::read(path) else {
        warn_unreadable_usage_file(path);
        return Vec::new();
    };
    let Ok(val) = serde_json::from_slice::<Value>(&bytes) else {
        return Vec::new();
    };
    let stem = path.file_stem().and_then(|s| s.to_str());
    let mut out: Vec<_> = parse_opencode_message_json(&val, stem, Some(file_modified_utc(path)))
        .into_iter()
        .collect();
    assign_entry_source(&mut out, path);
    out
}

fn opencode_wal_path(db_path: &Path) -> PathBuf {
    let mut wal = db_path.as_os_str().to_owned();
    wal.push("-wal");
    PathBuf::from(wal)
}

fn opencode_file_stamp(path: &Path) -> String {
    match fs::metadata(path) {
        Ok(meta) if meta.is_file() => {
            usage_scan_file_token(path, meta.len(), meta.modified().unwrap_or(UNIX_EPOCH))
        }
        Ok(_) => format!("{}:not-a-file", path.to_string_lossy()),
        Err(_) => format!("{}:missing", path.to_string_lossy()),
    }
}

/// Revision token for one OpenCode database: the main file plus its WAL sidecar, where
/// uncheckpointed rows live. Either stamp changing invalidates a cached scan.
fn opencode_db_token(db_path: &Path) -> String {
    format!(
        "db:{}|wal:{}",
        opencode_file_stamp(db_path),
        opencode_file_stamp(&opencode_wal_path(db_path))
    )
}

struct OpenCodeSourceDir {
    db_paths: Vec<PathBuf>,
    // Raw legacy JSON discovery (before DB-ID dedup and the newest-files cap), so the
    // result key covers every file that could contribute to a scan.
    json_files: Vec<DiscoveredFile>,
}

fn discover_opencode_sources(dirs: &[PathBuf]) -> Vec<OpenCodeSourceDir> {
    dirs.iter()
        .map(|dir| {
            let mut json_files = Vec::new();
            collect_files_with_extension(&dir.join("storage").join("message"), "json", &mut json_files);
            OpenCodeSourceDir {
                db_paths: find_opencode_dbs(dir),
                json_files,
            }
        })
        .collect()
}

/// Whole-scan identity for OpenCode: window and local calendar (via
/// `usage_scan_result_key`), pricing revision, each directory's database + WAL stamps,
/// and every in-window legacy JSON file. Sorted so directory-listing order cannot
/// churn the key between otherwise identical scans.
fn opencode_result_key(
    dirs: &[PathBuf],
    sources: &[OpenCodeSourceDir],
    since: DateTime<Utc>,
    pricing: &ModelPricing,
) -> String {
    let mut tokens = Vec::new();
    for (dir, source) in dirs.iter().zip(sources.iter()) {
        if source.db_paths.is_empty() {
            tokens.push(format!("nodb:{}", dir.to_string_lossy()));
        }
        for db_path in &source.db_paths {
            tokens.push(opencode_db_token(db_path));
        }
        for file in &source.json_files {
            if !file_mtime_before(&file.mtime, since) {
                tokens.push(format!(
                    "json:{}",
                    usage_scan_file_token(&file.path, file.size, file.mtime)
                ));
            }
        }
    }
    tokens.sort();
    scan_result_key(since, pricing, tokens.into_iter())
}

pub(crate) fn scan_opencode(
    dirs: &[PathBuf],
    since: DateTime<Utc>,
    pricing: &ModelPricing,
) -> Vec<DailyUsageRow> {
    scan_opencode_with_cache(dirs, since, pricing, &OPENCODE_SCAN_RESULT_CACHE)
}

fn scan_opencode_with_cache(
    dirs: &[PathBuf],
    since: DateTime<Utc>,
    pricing: &ModelPricing,
    result_cache: &Mutex<Option<ScanResultCache>>,
) -> Vec<DailyUsageRow> {
    let sources = discover_opencode_sources(dirs);
    let result_key = opencode_result_key(dirs, &sources, since, pricing);
    if let Some(rows) = ScanResultCache::lookup(result_cache, &result_key) {
        return rows;
    }

    let mut entries = Vec::new();
    let mut db_seen_ids = HashSet::new();
    let mut complete = true;
    let mut json_files = Vec::new();

    for source in &sources {
        for db_path in &source.db_paths {
            let (db_entries, db_complete) = read_opencode_db(db_path, since, &mut db_seen_ids);
            complete &= db_complete;
            entries.extend(db_entries);
        }

        let mut files = source.json_files.clone();
        if !db_seen_ids.is_empty() {
            files.retain(|f| {
                f.path
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .is_none_or(|stem| !db_seen_ids.contains(stem))
            });
        }
        cap_log_files_by_mtime(&mut files, |f| f.mtime, |f| f.size);
        json_files.extend(files.into_iter().filter(|file| !file_mtime_before(&file.mtime, since)));
    }

    let mut guard = OPENCODE_JSON_CACHE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let cache = guard.get_or_insert_with(|| UsageFileCache::with_heap_bytes(UsageEntry::heap_bytes));
    let mut scanned_paths = HashSet::new();
    for file in &json_files {
        scanned_paths.insert(file.path.to_string_lossy().to_string());
        let cached = cache.get_or_parse(&file.path, file.size, file.mtime, || {
            parse_opencode_json_file(&file.path)
        });
        entries.extend(cached.iter().cloned());
    }
    cache.finish_scan(
        &scanned_paths,
        |mtime| !file_mtime_before(mtime, since),
        USAGE_FILE_CACHE_MAX_FILES,
    );
    drop(guard);

    let rows = aggregate_entries(&entries, since, pricing);
    // Persist only a complete scan whose sources still match the identity captured
    // before reading: an unreadable database or a source that changed mid-scan must
    // be retried next time rather than memoised.
    if complete {
        let fresh_sources = discover_opencode_sources(dirs);
        if opencode_result_key(dirs, &fresh_sources, since, pricing) == result_key {
            ScanResultCache::store(result_cache, result_key, &rows);
        }
    }
    rows
}

// ---------------------------------------------------------------------------
// 2. Amp scanner (~/.local/share/amp/threads/**/*.json)
// ---------------------------------------------------------------------------

fn amp_dirs() -> Vec<PathBuf> {
    if let Some(dirs) = parse_env_dir_list("AMP_DATA_DIR") {
        return dirs;
    }
    let mut dirs = Vec::new();
    let mut seen = HashSet::new();
    if let Some(home) = dirs::home_dir() {
        let p = home.join(".local").join("share").join("amp");
        if p.is_dir() && seen.insert(p.clone()) {
            dirs.push(p);
        }
    }
    if let Some(local_data) = dirs::data_local_dir() {
        let p = local_data.join("amp");
        if p.is_dir() && seen.insert(p.clone()) {
            dirs.push(p);
        }
    }
    dirs
}

fn parse_amp_thread_file(path: &Path) -> Vec<UsageEntry> {
    let Ok(bytes) = fs::read(path) else {
        warn_unreadable_usage_file(path);
        return Vec::new();
    };
    let Ok(root) = serde_json::from_slice::<Value>(&bytes) else {
        return Vec::new();
    };
    let Some(thread_id) = json_non_empty_str(root.get("id")) else {
        return Vec::new();
    };

    let messages = root
        .get("messages")
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or(&[]);

    // Map assistant messageId -> (cacheCreationInputTokens, cacheReadInputTokens)
    let mut cache_by_msg_id: HashMap<i64, (u64, u64)> = HashMap::new();
    for msg in messages {
        if msg.get("role").and_then(Value::as_str) != Some("assistant") {
            continue;
        }
        let Some(msg_id) = msg.get("messageId").and_then(Value::as_i64) else {
            continue;
        };
        let Some(usage) = msg.get("usage") else {
            continue;
        };
        let cw = json_u64(usage.get("cacheCreationInputTokens"));
        let cr = json_u64(usage.get("cacheReadInputTokens"));
        if cw > 0 || cr > 0 {
            cache_by_msg_id.insert(msg_id, (cw, cr));
        }
    }

    if let Some(events) = root
        .get("usageLedger")
        .and_then(|l| l.get("events"))
        .and_then(Value::as_array)
    {
        let mut out = Vec::new();
        for event in events {
            let Some(ts) = parse_timestamp_value(event.get("timestamp")) else {
                continue;
            };
            let Some(model) = json_non_empty_str(event.get("model")) else {
                continue;
            };
            let Some(tokens_val) = event.get("tokens") else {
                continue;
            };
            let (cw, cr) = event
                .get("toMessageId")
                .and_then(Value::as_i64)
                .and_then(|id| cache_by_msg_id.get(&id).copied())
                .unwrap_or((0, 0));
            let input = json_u64(tokens_val.get("input"));
            let output = json_u64(tokens_val.get("output"));
            let total = json_u64(tokens_val.get("total"));
            let Some(tokens) = build_tokens(input, output, cw, cr, 0, total) else {
                continue;
            };
            let dedup_id = json_non_empty_str(event.get("id"))
                .map(|eid| format!("{thread_id}:{eid}"));
            out.push(UsageEntry {
                dedup_id,
                timestamp: ts,
                model,
                tokens,
                carried_cost: None,
                source_id: None,
            });
        }
        assign_entry_source(&mut out, path);
        return out;
    }

    // Fallback: assistant message usage blocks
    let mut out = Vec::new();
    for msg in messages {
        if msg.get("role").and_then(Value::as_str) != Some("assistant") {
            continue;
        }
        let Some(usage) = msg.get("usage") else {
            continue;
        };
        let Some(ts) = parse_timestamp_value(usage.get("timestamp"))
            .or_else(|| parse_timestamp_value(msg.get("timestamp")))
        else {
            continue;
        };
        let model = json_non_empty_str(usage.get("model"))
            .or_else(|| json_non_empty_str(msg.get("model")))
            .unwrap_or_else(|| "unknown".to_string());
        let input = json_u64(usage.get("inputTokens"));
        let output = json_u64(usage.get("outputTokens"));
        let cw = json_u64(usage.get("cacheCreationInputTokens"));
        let cr = json_u64(usage.get("cacheReadInputTokens"));
        let total = json_u64(usage.get("totalTokens"));
        let Some(tokens) = build_tokens(input, output, cw, cr, 0, total) else {
            continue;
        };
        let dedup_id = msg
            .get("messageId")
            .and_then(Value::as_i64)
            .map(|id| format!("{thread_id}:msg:{id}"));
        out.push(UsageEntry {
            dedup_id,
            timestamp: ts,
            model,
            tokens,
            carried_cost: None,
            source_id: None,
        });
    }
    assign_entry_source(&mut out, path);
    out
}

pub(crate) fn scan_amp(
    dirs: &[PathBuf],
    since: DateTime<Utc>,
    pricing: &ModelPricing,
) -> Vec<DailyUsageRow> {
    let mut files = Vec::new();
    for dir in dirs {
        collect_files_with_extension(&dir.join("threads"), "json", &mut files);
    }
    cap_log_files_by_mtime(&mut files, |f| f.mtime, |f| f.size);

    let result_key = scan_result_key(
        since,
        pricing,
        files.iter().filter(|file| !file_mtime_before(&file.mtime, since)).map(|file| {
            usage_scan_file_token(&file.path, file.size, file.mtime)
        }),
    );
    if let Some(rows) = ScanResultCache::lookup(&AMP_SCAN_RESULT_CACHE, &result_key) {
        return rows;
    }

    let mut cached_entry_files = Vec::new();
    let mut guard = AMP_THREAD_CACHE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let cache = guard.get_or_insert_with(|| UsageFileCache::with_heap_bytes(UsageEntry::heap_bytes));
    let mut scanned_paths = HashSet::new();
    for file in &files {
        if file_mtime_before(&file.mtime, since) {
            continue;
        }
        scanned_paths.insert(file.path.to_string_lossy().to_string());
        let cached = cache.get_or_parse(&file.path, file.size, file.mtime, || {
            parse_amp_thread_file(&file.path)
        });
        cached_entry_files.push(cached);
    }
    cache.finish_scan(
        &scanned_paths,
        |mtime| !file_mtime_before(mtime, since),
        USAGE_FILE_CACHE_MAX_FILES,
    );
    drop(guard);
    let rows = aggregate_entries(
        cached_entry_files.iter().flat_map(|entries| entries.iter()),
        since,
        pricing,
    );
    ScanResultCache::store(&AMP_SCAN_RESULT_CACHE, result_key, &rows);
    rows
}

// ---------------------------------------------------------------------------
// 3. Kimi scanner (~/.kimi or ~/.kimi-code sessions/**/wire.jsonl)
// ---------------------------------------------------------------------------

fn kimi_dirs() -> Vec<PathBuf> {
    if let Some(dirs) = parse_env_dir_list("KIMI_DATA_DIR") {
        return dirs;
    }
    let mut dirs = Vec::new();
    let mut seen = HashSet::new();
    // The CLI's own override moves its sessions; history from the default folders still counts.
    let configured = std::env::var("KIMI_CODE_HOME").unwrap_or_default();
    if !configured.trim().is_empty() {
        let p = expand_tilde(configured.trim());
        if p.is_dir() && seen.insert(p.clone()) {
            dirs.push(p);
        }
    }
    if let Some(home) = dirs::home_dir() {
        for name in [".kimi", ".kimi-code"] {
            let p = home.join(name);
            if p.is_dir() && seen.insert(p.clone()) {
                dirs.push(p);
            }
        }
    }
    dirs
}

fn is_kimi_wire_file(sessions_dir: &Path, file_path: &Path) -> bool {
    if file_path.file_name().and_then(|n| n.to_str()) != Some("wire.jsonl") {
        return false;
    }
    let Ok(rel) = file_path.strip_prefix(sessions_dir) else {
        return false;
    };
    let count = rel
        .components()
        .filter(|c| matches!(c, Component::Normal(_)))
        .count();
    // Old: sessions/<group>/<session>/wire.jsonl (3)
    // New: sessions/<workspace>/<session>/agents/<agent>/wire.jsonl (5)
    matches!(count, 3 | 5)
}

fn read_kimi_config_model(kimi_root: &Path) -> String {
    let Ok(text) = fs::read_to_string(kimi_root.join("config.json")) else {
        return KIMI_DEFAULT_MODEL.to_string();
    };
    let Ok(val) = serde_json::from_str::<Value>(&text) else {
        return KIMI_DEFAULT_MODEL.to_string();
    };
    json_non_empty_str(val.get("model")).unwrap_or_else(|| KIMI_DEFAULT_MODEL.to_string())
}

fn parse_kimi_wire_file(path: &Path, default_model: &str) -> Vec<UsageEntry> {
    let Ok(file) = fs::File::open(path) else {
        warn_unreadable_usage_file(path);
        return Vec::new();
    };
    let fallback_ts = file_modified_utc(path);
    let reader = BufReader::new(file);
    let mut out = Vec::new();

    let _ = for_each_line(reader, |line| {
        if !contains_bytes(line, br#""token_usage""#) && !contains_bytes(line, br#""usage.record""#) {
            return;
        }
        let Ok(val) = serde_json::from_slice::<Value>(line) else {
            return;
        };
        let line_type = val.get("type").and_then(Value::as_str);

        if line_type == Some("usage.record") {
            // New Kimi Code format: only aggregate turn-level records (session records are cumulative).
            if val.get("usageScope").and_then(Value::as_str) != Some("turn") {
                return;
            }
            let Some(usage) = val.get("usage") else {
                return;
            };
            let input = json_u64(usage.get("inputOther"));
            let output = json_u64(usage.get("output"));
            let cw = json_u64(usage.get("inputCacheCreation"));
            let cr = json_u64(usage.get("inputCacheRead"));
            let Some(tokens) = build_tokens(input, output, cw, cr, 0, 0) else {
                return;
            };
            let ts = parse_timestamp_value(val.get("time")).unwrap_or(fallback_ts);
            let raw_model = json_non_empty_str(val.get("model"))
                .unwrap_or_else(|| default_model.to_string());
            let model = raw_model
                .strip_prefix("kimi-code/")
                .unwrap_or(&raw_model)
                .to_string();
            out.push(UsageEntry {
                dedup_id: None,
                timestamp: ts,
                model,
                tokens,
                carried_cost: None,
                source_id: None,
            });
            return;
        }

        if line_type == Some("metadata") {
            return;
        }

        // Old Kimi format: message.payload.token_usage
        let Some(payload) = val.get("message").and_then(|m| m.get("payload")) else {
            return;
        };
        let Some(usage) = payload.get("token_usage") else {
            return;
        };
        let input = json_u64(usage.get("input_other"));
        let output = json_u64(usage.get("output"));
        let cw = json_u64(usage.get("input_cache_creation"));
        let cr = json_u64(usage.get("input_cache_read"));
        let total = json_u64(usage.get("total"));
        let Some(tokens) = build_tokens(input, output, cw, cr, 0, total) else {
            return;
        };
        let ts = parse_timestamp_value(val.get("timestamp")).unwrap_or(fallback_ts);
        let dedup_id = json_non_empty_str(payload.get("message_id"));
        out.push(UsageEntry {
            dedup_id,
            timestamp: ts,
            model: default_model.to_string(),
            tokens,
            carried_cost: None,
            source_id: None,
        });
    });
    assign_entry_source(&mut out, path);
    out
}

pub(crate) fn scan_kimi(
    dirs: &[PathBuf],
    since: DateTime<Utc>,
    pricing: &ModelPricing,
) -> Vec<DailyUsageRow> {
    let mut files_with_model: Vec<(DiscoveredFile, String)> = Vec::new();
    for root in dirs {
        let default_model = read_kimi_config_model(root);
        let sessions_dir = root.join("sessions");
        let mut candidates = Vec::new();
        collect_files_with_extension(&sessions_dir, "jsonl", &mut candidates);
        for f in candidates {
            if is_kimi_wire_file(&sessions_dir, &f.path) {
                files_with_model.push((f, default_model.clone()));
            }
        }
    }
    cap_log_files_by_mtime(&mut files_with_model, |x| x.0.mtime, |x| x.0.size);

    let result_key = scan_result_key(
        since,
        pricing,
        files_with_model
            .iter()
            .filter(|(file, _)| !file_mtime_before(&file.mtime, since))
            .map(|(file, default_model)| format!(
                "{}=>{}",
                usage_scan_file_token(&file.path, file.size, file.mtime),
                default_model
            )),
    );
    if let Some(rows) = ScanResultCache::lookup(&KIMI_SCAN_RESULT_CACHE, &result_key) {
        return rows;
    }

    let mut cached_entry_files = Vec::new();
    let mut guard = KIMI_WIRE_CACHE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let cache = guard.get_or_insert_with(|| UsageFileCache::with_heap_bytes(UsageEntry::heap_bytes));
    let mut scanned_keys = HashSet::new();
    for (file, default_model) in &files_with_model {
        if file_mtime_before(&file.mtime, since) {
            continue;
        }
        let key = format!("{}\u{1f}{}", file.path.to_string_lossy(), default_model);
        scanned_keys.insert(key.clone());
        let cached = cache.get_or_parse_with_key(key, &file.path, file.size, file.mtime, || {
            parse_kimi_wire_file(&file.path, default_model)
        });
        cached_entry_files.push(cached);
    }
    cache.finish_scan(
        &scanned_keys,
        |mtime| !file_mtime_before(mtime, since),
        USAGE_FILE_CACHE_MAX_FILES,
    );
    drop(guard);
    let rows = aggregate_entries(
        cached_entry_files.iter().flat_map(|entries| entries.iter()),
        since,
        pricing,
    );
    ScanResultCache::store(&KIMI_SCAN_RESULT_CACHE, result_key, &rows);
    rows
}

// ---------------------------------------------------------------------------
// 4. GitHub Copilot scanner (~/.copilot/session-state/*/events.jsonl + otel/*.jsonl)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct CopilotSources {
    pub session_files: Vec<DiscoveredFile>,
    pub otel_files: Vec<DiscoveredFile>,
}

fn copilot_sources() -> CopilotSources {
    let root = std::env::var("COPILOT_HOME")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .map(|s| expand_tilde(&s))
        .or_else(|| dirs::home_dir().map(|h| h.join(".copilot")));

    let mut session_files = Vec::new();
    let mut otel_files = Vec::new();
    let mut seen_otel = HashSet::new();

    if let Some(root) = root {
        let session_state = root.join("session-state");
        if let Ok(entries) = fs::read_dir(&session_state) {
            for entry in entries.flatten() {
                if !entry.file_type().is_ok_and(|ft| ft.is_dir()) {
                    continue;
                }
                let events = entry.path().join("events.jsonl");
                if events.is_file() {
                    if let Ok(meta) = fs::metadata(&events) {
                        session_files.push(DiscoveredFile {
                            path: events,
                            size: meta.len(),
                            mtime: meta.modified().unwrap_or(UNIX_EPOCH),
                        });
                    }
                }
            }
        }

        let otel_dir = root.join("otel");
        if otel_dir.is_dir() {
            let mut found = Vec::new();
            collect_files_with_extension(&otel_dir, "jsonl", &mut found);
            for f in found {
                if seen_otel.insert(f.path.clone()) {
                    otel_files.push(f);
                }
            }
        }
    }

    if let Ok(raw) = std::env::var("COPILOT_OTEL_FILE_EXPORTER_PATH") {
        let trimmed = raw.trim();
        if !trimmed.is_empty() {
            let p = expand_tilde(trimmed);
            if p.is_file() && seen_otel.insert(p.clone()) {
                if let Ok(meta) = fs::metadata(&p) {
                    otel_files.push(DiscoveredFile {
                        path: p,
                        size: meta.len(),
                        mtime: meta.modified().unwrap_or(UNIX_EPOCH),
                    });
                }
            }
        }
    }

    cap_log_files_by_mtime(&mut session_files, |f| f.mtime, |f| f.size);
    cap_log_files_by_mtime(&mut otel_files, |f| f.mtime, |f| f.size);
    CopilotSources {
        session_files,
        otel_files,
    }
}

#[derive(Clone)]
struct CopilotSessionParsed {
    session_id: String,
    usage_records: Vec<UsageEntry>,
    response_ids: HashSet<String>,
    service_request_ids: HashSet<String>,
    /// Latest `session.shutdown` timestamp and entries (cumulative per model).
    latest_shutdown: Option<(DateTime<Utc>, Vec<UsageEntry>)>,
}

impl CopilotSessionParsed {
    fn heap_bytes(&self) -> usize {
        fn usage_bytes(rows: &Vec<UsageEntry>) -> usize {
            rows.capacity() * std::mem::size_of::<UsageEntry>()
                + rows.iter().map(UsageEntry::heap_bytes).sum::<usize>()
        }

        fn id_bytes(ids: &HashSet<String>) -> usize {
            ids.capacity() * std::mem::size_of::<String>()
                + ids.iter().map(String::capacity).sum::<usize>()
        }

        self.session_id.capacity()
            + usage_bytes(&self.usage_records)
            + id_bytes(&self.response_ids)
            + id_bytes(&self.service_request_ids)
            + self.latest_shutdown.as_ref().map_or(0, |(_, rows)| usage_bytes(rows))
    }
}

fn parse_copilot_session_file(path: &Path) -> CopilotSessionParsed {
    let default_session_id = path
        .parent()
        .and_then(|p| p.file_name())
        .and_then(|n| n.to_str())
        .unwrap_or("copilot-session")
        .to_string();

    let mut parsed = CopilotSessionParsed {
        session_id: default_session_id,
        usage_records: Vec::new(),
        response_ids: HashSet::new(),
        service_request_ids: HashSet::new(),
        latest_shutdown: None,
    };

    let Ok(file) = fs::File::open(path) else {
        warn_unreadable_usage_file(path);
        return parsed;
    };
    let reader = BufReader::new(file);

    let _ = for_each_line(reader, |line| {
        if !contains_bytes(line, br#""session."#) {
            return;
        }
        let Ok(val) = serde_json::from_slice::<Value>(line) else {
            return;
        };
        let Some(event_type) = val.get("type").and_then(Value::as_str) else {
            return;
        };
        let data = val.get("data");

        match event_type {
            "session.start" => {
                if let Some(sid) = json_non_empty_str(data.and_then(|d| d.get("sessionId"))) {
                    parsed.session_id = sid;
                }
            }
            "session.usage_record" => {
                let Some(ts) = parse_timestamp_value(val.get("timestamp")) else {
                    return;
                };
                let Some(usage) = data.and_then(|d| d.get("usage")) else {
                    return;
                };
                let model = json_non_empty_str(usage.get("model"))
                    .unwrap_or_else(|| "unknown".to_string());
                let input = json_u64(usage.get("inputTokens"));
                let output = json_u64(usage.get("outputTokens"));
                let cr = json_u64(usage.get("cacheReadTokens"));
                let cw = json_u64(usage.get("cacheWriteTokens"));
                let reasoning = json_u64(usage.get("reasoningTokens"));
                let Some(tokens) = build_tokens(input, output, cw, cr, reasoning, 0) else {
                    return;
                };

                if let Some(rid) = json_non_empty_str(usage.get("apiCallId")) {
                    parsed.response_ids.insert(rid);
                }
                if let Some(srid) = json_non_empty_str(usage.get("serviceRequestId")) {
                    parsed.service_request_ids.insert(srid);
                }

                let dedup_id = json_non_empty_str(
                    usage.get("accounting").and_then(|a| a.get("usageId")),
                )
                .or_else(|| json_non_empty_str(usage.get("apiCallId")))
                .or_else(|| json_non_empty_str(val.get("id")));

                parsed.usage_records.push(UsageEntry {
                    dedup_id: dedup_id.map(|id| format!("copilot:rec:{id}")),
                    timestamp: ts,
                    model,
                    tokens,
                    carried_cost: None,
                    source_id: None,
                });
            }
            "session.shutdown" => {
                let Some(ts) = parse_timestamp_value(val.get("timestamp")) else {
                    return;
                };
                let Some(metrics) = data
                    .and_then(|d| d.get("modelMetrics"))
                    .and_then(Value::as_object)
                else {
                    return;
                };
                let mut shutdown_entries = Vec::new();
                for (model_name, metric_val) in metrics {
                    let Some(usage) = metric_val.get("usage") else {
                        continue;
                    };
                    let input = json_u64(usage.get("inputTokens"));
                    let output = json_u64(usage.get("outputTokens"));
                    let cr = json_u64(usage.get("cacheReadTokens"));
                    let cw = json_u64(usage.get("cacheWriteTokens"));
                    let reasoning = json_u64(usage.get("reasoningTokens"));
                    let Some(tokens) = build_tokens(input, output, cw, cr, reasoning, 0) else {
                        continue;
                    };
                    shutdown_entries.push(UsageEntry {
                        dedup_id: None,
                        timestamp: ts,
                        model: model_name.clone(),
                        tokens,
                        carried_cost: None,
                        source_id: None,
                    });
                }
                if !shutdown_entries.is_empty() {
                    let replace = parsed
                        .latest_shutdown
                        .as_ref()
                        .is_none_or(|(prev_ts, _)| ts >= *prev_ts);
                    if replace {
                        parsed.latest_shutdown = Some((ts, shutdown_entries));
                    }
                }
            }
            _ => {}
        }
    });

    let source: std::sync::Arc<str> = path.to_string_lossy().into();
    for entry in &mut parsed.usage_records {
        entry.source_id = Some(source.clone());
    }
    if let Some((_, entries)) = &mut parsed.latest_shutdown {
        for entry in entries {
            entry.source_id = Some(source.clone());
        }
    }
    parsed
}

#[derive(Clone)]
struct CopilotOtelCandidate {
    entry: UsageEntry,
    response_id: Option<String>,
    service_request_id: Option<String>,
    conversation_id: Option<String>,
}

impl CopilotOtelCandidate {
    fn heap_bytes(&self) -> usize {
        self.entry.heap_bytes()
            + self.response_id.as_ref().map_or(0, String::capacity)
            + self.service_request_id.as_ref().map_or(0, String::capacity)
            + self.conversation_id.as_ref().map_or(0, String::capacity)
    }
}

fn parse_copilot_otel_file(path: &Path) -> Vec<CopilotOtelCandidate> {
    let Ok(file) = fs::File::open(path) else {
        warn_unreadable_usage_file(path);
        return Vec::new();
    };
    let reader = BufReader::new(file);
    let mut out = Vec::new();

    let _ = for_each_line(reader, |line| {
        if !contains_bytes(line, b"gen_ai.usage.") {
            return;
        }
        let Ok(val) = serde_json::from_slice::<Value>(line) else {
            return;
        };
        let Some(attrs) = val.get("attributes").and_then(Value::as_object) else {
            return;
        };
        if attrs
            .get("gen_ai.operation.name")
            .and_then(Value::as_str)
            .is_some_and(|op| op != "chat")
        {
            return;
        }

        let response_id = json_non_empty_str(attrs.get("gen_ai.response.id"));
        let service_request_id =
            json_non_empty_str(attrs.get("github.copilot.service_request_id"));
        let conversation_id = json_non_empty_str(attrs.get("gen_ai.conversation.id"));

        let Some(ts) = parse_timestamp_value(val.get("endTime"))
            .or_else(|| parse_timestamp_value(val.get("startTime")))
            .or_else(|| parse_timestamp_value(val.get("timestamp")))
            .or_else(|| parse_timestamp_value(val.get("time")))
            .or_else(|| parse_timestamp_value(val.get("hrTime")))
            .or_else(|| parse_timestamp_value(val.get("_hrTime")))
            .or_else(|| parse_timestamp_value(val.get("timeUnixNano")))
        else {
            return;
        };

        let model = json_non_empty_str(attrs.get("gen_ai.response.model"))
            .or_else(|| json_non_empty_str(attrs.get("gen_ai.request.model")))
            .unwrap_or_else(|| "unknown".to_string());
        let input = json_u64(attrs.get("gen_ai.usage.input_tokens"));
        let output = json_u64(attrs.get("gen_ai.usage.output_tokens"));
        let cr = json_u64(attrs.get("gen_ai.usage.cache_read.input_tokens"))
            .max(json_u64(attrs.get("gen_ai.usage.cache_read_input_tokens")));
        let cw = json_u64(attrs.get("gen_ai.usage.cache_creation.input_tokens"))
            .max(json_u64(attrs.get("gen_ai.usage.cache_creation_input_tokens")));
        let reasoning = json_u64(attrs.get("gen_ai.usage.reasoning_tokens"));
        let Some(tokens) = build_tokens(input, output, cw, cr, reasoning, 0) else {
            return;
        };

        let dedup_id = response_id
            .clone()
            .or_else(|| json_non_empty_str(val.get("spanId")))
            .map(|id| format!("copilot:otel:{id}"));

        out.push(CopilotOtelCandidate {
            entry: UsageEntry {
                dedup_id,
                timestamp: ts,
                model,
                tokens,
                carried_cost: None,
                source_id: None,
            },
            response_id,
            service_request_id,
            conversation_id,
        });
    });
    for candidate in &mut out {
        candidate.entry.source_id = Some(path.to_string_lossy().into());
    }
    out
}

pub(crate) fn scan_copilot(
    sources: &CopilotSources,
    since: DateTime<Utc>,
    pricing: &ModelPricing,
) -> Vec<DailyUsageRow> {
    let result_key = scan_result_key(
        since,
        pricing,
        sources
            .session_files
            .iter()
            .filter(|file| !file_mtime_before(&file.mtime, since))
            .map(|file| format!("s:{}", usage_scan_file_token(&file.path, file.size, file.mtime)))
            .chain(
                sources
                    .otel_files
                    .iter()
                    .filter(|file| !file_mtime_before(&file.mtime, since))
                    .map(|file| format!("o:{}", usage_scan_file_token(&file.path, file.size, file.mtime))),
            ),
    );
    if let Some(rows) = ScanResultCache::lookup(&COPILOT_SCAN_RESULT_CACHE, &result_key) {
        return rows;
    }

    let mut session_entry_files = Vec::new();
    let mut covered_response_ids = HashSet::new();
    let mut covered_service_request_ids = HashSet::new();
    let mut shutdown_cutoffs: HashMap<String, DateTime<Utc>> = HashMap::new();

    let mut session_guard = COPILOT_SESSION_CACHE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let session_cache = session_guard.get_or_insert_with(|| UsageFileCache::with_heap_bytes(CopilotSessionParsed::heap_bytes));
    let mut scanned_sessions = HashSet::new();
    for file in &sources.session_files {
        if file_mtime_before(&file.mtime, since) {
            continue;
        }
        scanned_sessions.insert(file.path.to_string_lossy().to_string());
        let parsed_file = session_cache.get_or_parse(&file.path, file.size, file.mtime, || {
            vec![parse_copilot_session_file(&file.path)]
        });
        let parsed = &parsed_file[0];
        covered_response_ids.extend(parsed.response_ids.iter().cloned());
        covered_service_request_ids.extend(parsed.service_request_ids.iter().cloned());

        if parsed.usage_records.is_empty() {
            if let Some((shutdown_ts, _)) = &parsed.latest_shutdown {
                shutdown_cutoffs
                    .entry(parsed.session_id.clone())
                    .and_modify(|prev| {
                        if *shutdown_ts > *prev {
                            *prev = *shutdown_ts;
                        }
                    })
                    .or_insert(*shutdown_ts);
            }
        }
        session_entry_files.push(parsed_file);
    }
    session_cache.finish_scan(
        &scanned_sessions,
        |mtime| !file_mtime_before(mtime, since),
        USAGE_FILE_CACHE_MAX_FILES,
    );
    drop(session_guard);

    let mut otel_entry_files = Vec::new();
    let mut otel_guard = COPILOT_OTEL_CACHE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let otel_cache = otel_guard.get_or_insert_with(|| UsageFileCache::with_heap_bytes(CopilotOtelCandidate::heap_bytes));
    let mut scanned_otel = HashSet::new();
    for file in &sources.otel_files {
        if file_mtime_before(&file.mtime, since) {
            continue;
        }
        scanned_otel.insert(file.path.to_string_lossy().to_string());
        let candidates = otel_cache.get_or_parse(&file.path, file.size, file.mtime, || {
            parse_copilot_otel_file(&file.path)
        });
        otel_entry_files.push(candidates);
    }
    otel_cache.finish_scan(
        &scanned_otel,
        |mtime| !file_mtime_before(mtime, since),
        USAGE_FILE_CACHE_MAX_FILES,
    );
    drop(otel_guard);

    let session_entries = session_entry_files.iter().flat_map(|parsed| {
        let parsed = &parsed[0];
        let entries: &[UsageEntry] = if !parsed.usage_records.is_empty() {
            &parsed.usage_records
        } else {
            parsed
                .latest_shutdown
                .as_ref()
                .map(|(_, entries)| entries.as_slice())
                .unwrap_or(&[])
        };
        entries.iter()
    });
    let otel_entries = otel_entry_files
        .iter()
        .flat_map(|candidates| candidates.iter())
        .filter_map(|candidate| {
            if candidate
                .response_id
                .as_ref()
                .is_some_and(|rid| covered_response_ids.contains(rid))
                || candidate
                    .service_request_id
                    .as_ref()
                    .is_some_and(|srid| covered_service_request_ids.contains(srid))
                || candidate
                    .conversation_id
                    .as_ref()
                    .and_then(|conv_id| shutdown_cutoffs.get(conv_id))
                    .is_some_and(|cutoff| candidate.entry.timestamp <= *cutoff)
            {
                return None;
            }
            Some(&candidate.entry)
        });
    let rows = aggregate_entries(session_entries.chain(otel_entries), since, pricing);
    ScanResultCache::store(&COPILOT_SCAN_RESULT_CACHE, result_key, &rows);
    rows
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    fn temp_dir(label: &str) -> PathBuf {
        static COUNTER: AtomicU64 = AtomicU64::new(0);
        let n = COUNTER.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "quotabar-cli-scanner-{label}-{}-{n}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("create temp dir");
        dir
    }

    #[test]
    fn windows_opencode_history_roots_preserve_explicit_precedence() {
        let root = temp_dir("opencode-windows-roots");
        let home = root.join("Home");
        let local_data = root.join("Local Data");
        let xdg = root.join("XDG");
        let primary = root.join("Primary, Profile");
        let extra = root.join("Extra Profile");
        let home_history = home.join(".local").join("share").join("opencode");
        let local_history = local_data.join("opencode");
        let xdg_history = xdg.join("opencode");
        for path in [&home_history, &local_history, &xdg_history, &primary, &extra] {
            fs::create_dir_all(path).unwrap();
        }
        let extra_text = extra.to_str().unwrap();
        assert_eq!(
            resolve_windows_opencode_history_dirs(
                None, None, Some(&home), Some(&local_data), Some(extra_text),
            ).unwrap(),
            vec![home_history, local_history, extra.clone()],
        );
        assert_eq!(
            resolve_windows_opencode_history_dirs(
                None, Some(&xdg), Some(&home), Some(&local_data), Some(extra_text),
            ).unwrap(),
            vec![xdg_history, extra.clone()],
        );
        assert_eq!(
            resolve_windows_opencode_history_dirs(
                primary.to_str(), Some(&xdg), Some(&home), Some(&local_data), Some(extra_text),
            ).unwrap(),
            vec![primary.clone(), extra.clone()],
        );
        assert_eq!(
            resolve_windows_opencode_history_dirs(
                root.join("missing").to_str(), None, Some(&home), Some(&local_data), Some(extra_text),
            ).unwrap(),
            vec![extra],
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn windows_opencode_history_roots_keep_safe_legacy_list_and_reject_relative_extras() {
        let root = temp_dir("opencode-windows-legacy");
        let first = root.join("first");
        let second = root.join("second");
        fs::create_dir_all(&first).unwrap();
        fs::create_dir_all(&second).unwrap();
        let legacy = format!("{},{}", first.display(), second.display());
        let extra = format!("{}\n{}", first.display(), second.display());
        assert_eq!(
            resolve_windows_opencode_history_dirs(
                Some(&legacy), None, None, None, Some(&extra),
            ).unwrap(),
            vec![first.clone(), second.clone()],
        );
        let missing = format!("{},{}", first.display(), root.join("missing").display());
        assert!(resolve_windows_opencode_history_dirs(
            Some(&missing), None, None, None, None,
        ).unwrap().is_empty());
        assert!(resolve_windows_opencode_history_dirs(
            first.to_str(), None, None, None, Some("relative"),
        ).is_err());
        assert!(resolve_windows_opencode_history_dirs(
            None, Some(Path::new("relative-xdg")), None, None, Some(&extra),
        ).is_err());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn windows_opencode_history_listing_rejects_missing_or_unreadable_roots() {
        let root = temp_dir("opencode-windows-listing");
        let existing = root.join("existing");
        fs::create_dir_all(&existing).unwrap();
        fs::write(existing.join("opencode-next.db"), b"fixture").unwrap();
        fs::write(existing.join("opencode.db"), b"fixture").unwrap();
        assert_eq!(windows_opencode_history_list_dir(&existing).unwrap(), vec!["opencode-next.db", "opencode.db"]);
        assert!(windows_opencode_history_list_dir(&existing.join("opencode.db")).is_err());
        fs::remove_dir_all(&existing).unwrap();
        assert!(windows_opencode_history_list_dir(&existing).is_err());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn windows_opencode_history_rejects_conflicting_shell_and_process_roots() {
        assert!(windows_opencode_history_inputs_match("C:/Data", "", Some(" C:/Data "), None));
        assert!(!windows_opencode_history_inputs_match("D:/ShellOnly", "", Some("C:/Process"), None));
        assert!(!windows_opencode_history_inputs_match("D:/ShellOnly", "", None, None));
        assert!(!windows_opencode_history_inputs_match("", "D:/ShellXdg", None, Some("C:/ProcessXdg")));
        assert!(windows_opencode_history_inputs_match("C:/Data", "D:/UnusedXdg", Some("C:/Data"), None));
    }

    #[test]
    fn maps_supported_plugin_ids_including_multi_account_instances() {
        assert_eq!(
            LocalCliProvider::from_plugin_id("opencode"),
            Some(LocalCliProvider::OpenCode)
        );
        assert_eq!(
            LocalCliProvider::from_plugin_id("opencode-go"),
            Some(LocalCliProvider::OpenCode)
        );
        assert_eq!(
            LocalCliProvider::from_plugin_id("opencode-go:work"),
            Some(LocalCliProvider::OpenCode)
        );
        assert_eq!(
            LocalCliProvider::from_plugin_id("amp"),
            Some(LocalCliProvider::Amp)
        );
        assert_eq!(
            LocalCliProvider::from_plugin_id("kimi:personal"),
            Some(LocalCliProvider::Kimi)
        );
        assert_eq!(
            LocalCliProvider::from_plugin_id("copilot"),
            Some(LocalCliProvider::Copilot)
        );
        assert_eq!(LocalCliProvider::from_plugin_id("claude"), None);
        assert_eq!(LocalCliProvider::from_plugin_id("codex"), None);
        assert_eq!(LocalCliProvider::from_plugin_id("cursor"), None);
    }

    #[test]
    fn opencode_scans_sqlite_and_legacy_json_with_id_dedup() {
        let dir = temp_dir("opencode");
        let db_path = dir.join("opencode.db");
        let now_ms = Utc::now().timestamp_millis();

        let conn = Connection::open(&db_path).expect("open sqlite");
        conn.execute(
            "CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)",
            [],
        )
        .expect("create table");
        let db_msg = serde_json::json!({
            "id": "msg-1",
            "modelID": "claude-sonnet-4-20250514",
            "time": { "created": now_ms },
            "tokens": { "input": 1000, "output": 200, "reasoning": 50, "cache": { "read": 300, "write": 100 } },
            "cost": 0.05
        });
        conn.execute(
            "INSERT INTO message (id, session_id, time_created, data) VALUES (?1, ?2, ?3, ?4)",
            rusqlite::params!["msg-1", "sess-1", now_ms, db_msg.to_string()],
        )
        .expect("insert");
        drop(conn);

        // Legacy storage/message/<session>/<id>.json with one duplicate (msg-1) and one new (msg-2)
        let msg_dir = dir.join("storage").join("message").join("sess-1");
        fs::create_dir_all(&msg_dir).unwrap();
        fs::write(msg_dir.join("msg-1.json"), db_msg.to_string()).unwrap();
        let legacy_msg = serde_json::json!({
            "id": "msg-2",
            "model": { "modelID": "gpt-5" },
            "time": { "created": now_ms },
            "tokens": { "input": 500, "output": 100 }
        });
        fs::write(msg_dir.join("msg-2.json"), legacy_msg.to_string()).unwrap();

        let rows = scan_opencode(&[dir.clone()], since_local_midnight(7), default_pricing());
        assert_eq!(rows.len(), 1);
        // msg-1 (1000+250+300+100 = 1650) + msg-2 (500+100 = 600) = 2250 (no duplicate!)
        assert_eq!(rows[0].total_tokens, 2250);
        assert_eq!(rows[0].input_tokens, 1500);
        assert_eq!(rows[0].output_tokens, 350);
        assert_eq!(rows[0].cache_read_tokens, 300);
        assert_eq!(rows[0].cache_creation_tokens, 100);
        assert!(rows[0].total_cost.unwrap_or(0.0) >= 0.05);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn amp_scans_usage_ledger_with_cache_join_and_message_fallback() {
        let dir = temp_dir("amp");
        let threads = dir.join("threads");
        fs::create_dir_all(&threads).unwrap();
        let now_iso = Utc::now().to_rfc3339();

        // Thread 1: usageLedger + cache tokens joined from assistant message
        let ledger_thread = serde_json::json!({
            "id": "thread-ledger",
            "messages": [
                {
                    "role": "assistant",
                    "messageId": 7,
                    "usage": {
                        "cacheCreationInputTokens": 40,
                        "cacheReadInputTokens": 60
                    }
                }
            ],
            "usageLedger": {
                "events": [
                    {
                        "id": "ev-1",
                        "timestamp": now_iso,
                        "model": "claude-sonnet-4-20250514",
                        "toMessageId": 7,
                        "tokens": { "input": 200, "output": 100 }
                    }
                ]
            }
        });
        fs::write(threads.join("t1.json"), ledger_thread.to_string()).unwrap();

        // Thread 2: legacy message usage fallback (no usageLedger)
        let fallback_thread = serde_json::json!({
            "id": "thread-fallback",
            "messages": [
                {
                    "role": "assistant",
                    "messageId": 1,
                    "model": "gpt-5",
                    "timestamp": now_iso,
                    "usage": {
                        "inputTokens": 300,
                        "outputTokens": 50
                    }
                }
            ]
        });
        fs::write(threads.join("t2.json"), fallback_thread.to_string()).unwrap();

        let rows = scan_amp(&[dir.clone()], since_local_midnight(7), default_pricing());
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].input_tokens, 500);
        assert_eq!(rows[0].output_tokens, 150);
        assert_eq!(rows[0].cache_creation_tokens, 40);
        assert_eq!(rows[0].cache_read_tokens, 60);
        assert_eq!(rows[0].total_tokens, 750);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    #[ignore = "local performance measurement only"]
    fn amp_cached_scan_benchmark() {
        let dir = temp_dir("amp-bench");
        let threads = dir.join("threads");
        fs::create_dir_all(&threads).unwrap();
        let now_iso = Utc::now().to_rfc3339();
        for file_index in 0..12 {
            let events: Vec<_> = (0..600)
                .map(|event_index| {
                    serde_json::json!({
                        "id": format!("ev-{file_index}-{event_index}"),
                        "timestamp": now_iso,
                        "model": "claude-sonnet-4-20250514",
                        "toMessageId": event_index,
                        "tokens": { "input": 200, "output": 100 }
                    })
                })
                .collect();
            let thread = serde_json::json!({
                "id": format!("thread-{file_index}"),
                "messages": [],
                "usageLedger": { "events": events }
            });
            fs::write(
                threads.join(format!("t{file_index}.json")),
                thread.to_string(),
            )
            .unwrap();
        }

        let roots = vec![dir.clone()];
        let since = since_local_midnight(7);
        let pricing = default_pricing();
        let cold_start = std::time::Instant::now();
        let cold_rows = scan_amp(&roots, since, &pricing);
        let cold = cold_start.elapsed();
        let warm_start = std::time::Instant::now();
        let warm_rows = scan_amp(&roots, since, &pricing);
        let warm = warm_start.elapsed();
        println!(
            "amp scan cold={cold:?} warm={warm:?} reduction={:.1}%",
            (1.0 - warm.as_secs_f64() / cold.as_secs_f64().max(f64::EPSILON)) * 100.0
        );
        assert_eq!(cold_rows.len(), warm_rows.len());
        assert_eq!(
            cold_rows.iter().map(|row| row.total_tokens).sum::<i32>(),
            warm_rows.iter().map(|row| row.total_tokens).sum::<i32>()
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn kimi_scans_old_and_new_wire_jsonl_formats() {
        let dir = temp_dir("kimi");
        fs::write(
            dir.join("config.json"),
            r#"{"model":"kimi-k2-0905-preview"}"#,
        )
        .unwrap();

        let now_sec = Utc::now().timestamp() as f64;
        let now_ms = Utc::now().timestamp_millis();

        // Old layout: sessions/<group>/<session>/wire.jsonl
        let old_dir = dir.join("sessions").join("grp").join("sess1");
        fs::create_dir_all(&old_dir).unwrap();
        let old_line = serde_json::json!({
            "timestamp": now_sec,
            "message": {
                "payload": {
                    "message_id": "m-old-1",
                    "token_usage": {
                        "input_other": 100,
                        "output": 40,
                        "input_cache_creation": 10,
                        "input_cache_read": 20
                    }
                }
            }
        });
        fs::write(
            old_dir.join("wire.jsonl"),
            format!("{old_line}\n{old_line}\n"), // duplicate message_id should dedup
        )
        .unwrap();

        // New layout: sessions/<ws>/<session>/agents/<agent>/wire.jsonl
        let new_dir = dir
            .join("sessions")
            .join("ws")
            .join("sess2")
            .join("agents")
            .join("main");
        fs::create_dir_all(&new_dir).unwrap();
        let turn_line = serde_json::json!({
            "type": "usage.record",
            "usageScope": "turn",
            "model": "kimi-code/kimi-k2.5",
            "time": now_ms,
            "usage": {
                "inputOther": 200,
                "output": 80,
                "inputCacheCreation": 5,
                "inputCacheRead": 15
            }
        });
        let session_cumulative = serde_json::json!({
            "type": "usage.record",
            "usageScope": "session",
            "model": "kimi-code/kimi-k2.5",
            "time": now_ms,
            "usage": { "inputOther": 99999, "output": 99999 }
        });
        fs::write(
            new_dir.join("wire.jsonl"),
            format!("{turn_line}\n{session_cumulative}\n"),
        )
        .unwrap();

        let rows = scan_kimi(&[dir.clone()], since_local_midnight(7), default_pricing());
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].input_tokens, 300);
        assert_eq!(rows[0].output_tokens, 120);
        assert_eq!(rows[0].cache_creation_tokens, 15);
        assert_eq!(rows[0].cache_read_tokens, 35);
        assert_eq!(rows[0].total_tokens, 470);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn kimi_auto_fingerprint_dedups_identical_rows_across_overlapping_files() {
        let dir = temp_dir("kimi-overlap");
        fs::write(dir.join("config.json"), r#"{"model":"kimi-k2-0905-preview"}"#).unwrap();
        let now_ms = Utc::now().timestamp_millis();
        let line = serde_json::json!({
            "type": "usage.record",
            "usageScope": "turn",
            "model": "kimi-k2-0905-preview",
            "time": now_ms,
            "usage": { "inputOther": 200, "output": 80 }
        }).to_string();
        for name in ["one", "two"] {
            let session = dir.join("sessions").join("group").join(name);
            fs::create_dir_all(&session).unwrap();
            fs::write(session.join("wire.jsonl"), format!("{line}
")).unwrap();
        }
        let rows = scan_kimi(&[dir.clone()], since_local_midnight(7), default_pricing());
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].input_tokens, 200);
        assert_eq!(rows[0].output_tokens, 80);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn opencode_simulated_mixed_scale_db_scans_recent_rows_once() {
        let dir = temp_dir("opencode-mixed-scale");
        let db_path = dir.join("opencode.db");
        let conn = Connection::open(&db_path).expect("open sqlite");
        conn.execute(
            "CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)",
            [],
        )
        .expect("create table");
        let now_ms = Utc::now().timestamp_millis();
        for index in 0..250 {
            let legacy_seconds = 1_600_000_000 + index;
            conn.execute(
                "INSERT INTO message (id, session_id, time_created, data) VALUES (?1, 's', ?2, '{}')",
                rusqlite::params![format!("old-{index}"), legacy_seconds],
            )
            .unwrap();
        }
        for index in 0..100 {
            let msg = serde_json::json!({
                "id": format!("new-{index}"),
                "modelID": "gpt-5",
                "time": { "created": now_ms },
                "tokens": { "input": 10, "output": 2 }
            });
            conn.execute(
                "INSERT INTO message (id, session_id, time_created, data) VALUES (?1, 's', ?2, ?3)",
                rusqlite::params![format!("new-{index}"), now_ms, msg.to_string()],
            )
            .unwrap();
        }
        let now_seconds = Utc::now().timestamp();
        let seconds_msg = serde_json::json!({
            "id": "current-seconds",
            "modelID": "gpt-5",
            "time": { "created": now_seconds },
            "tokens": { "input": 10, "output": 2 }
        });
        conn.execute(
            "INSERT INTO message (id, session_id, time_created, data) VALUES ('current-seconds', 's', ?1, ?2)",
            rusqlite::params![now_seconds, seconds_msg.to_string()],
        )
        .unwrap();
        drop(conn);

        let rows = scan_opencode(&[dir.clone()], since_local_midnight(1), default_pricing());
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].input_tokens, 1010);
        assert_eq!(rows[0].output_tokens, 202);
        assert_eq!(rows[0].total_tokens, 1212);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn opencode_unchanged_db_scan_reuses_cached_result_until_stamp_changes() {
        use std::io::{Seek, SeekFrom, Write};

        fn marker_in_fingerprint_gap(bytes: &[u8], offset: usize, len: usize) -> bool {
            const SAMPLE: usize = 4096;
            let size = bytes.len();
            let offsets: Vec<usize> = if size <= SAMPLE {
                vec![0]
            } else {
                vec![0, size / 4, size / 2, (size * 3) / 4, size - SAMPLE]
            };
            !offsets.iter().any(|&start| {
                let end = start + SAMPLE.min(size - start);
                offset < end && offset + len > start
            })
        }

        let dir = temp_dir("opencode-result-cache");
        let db_path = dir.join("opencode.db");
        let now_ms = Utc::now().timestamp_millis();
        let msg = serde_json::json!({
            "id": "msg-1",
            "modelID": "gpt-5",
            "time": { "created": now_ms },
            "tokens": { "input": 1000, "output": 200 }
        })
        .to_string();
        let marker = b"\"input\":1000";

        // Place the message row where the sampled fingerprint cannot see it (between the
        // 4 KiB samples), so the only way the next scan can observe an in-place edit is
        // by re-reading the database. Vary a filler table inserted first to shift pages.
        let mut marker_offset = None;
        for attempt in 0..48u32 {
            for suffix in ["", "-wal", "-shm", "-journal"] {
                let _ = fs::remove_file(format!("{}{suffix}", db_path.display()));
            }
            let conn = Connection::open(&db_path).expect("open sqlite");
            let filler_len = i64::from(attempt) * 8192;
            if filler_len > 0 {
                conn.execute("CREATE TABLE filler (data BLOB)", []).unwrap();
                conn.execute(
                    "INSERT INTO filler VALUES (zeroblob(?1))",
                    rusqlite::params![filler_len],
                )
                .unwrap();
            }
            conn.execute(
                "CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)",
                [],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO message (id, session_id, time_created, data) VALUES ('msg-1', 's', ?1, ?2)",
                rusqlite::params![now_ms, msg],
            )
            .unwrap();
            drop(conn);
            let bytes = fs::read(&db_path).unwrap();
            if let Some(pos) = bytes
                .windows(marker.len())
                .position(|window| window == marker)
            {
                if marker_in_fingerprint_gap(&bytes, pos, marker.len()) {
                    marker_offset = Some(pos);
                    break;
                }
            }
        }
        let marker_offset = marker_offset.expect("message row placed outside fingerprint samples");
        let original_mtime = fs::metadata(&db_path).unwrap().modified().unwrap();

        let cache = Mutex::new(None);
        let dirs = vec![dir.clone()];
        let since = since_local_midnight(7);
        let pricing = default_pricing();
        let rows = scan_opencode_with_cache(&dirs, since, &pricing, &cache);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].input_tokens, 1000);

        // Same size, same mtime, same fingerprint: only a fresh database read could
        // observe the 1000 -> 9000 edit, so a cached result must still report 1000.
        let digit_offset = (marker_offset + b"\"input\":".len()) as u64;
        {
            let mut file = fs::OpenOptions::new()
                .read(true)
                .write(true)
                .open(&db_path)
                .unwrap();
            file.seek(SeekFrom::Start(digit_offset)).unwrap();
            file.write_all(b"9").unwrap();
            file.flush().unwrap();
            file.set_modified(original_mtime).unwrap();
        }
        let rows = scan_opencode_with_cache(&dirs, since, &pricing, &cache);
        assert_eq!(rows[0].input_tokens, 1000);

        // A real stamp change (new mtime from SQLite) invalidates and is re-read.
        let conn = Connection::open(&db_path).unwrap();
        conn.execute(
            "UPDATE message SET data = replace(data, '\"input\":9000', '\"input\":7000')",
            [],
        )
        .unwrap();
        drop(conn);
        {
            let file = fs::OpenOptions::new().write(true).open(&db_path).unwrap();
            file.set_modified(original_mtime + std::time::Duration::from_secs(10))
                .unwrap();
        }
        let rows = scan_opencode_with_cache(&dirs, since, &pricing, &cache);
        assert_eq!(rows[0].input_tokens, 7000);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn opencode_wal_growth_invalidates_cache_and_legacy_duplicate_stays_deduped() {
        let dir = temp_dir("opencode-wal-cache");
        let db_path = dir.join("opencode.db");
        let now_ms = Utc::now().timestamp_millis();

        let writer = Connection::open(&db_path).expect("open sqlite");
        writer
            .execute_batch("PRAGMA journal_mode=WAL;")
            .expect("wal mode");
        writer
            .execute(
                "CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)",
                [],
            )
            .unwrap();
        let msg1 = serde_json::json!({
            "id": "msg-1",
            "modelID": "gpt-5",
            "time": { "created": now_ms },
            "tokens": { "input": 1000, "output": 200 }
        })
        .to_string();
        writer
            .execute(
                "INSERT INTO message (id, session_id, time_created, data) VALUES ('msg-1', 's', ?1, ?2)",
                rusqlite::params![now_ms, msg1.clone()],
            )
            .unwrap();

        // Legacy storage/message copy: msg-1 duplicates the DB row, msg-2 is migrated-only.
        let msg_dir = dir.join("storage").join("message").join("sess-1");
        fs::create_dir_all(&msg_dir).unwrap();
        fs::write(msg_dir.join("msg-1.json"), &msg1).unwrap();
        let msg2 = serde_json::json!({
            "id": "msg-2",
            "modelID": "gpt-5",
            "time": { "created": now_ms },
            "tokens": { "input": 500, "output": 100 }
        });
        fs::write(msg_dir.join("msg-2.json"), msg2.to_string()).unwrap();

        let cache = Mutex::new(None);
        let dirs = vec![dir.clone()];
        let since = since_local_midnight(7);
        let pricing = default_pricing();
        let rows = scan_opencode_with_cache(&dirs, since, &pricing, &cache);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].input_tokens, 1500);
        assert_eq!(rows[0].output_tokens, 300);

        // Unchanged sources stay memoised; a WAL-only append must invalidate via the
        // sidecar stamp even though the main database file is untouched.
        let rows = scan_opencode_with_cache(&dirs, since, &pricing, &cache);
        assert_eq!(rows[0].input_tokens, 1500);
        let token_before = opencode_db_token(&db_path);
        let msg3 = serde_json::json!({
            "id": "msg-3",
            "modelID": "gpt-5",
            "time": { "created": now_ms },
            "tokens": { "input": 300, "output": 50 }
        })
        .to_string();
        writer
            .execute(
                "INSERT INTO message (id, session_id, time_created, data) VALUES ('msg-3', 's', ?1, ?2)",
                rusqlite::params![now_ms, msg3],
            )
            .unwrap();
        assert_ne!(opencode_db_token(&db_path), token_before);

        let rows = scan_opencode_with_cache(&dirs, since, &pricing, &cache);
        assert_eq!(rows[0].input_tokens, 1800);
        assert_eq!(rows[0].output_tokens, 350);

        drop(writer);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn opencode_incomplete_db_scan_is_not_cached() {
        let dir = temp_dir("opencode-incomplete-cache");
        let db_path = dir.join("opencode.db");
        fs::write(
            &db_path,
            b"this is not a sqlite database file at all, definitely corrupt",
        )
        .unwrap();
        let now_ms = Utc::now().timestamp_millis();
        let msg_dir = dir.join("storage").join("message").join("sess-1");
        fs::create_dir_all(&msg_dir).unwrap();
        let legacy = serde_json::json!({
            "id": "msg-9",
            "modelID": "gpt-5",
            "time": { "created": now_ms },
            "tokens": { "input": 400, "output": 40 }
        });
        fs::write(msg_dir.join("msg-9.json"), legacy.to_string()).unwrap();

        let cache = Mutex::new(None);
        let dirs = vec![dir.clone()];
        let since = since_local_midnight(7);
        let pricing = default_pricing();
        let rows = scan_opencode_with_cache(&dirs, since, &pricing, &cache);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].input_tokens, 400);
        assert!(
            cache.lock().unwrap().is_none(),
            "incomplete scan must not be memoised"
        );

        // Once the database is readable again, its rows join the next scan.
        let valid_path = dir.join("valid.db");
        let conn = Connection::open(&valid_path).unwrap();
        conn.execute(
            "CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)",
            [],
        )
        .unwrap();
        let msg10 = serde_json::json!({
            "id": "msg-10",
            "modelID": "gpt-5",
            "time": { "created": now_ms },
            "tokens": { "input": 100, "output": 10 }
        })
        .to_string();
        conn.execute(
            "INSERT INTO message (id, session_id, time_created, data) VALUES ('msg-10', 's', ?1, ?2)",
            rusqlite::params![now_ms, msg10],
        )
        .unwrap();
        drop(conn);
        fs::rename(&valid_path, &db_path).unwrap();

        let rows = scan_opencode_with_cache(&dirs, since, &pricing, &cache);
        assert_eq!(rows[0].input_tokens, 500);
        assert!(cache.lock().unwrap().is_some());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn copilot_scans_usage_records_shutdown_fallback_and_dedups_otel() {
        let dir = temp_dir("copilot");
        let now = Utc::now();
        let now_iso = now.to_rfc3339();
        let now_sec = now.timestamp();

        // Session A: shutdown snapshots only (should take latest only)
        let sess_a = dir.join("session-state").join("session-a");
        fs::create_dir_all(&sess_a).unwrap();
        let shutdown_old = serde_json::json!({
            "type": "session.shutdown",
            "timestamp": (now - chrono::Duration::seconds(60)).to_rfc3339(),
            "data": { "modelMetrics": { "claude-sonnet-4.6": { "usage": { "inputTokens": 50, "outputTokens": 10 } } } }
        });
        let shutdown_latest = serde_json::json!({
            "type": "session.shutdown",
            "timestamp": now_iso,
            "data": { "modelMetrics": { "claude-sonnet-4.6": { "usage": { "inputTokens": 200, "outputTokens": 80, "cacheReadTokens": 20, "cacheWriteTokens": 30, "reasoningTokens": 10 } } } }
        });
        fs::write(
            sess_a.join("events.jsonl"),
            format!("{shutdown_old}\n{shutdown_latest}\n"),
        )
        .unwrap();

        // Session B: per-call usage_record with apiCallId
        let sess_b = dir.join("session-state").join("session-b");
        fs::create_dir_all(&sess_b).unwrap();
        let usage_rec = serde_json::json!({
            "type": "session.usage_record",
            "id": "rec-1",
            "timestamp": now_iso,
            "data": {
                "usage": {
                    "model": "gpt-5.4",
                    "inputTokens": 300,
                    "outputTokens": 40,
                    "apiCallId": "chatcmpl-1",
                    "accounting": { "usageId": "call-1" }
                }
            }
        });
        fs::write(sess_b.join("events.jsonl"), format!("{usage_rec}\n")).unwrap();

        // OTel file: 1 duplicate of session-b apiCallId, 1 duplicate before session-a shutdown, 1 unique span
        let otel_dir = dir.join("otel");
        fs::create_dir_all(&otel_dir).unwrap();
        let otel_dup_rec = serde_json::json!({
            "type": "span",
            "spanId": "sp-1",
            "endTime": [now_sec, 0],
            "attributes": {
                "gen_ai.operation.name": "chat",
                "gen_ai.response.model": "gpt-5.4",
                "gen_ai.response.id": "chatcmpl-1",
                "gen_ai.usage.input_tokens": 999,
                "gen_ai.usage.output_tokens": 999
            }
        });
        let otel_dup_shutdown = serde_json::json!({
            "type": "span",
            "spanId": "sp-2",
            "endTime": [now_sec - 10, 0],
            "attributes": {
                "gen_ai.operation.name": "chat",
                "gen_ai.response.model": "claude-sonnet-4.6",
                "gen_ai.conversation.id": "session-a",
                "gen_ai.usage.input_tokens": 888,
                "gen_ai.usage.output_tokens": 888
            }
        });
        let otel_unique = serde_json::json!({
            "type": "span",
            "spanId": "sp-3",
            "endTime": [now_sec + 5, 0],
            "attributes": {
                "gen_ai.operation.name": "chat",
                "gen_ai.response.model": "gpt-5.4",
                "gen_ai.conversation.id": "session-c",
                "gen_ai.usage.input_tokens": 100,
                "gen_ai.usage.output_tokens": 25
            }
        });
        fs::write(
            otel_dir.join("trace.jsonl"),
            format!("{otel_dup_rec}\n{otel_dup_shutdown}\n{otel_unique}\n"),
        )
        .unwrap();

        let sources = CopilotSources {
            session_files: vec![
                DiscoveredFile {
                    path: sess_a.join("events.jsonl"),
                    size: 100,
                    mtime: SystemTime::now(),
                },
                DiscoveredFile {
                    path: sess_b.join("events.jsonl"),
                    size: 100,
                    mtime: SystemTime::now(),
                },
            ],
            otel_files: vec![DiscoveredFile {
                path: otel_dir.join("trace.jsonl"),
                size: 100,
                mtime: SystemTime::now(),
            }],
        };

        let rows = scan_copilot(&sources, since_local_midnight(7), default_pricing());
        assert_eq!(rows.len(), 1);
        // session-a shutdown (200 in, 90 out+reasoning, 20 cr, 30 cw = 340)
        // + session-b rec (300 in, 40 out = 340)
        // + otel unique (100 in, 25 out = 125)
        // Total = 805 (duplicates excluded!)
        assert_eq!(rows[0].input_tokens, 600);
        assert_eq!(rows[0].output_tokens, 155);
        assert_eq!(rows[0].cache_read_tokens, 20);
        assert_eq!(rows[0].cache_creation_tokens, 30);
        assert_eq!(rows[0].total_tokens, 805);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn opencode_scans_v2_session_message_and_prefers_it_over_migrated_message() {
        let dir = temp_dir("opencode-v2");
        let db_path = dir.join("opencode.db");
        let now_ms = Utc::now().timestamp_millis();
        let conn = Connection::open(&db_path).expect("open sqlite");
        conn.execute_batch(
            "CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT);
             CREATE TABLE session_message (id TEXT PRIMARY KEY, type TEXT, time_created INTEGER, data TEXT);",
        )
        .unwrap();

        // Migrated turn present in both tables with different figures: the v2 copy wins.
        // Its JSON carries no timestamp, so the row is dated by the time_created column.
        let migrated_v2 = serde_json::json!({
            "model": { "id": "gpt-5" },
            "tokens": { "input": 2000, "output": 200 }
        });
        conn.execute(
            "INSERT INTO session_message (id, type, time_created, data) VALUES ('migrated', 'assistant', ?1, ?2)",
            rusqlite::params![now_ms, migrated_v2.to_string()],
        )
        .unwrap();
        let migrated_v1 = serde_json::json!({
            "id": "migrated",
            "modelID": "gpt-5",
            "time": { "created": now_ms },
            "tokens": { "input": 1000, "output": 100 }
        });
        conn.execute(
            "INSERT INTO message (id, session_id, time_created, data) VALUES ('migrated', 's', ?1, ?2)",
            rusqlite::params![now_ms, migrated_v1.to_string()],
        )
        .unwrap();

        // v2-only assistant turn and a user turn that must not count.
        let v2_only = serde_json::json!({
            "model": { "id": "gpt-5" },
            "tokens": { "input": 300, "output": 30 }
        });
        conn.execute(
            "INSERT INTO session_message (id, type, time_created, data) VALUES ('v2-only', 'assistant', ?1, ?2)",
            rusqlite::params![now_ms, v2_only.to_string()],
        )
        .unwrap();
        let user_turn = serde_json::json!({
            "model": { "id": "gpt-5" },
            "tokens": { "input": 9999, "output": 9999 }
        });
        conn.execute(
            "INSERT INTO session_message (id, type, time_created, data) VALUES ('user-turn', 'user', ?1, ?2)",
            rusqlite::params![now_ms, user_turn.to_string()],
        )
        .unwrap();

        // Legacy-only turn still in the v1 table.
        let legacy_only = serde_json::json!({
            "id": "legacy-only",
            "modelID": "gpt-5",
            "time": { "created": now_ms },
            "tokens": { "input": 400, "output": 40 }
        });
        conn.execute(
            "INSERT INTO message (id, session_id, time_created, data) VALUES ('legacy-only', 's', ?1, ?2)",
            rusqlite::params![now_ms, legacy_only.to_string()],
        )
        .unwrap();
        drop(conn);

        let cache = Mutex::new(None);
        let rows = scan_opencode_with_cache(
            &[dir.clone()],
            since_local_midnight(7),
            &default_pricing(),
            &cache,
        );
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].input_tokens, 2700);
        assert_eq!(rows[0].output_tokens, 270);
        assert_eq!(rows[0].total_tokens, 2970);

        // A v2-only database (no legacy table at all) must still yield its rows.
        let dir2 = temp_dir("opencode-v2-only");
        let conn = Connection::open(dir2.join("opencode.db")).expect("open sqlite");
        conn.execute_batch(
            "CREATE TABLE session_message (id TEXT PRIMARY KEY, type TEXT, time_created INTEGER, data TEXT);",
        )
        .unwrap();
        let total_only = serde_json::json!({
            "model": { "id": "glm-5.2" },
            "tokens": { "total": 500 }
        });
        conn.execute(
            "INSERT INTO session_message (id, type, time_created, data) VALUES ('only', 'assistant', ?1, ?2)",
            rusqlite::params![now_ms, total_only.to_string()],
        )
        .unwrap();
        drop(conn);
        let cache = Mutex::new(None);
        let rows = scan_opencode_with_cache(
            &[dir2.clone()],
            since_local_midnight(7),
            &default_pricing(),
            &cache,
        );
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].total_tokens, 500);

        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&dir2);
    }

    #[test]
    fn opencode_unions_every_channel_database() {
        let dir = temp_dir("opencode-channels");
        let now_ms = Utc::now().timestamp_millis();
        for (file_name, id, input) in [
            ("opencode.db", "stable-1", 100i64),
            ("opencode-next.db", "next-1", 250i64),
            ("other.db", "ignored-1", 9999i64),
        ] {
            let conn = Connection::open(dir.join(file_name)).expect("open sqlite");
            conn.execute(
                "CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)",
                [],
            )
            .unwrap();
            let msg = serde_json::json!({
                "id": id,
                "modelID": "gpt-5",
                "time": { "created": now_ms },
                "tokens": { "input": input, "output": 10 }
            });
            conn.execute(
                "INSERT INTO message (id, session_id, time_created, data) VALUES (?1, 's', ?2, ?3)",
                rusqlite::params![id, now_ms, msg.to_string()],
            )
            .unwrap();
            drop(conn);
        }

        let cache = Mutex::new(None);
        let rows = scan_opencode_with_cache(
            &[dir.clone()],
            since_local_midnight(7),
            &default_pricing(),
            &cache,
        );
        assert_eq!(rows.len(), 1);
        // Stable + next channels union; the unrelated database is not an OpenCode store.
        assert_eq!(rows[0].input_tokens, 350);
        assert_eq!(rows[0].total_tokens, 370);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn opencode_zero_cost_is_preserved_and_cost_only_rows_count() {
        let dir = temp_dir("opencode-zero-cost");
        let db_path = dir.join("opencode.db");
        let now_ms = Utc::now().timestamp_millis();
        let conn = Connection::open(&db_path).expect("open sqlite");
        conn.execute(
            "CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)",
            [],
        )
        .unwrap();
        let free = serde_json::json!({
            "id": "free-1",
            "modelID": "claude-sonnet-4-20250514",
            "time": { "created": now_ms },
            "tokens": { "input": 1000, "output": 100 },
            "cost": 0.0
        });
        conn.execute(
            "INSERT INTO message (id, session_id, time_created, data) VALUES ('free-1', 's', ?1, ?2)",
            rusqlite::params![now_ms, free.to_string()],
        )
        .unwrap();
        let cost_only = serde_json::json!({
            "id": "cost-only-1",
            "modelID": "cost-only-model",
            "time": { "created": now_ms },
            "tokens": { "input": 0, "output": 0 },
            "cost": 2.5
        });
        conn.execute(
            "INSERT INTO message (id, session_id, time_created, data) VALUES ('cost-only-1', 's', ?1, ?2)",
            rusqlite::params![now_ms, cost_only.to_string()],
        )
        .unwrap();
        drop(conn);

        let cache = Mutex::new(None);
        let rows = scan_opencode_with_cache(
            &[dir.clone()],
            since_local_midnight(7),
            &default_pricing(),
            &cache,
        );
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].total_tokens, 1100);
        // Reported zero stays zero instead of being re-priced from the catalog.
        let free_model = &rows[0].models["claude-sonnet-4-20250514"];
        assert_eq!(free_model.total_cost, Some(0.0));
        // A positive reported cost counts even when the row recorded no tokens.
        let cost_model = &rows[0].models["cost-only-model"];
        assert_eq!(cost_model.total_tokens, 0);
        assert_eq!(cost_model.total_cost, Some(2.5));
        assert_eq!(rows[0].total_cost, Some(2.5));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn opencode_malformed_rows_do_not_lose_valid_rows_or_block_result_cache() {
        let dir = temp_dir("opencode-malformed");
        let db_path = dir.join("opencode.db");
        let now_ms = Utc::now().timestamp_millis();
        let conn = Connection::open(&db_path).expect("open sqlite");
        conn.execute(
            "CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)",
            [],
        )
        .unwrap();
        let good = serde_json::json!({
            "id": "good",
            "modelID": "gpt-5",
            "time": { "created": now_ms },
            "tokens": { "input": 700, "output": 70 }
        });
        conn.execute(
            "INSERT INTO message (id, session_id, time_created, data) VALUES ('good', 's', ?1, ?2)",
            rusqlite::params![now_ms, good.to_string()],
        )
        .unwrap();
        // NULL time_created but a valid JSON timestamp: still an in-window row.
        let null_ts = serde_json::json!({
            "id": "null-ts",
            "modelID": "gpt-5",
            "time": { "created": now_ms },
            "tokens": { "input": 300, "output": 30 }
        });
        conn.execute(
            "INSERT INTO message (id, session_id, time_created, data) VALUES ('null-ts', 's', NULL, ?1)",
            rusqlite::params![null_ts.to_string()],
        )
        .unwrap();
        // NULL id column with a valid JSON body: the JSON id still dedups it.
        let null_id = serde_json::json!({
            "id": "null-col-id",
            "modelID": "gpt-5",
            "time": { "created": now_ms },
            "tokens": { "input": 50, "output": 5 }
        });
        conn.execute(
            "INSERT INTO message (id, session_id, time_created, data) VALUES (NULL, 's', ?1, ?2)",
            rusqlite::params![now_ms, null_id.to_string()],
        )
        .unwrap();
        // Malformed rows are skipped deterministically, like invalid JSON already was.
        conn.execute(
            "INSERT INTO message (id, session_id, time_created, data) VALUES ('null-data', 's', ?1, NULL)",
            rusqlite::params![now_ms],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO message (id, session_id, time_created, data) VALUES ('bad-json', 's', ?1, 'not json{')",
            rusqlite::params![now_ms],
        )
        .unwrap();
        drop(conn);

        let cache = Mutex::new(None);
        let rows = scan_opencode_with_cache(
            &[dir.clone()],
            since_local_midnight(7),
            &default_pricing(),
            &cache,
        );
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].input_tokens, 1050);
        assert_eq!(rows[0].output_tokens, 105);
        assert!(
            cache.lock().unwrap().is_some(),
            "deterministically malformed rows must not permanently block result caching"
        );

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn opencode_seconds_scale_db_counts_recent_rows_once() {
        let dir = temp_dir("opencode-seconds-scale");
        let db_path = dir.join("opencode.db");
        let now_seconds = Utc::now().timestamp();
        let conn = Connection::open(&db_path).expect("open sqlite");
        conn.execute(
            "CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)",
            [],
        )
        .unwrap();
        for index in 0..250 {
            let old_seconds = 1_600_000_000 + index;
            let msg = serde_json::json!({
                "id": format!("old-{index}"),
                "modelID": "gpt-5",
                "time": { "created": old_seconds },
                "tokens": { "input": 10, "output": 2 }
            });
            conn.execute(
                "INSERT INTO message (id, session_id, time_created, data) VALUES (?1, 's', ?2, ?3)",
                rusqlite::params![format!("old-{index}"), old_seconds, msg.to_string()],
            )
            .unwrap();
        }
        for index in 0..3 {
            let msg = serde_json::json!({
                "id": format!("new-{index}"),
                "modelID": "gpt-5",
                "time": { "created": now_seconds },
                "tokens": { "input": 10, "output": 2 }
            });
            conn.execute(
                "INSERT INTO message (id, session_id, time_created, data) VALUES (?1, 's', ?2, ?3)",
                rusqlite::params![format!("new-{index}"), now_seconds, msg.to_string()],
            )
            .unwrap();
        }
        drop(conn);

        let cache = Mutex::new(None);
        let rows = scan_opencode_with_cache(
            &[dir.clone()],
            since_local_midnight(7),
            &default_pricing(),
            &cache,
        );
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].input_tokens, 30);
        assert_eq!(rows[0].output_tokens, 6);
        assert_eq!(rows[0].total_tokens, 36);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    #[ignore = "local performance measurement only"]
    fn opencode_seconds_scale_db_benchmark() {
        let dir = temp_dir("opencode-seconds-bench");
        let db_path = dir.join("opencode.db");
        let now_seconds = Utc::now().timestamp();
        let mut conn = Connection::open(&db_path).expect("open sqlite");
        conn.execute(
            "CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)",
            [],
        )
        .unwrap();
        {
            let tx = conn.transaction().unwrap();
            for index in 0..60_000 {
                let old_seconds = 1_600_000_000 + index;
                let msg = serde_json::json!({
                    "id": format!("old-{index}"),
                    "modelID": "gpt-5",
                    "time": { "created": old_seconds },
                    "tokens": { "input": 10, "output": 2, "reasoning": 1, "cache": { "read": 3, "write": 4 } }
                });
                tx.execute(
                    "INSERT INTO message (id, session_id, time_created, data) VALUES (?1, 's', ?2, ?3)",
                    rusqlite::params![format!("old-{index}"), old_seconds, msg.to_string()],
                )
                .unwrap();
            }
            for index in 0..10 {
                let msg = serde_json::json!({
                    "id": format!("new-{index}"),
                    "modelID": "gpt-5",
                    "time": { "created": now_seconds },
                    "tokens": { "input": 10, "output": 2 }
                });
                tx.execute(
                    "INSERT INTO message (id, session_id, time_created, data) VALUES (?1, 's', ?2, ?3)",
                    rusqlite::params![format!("new-{index}"), now_seconds, msg.to_string()],
                )
                .unwrap();
            }
            tx.commit().unwrap();
        }
        drop(conn);

        let cache = Mutex::new(None);
        let pricing = default_pricing();
        let start = std::time::Instant::now();
        let rows = scan_opencode_with_cache(
            &[dir.clone()],
            since_local_midnight(7),
            &pricing,
            &cache,
        );
        let elapsed = start.elapsed();
        let total: i32 = rows.iter().map(|row| row.total_tokens).sum();
        println!("opencode seconds-scale cold scan over 60010 rows: {elapsed:?} total_tokens={total}");
        assert_eq!(total, 120);
        let _ = fs::remove_dir_all(&dir);
    }
}
