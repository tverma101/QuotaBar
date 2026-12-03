//! Shared types for native Claude/Codex log scanners (ccusage-compatible daily output).

use serde::Serialize;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::SystemTime;

/// Newest-N file cap per scan pass (upstream #888 bound for large log trees).
pub const LOG_SCAN_MAX_FILES: usize = 500;
/// Soft byte budget for files considered in one pass (always keeps ≥1 file if any).
pub const LOG_SCAN_MAX_BYTES: u64 = 256 * 1024 * 1024;
const USAGE_FILE_CACHE_MAX_FILES: usize = 2 * LOG_SCAN_MAX_FILES;

/// Cap JSON token counts so malformed values cannot wrap `i32` (#1172).
pub fn bounded_token_count(n: i64) -> i32 {
    if n <= 0 {
        0
    } else if n > i64::from(i32::MAX) {
        i32::MAX
    } else {
        n as i32
    }
}

pub fn bounded_token_json(value: Option<&serde_json::Value>) -> i32 {
    let Some(v) = value else { return 0 };
    let n = v.as_i64().or_else(|| v.as_f64().and_then(|f| {
        if f.is_finite() { Some(f as i64) } else { None }
    }));
    bounded_token_count(n.unwrap_or(0))
}

static WARNED_UNREADABLE: Mutex<Option<HashSet<String>>> = Mutex::new(None);

/// Keep the newest files by mtime, then apply a soft byte budget.
pub fn cap_log_files_by_mtime<T>(
    files: &mut Vec<T>,
    mtime: impl Fn(&T) -> SystemTime,
    size: impl Fn(&T) -> u64,
) {
    if files.is_empty() {
        return;
    }
    files.sort_by(|a, b| mtime(b).cmp(&mtime(a)).then_with(|| size(b).cmp(&size(a))));
    if files.len() > LOG_SCAN_MAX_FILES {
        files.truncate(LOG_SCAN_MAX_FILES);
    }
    let mut kept = Vec::with_capacity(files.len());
    let mut bytes = 0u64;
    for file in files.drain(..) {
        let sz = size(&file);
        if !kept.is_empty() && bytes.saturating_add(sz) > LOG_SCAN_MAX_BYTES {
            continue;
        }
        bytes = bytes.saturating_add(sz);
        kept.push(file);
    }
    *files = kept;
}

/// Log once per path per process when a usage file cannot be read (#890).
pub fn warn_unreadable_usage_file(path: &Path) {
    let key = path.to_string_lossy().to_string();
    let Ok(mut guard) = WARNED_UNREADABLE.lock() else {
        return;
    };
    let set = guard.get_or_insert_with(HashSet::new);
    if set.insert(key.clone()) {
        log::warn!(
            "Could not read local usage log file (skipping for this process): {}",
            key
        );
    }
}

const USAGE_FILE_CACHE_MAX_BYTES: usize = 32 * 1024 * 1024;

pub struct UsageFileCache<T> {
    files: HashMap<Arc<Path>, CachedUsageFile<T>>,
    order: BTreeSet<(SystemTime, Arc<Path>)>,
    retained_bytes: usize,
    max_bytes: usize,
}

struct CachedUsageFile<T> {
    size: u64,
    mtime: SystemTime,
    entries: Arc<Vec<T>>,
    bytes: usize,
}

impl<T> Default for UsageFileCache<T> {
    fn default() -> Self {
        Self::with_byte_budget(USAGE_FILE_CACHE_MAX_BYTES)
    }
}

impl<T> UsageFileCache<T> {
    fn with_byte_budget(max_bytes: usize) -> Self {
        Self { files: HashMap::new(), order: BTreeSet::new(), retained_bytes: 0, max_bytes }
    }

    pub fn get_or_parse(
        &mut self,
        path: &Path,
        size: u64,
        mtime: SystemTime,
        parse: impl FnOnce() -> Vec<T>,
        heap_bytes: impl Fn(&T) -> usize,
    ) -> Arc<Vec<T>> {
        if let Some(cached) = self.files.get(path) {
            if cached.size == size && cached.mtime == mtime {
                return Arc::clone(&cached.entries);
            }
            self.remove(path);
        }
        let entries = Arc::new(parse());
        let fixed_bytes = std::mem::size_of::<CachedUsageFile<T>>()
            + std::mem::size_of::<(SystemTime, Arc<Path>)>()
            + std::mem::size_of::<Vec<T>>();
        let mut bytes = fixed_bytes
            .saturating_add(path.as_os_str().len())
            .saturating_add(entries.capacity().saturating_mul(std::mem::size_of::<T>()));
        for entry in entries.iter() {
            if bytes > self.max_bytes { break; }
            bytes = bytes.saturating_add(heap_bytes(entry));
        }
        if bytes > self.max_bytes {
            return entries;
        }

        let mut available = self.max_bytes - self.retained_bytes;
        let mut evict = 0;
        let mut slots = USAGE_FILE_CACHE_MAX_FILES - self.files.len();
        // Do not evict a newer file to cache an older overflow file. Plan before mutating so
        // an admission that cannot fit never displaces any of the warm entries.
        for (old_time, old_path) in &self.order {
            if available >= bytes && slots > 0 { break; }
            if (*old_time, old_path.as_ref()) >= (mtime, path) { break; }
            available += self.files[old_path.as_ref()].bytes;
            evict += 1;
            slots += 1;
        }
        if available < bytes || slots == 0 {
            return entries;
        }
        for _ in 0..evict {
            let (_, old_path) = self.order.pop_first().expect("planned cache eviction");
            self.retained_bytes -= self.files.remove(old_path.as_ref()).expect("cached file").bytes;
        }
        let path: Arc<Path> = Arc::from(path);
        self.order.insert((mtime, Arc::clone(&path)));
        self.retained_bytes += bytes;
        self.files.insert(path, CachedUsageFile { size, mtime, entries: Arc::clone(&entries), bytes });
        entries
    }

    fn remove(&mut self, path: &Path) {
        if let Some((path, cached)) = self.files.remove_entry(path) {
            self.retained_bytes -= cached.bytes;
            self.order.remove(&(cached.mtime, path));
        }
    }

    pub fn prune_before(&mut self, cutoff: SystemTime) {
        let expired: Vec<_> = self.order.iter()
            .take_while(|(mtime, _)| *mtime < cutoff)
            .filter(|(mtime, _)| *mtime >= SystemTime::UNIX_EPOCH)
            .map(|(_, path)| Arc::clone(path))
            .collect();
        for path in expired {
            self.remove(&path);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::time::Duration;

    #[test]
    fn usage_file_cache_reuses_unchanged_parse_and_reparses_changed_files() {
        let mut cache = UsageFileCache::default();
        let path = Path::new("usage.jsonl");
        let mtime = SystemTime::UNIX_EPOCH + Duration::from_secs(10);
        let parses = std::cell::Cell::new(0);

        let first = cache.get_or_parse(path, 10, mtime, || {
            parses.set(parses.get() + 1);
            vec![1u8]
        }, |_| 0);
        let second = cache.get_or_parse(path, 10, mtime, || {
            parses.set(parses.get() + 1);
            vec![2u8]
        }, |_| 0);
        assert!(Arc::ptr_eq(&first, &second));
        assert_eq!(parses.get(), 1);

        let changed = cache.get_or_parse(path, 11, mtime, || {
            parses.set(parses.get() + 1);
            vec![3u8]
        }, |_| 0);
        assert_eq!(changed.as_slice(), &[3]);
        assert_eq!(parses.get(), 2);
    }

    #[test]
    fn usage_file_cache_prunes_only_expired_entries() {
        let mut cache = UsageFileCache::default();
        let old = SystemTime::UNIX_EPOCH + Duration::from_secs(1);
        let new = SystemTime::UNIX_EPOCH + Duration::from_secs(100);
        for index in 0..4 {
            let path = PathBuf::from(format!("usage-{index}.jsonl"));
            cache.get_or_parse(&path, 1, if index == 0 { old } else { new }, || vec![index], |_| 0);
        }

        cache.prune_before(new);
        assert!(!cache.files.contains_key(Path::new("usage-0.jsonl")));
        assert!(cache.files.contains_key(Path::new("usage-1.jsonl")));
        assert_eq!(cache.files.len(), 3);
    }

    #[test]
    fn usage_file_cache_keeps_warm_new_files_stable_under_pressure() {
        let mut cache = UsageFileCache::with_byte_budget(1024);
        let time_a = SystemTime::UNIX_EPOCH + Duration::from_secs(10);
        let time_b = SystemTime::UNIX_EPOCH + Duration::from_secs(11);
        let path_a = Path::new("new-a.jsonl");
        let path_b = Path::new("new-b.jsonl");
        let parse_string = || {
            let mut value = String::with_capacity(256);
            value.push('x');
            vec![value]
        };
        let heap = |value: &String| value.capacity();
        let warm_a = cache.get_or_parse(path_a, 1, time_a, parse_string, heap);
        let warm_b = cache.get_or_parse(path_b, 1, time_b, parse_string, heap);
        for index in 0..2_000 {
            let path = PathBuf::from(format!("old-{index}.jsonl"));
            cache.get_or_parse(&path, 1, SystemTime::UNIX_EPOCH + Duration::from_secs(2), parse_string, heap);
        }
        assert!(Arc::ptr_eq(&warm_a, &cache.get_or_parse(path_a, 1, time_a, parse_string, heap)));
        assert!(Arc::ptr_eq(&warm_b, &cache.get_or_parse(path_b, 1, time_b, parse_string, heap)));
        assert!(cache.retained_bytes <= 1024);
        assert_eq!(cache.files.len(), 2);

        let oversized = cache.get_or_parse(
            Path::new("oversized.jsonl"), 1, SystemTime::UNIX_EPOCH + Duration::from_secs(13),
            || vec!["x".repeat(2048)], heap,
        );
        assert!(!oversized.is_empty());
        assert!(!cache.files.contains_key(Path::new("oversized.jsonl")));

        let path_c = Path::new("new-c.jsonl");
        let time_c = SystemTime::UNIX_EPOCH + Duration::from_secs(12);
        cache.get_or_parse(path_c, 1, time_c, parse_string, heap);
        assert!(!cache.files.contains_key(path_a));
        assert!(cache.files.contains_key(path_b));
        assert!(cache.files.contains_key(path_c));
        cache.prune_before(time_c);
        assert!(!cache.files.contains_key(path_b));
        assert!(cache.files.contains_key(path_c));
        let remaining = cache.files.get(path_c).expect("newest cache entry");
        assert_eq!(cache.retained_bytes, remaining.bytes);
    }

    #[test]
    fn usage_file_cache_keeps_the_newest_thousand_files() {
        let mut cache = UsageFileCache::<u8>::default();
        for index in 0..1_010u64 {
            let path = PathBuf::from(format!("usage-{index}.jsonl"));
            cache.get_or_parse(
                &path, 1, SystemTime::UNIX_EPOCH + Duration::from_secs(index), || vec![0], |_| 0,
            );
        }
        assert_eq!(cache.files.len(), USAGE_FILE_CACHE_MAX_FILES);
        assert!(cache.files.contains_key(Path::new("usage-1009.jsonl")));
    }

    #[test]
    fn caps_newest_files_and_byte_budget() {
        let t0 = SystemTime::UNIX_EPOCH;
        let mut files: Vec<(SystemTime, u64, u32)> = (0u32..600)
            .map(|i| (t0 + Duration::from_secs(u64::from(i)), 1024u64, i))
            .collect();
        cap_log_files_by_mtime(&mut files, |f| f.0, |f| f.1);
        assert!(files.len() <= LOG_SCAN_MAX_FILES);
        assert_eq!(files.len(), LOG_SCAN_MAX_FILES);
        // Newest ids survive.
        assert!(files.iter().any(|f| f.2 == 599));
        assert!(!files.iter().any(|f| f.2 == 0));
    }

    #[test]
    fn bounded_token_count_clamps_overflow() {
        assert_eq!(bounded_token_count(0), 0);
        assert_eq!(bounded_token_count(-3), 0);
        assert_eq!(bounded_token_count(12), 12);
        assert_eq!(bounded_token_count(i64::from(i32::MAX) + 1), i32::MAX);
        assert_eq!(bounded_token_json(Some(&serde_json::json!(3_000_000_000i64))), i32::MAX);
    }

    #[test]
    fn merge_daily_rows_sums_by_date_and_models() {
        let a = vec![DailyUsageRow {
            date: "2026-07-12".into(),
            input_tokens: 10,
            output_tokens: 5,
            cache_creation_tokens: 0,
            cache_read_tokens: 0,
            total_tokens: 15,
            total_cost: Some(1.0),
            cost_usd: Some(1.0),
            models: BTreeMap::from([(
                "m".into(),
                ModelDayUsage {
                    input_tokens: 0,
                    output_tokens: 15,
                    cache_creation_tokens: 0,
                    cache_read_tokens: 0,
                    total_tokens: 15,
                    total_cost: Some(1.0),
                },
            )]),
        }];
        let b = vec![DailyUsageRow {
            date: "2026-07-12".into(),
            input_tokens: 20,
            output_tokens: 10,
            cache_creation_tokens: 0,
            cache_read_tokens: 0,
            total_tokens: 30,
            total_cost: Some(0.5),
            cost_usd: Some(0.5),
            models: BTreeMap::from([(
                "m".into(),
                ModelDayUsage {
                    input_tokens: 0,
                    output_tokens: 30,
                    cache_creation_tokens: 0,
                    cache_read_tokens: 0,
                    total_tokens: 30,
                    total_cost: Some(0.5),
                },
            )]),
        }];
        let merged = merge_daily_rows(a, b);
        assert_eq!(merged.len(), 1);
        assert_eq!(merged[0].total_tokens, 45);
        assert_eq!(merged[0].total_cost, Some(1.5));
        assert_eq!(merged[0].models["m"].total_tokens, 45);
        assert_eq!(merged[0].models["m"].total_cost, Some(1.5));
    }

    #[test]
    fn day_key_uses_offset_calendar_not_utc() {
        // 2026-08-29 03:00:00 UTC = 2026-08-28 20:00 PDT (west of UTC, evening).
        let west = chrono::DateTime::<chrono::Utc>::from_timestamp(1_787_972_400, 0).unwrap();
        assert_eq!(west.format("%Y-%m-%d").to_string(), "2026-08-29");
        let pacific = chrono::FixedOffset::west_opt(7 * 3600).unwrap();
        assert_eq!(day_key_at_offset(&west, pacific), "2026-08-28");
        // 2026-08-28 16:00:00 UTC = 2026-08-29 01:00 JST (east of UTC, morning).
        let east = chrono::DateTime::<chrono::Utc>::from_timestamp(1_787_932_800, 0).unwrap();
        assert_eq!(east.format("%Y-%m-%d").to_string(), "2026-08-28");
        let tokyo = chrono::FixedOffset::east_opt(9 * 3600).unwrap();
        assert_eq!(day_key_at_offset(&east, tokyo), "2026-08-29");
        let expected = west
            .with_timezone(&chrono::Local)
            .format("%Y-%m-%d")
            .to_string();
        assert_eq!(local_day_key_from_offset(&west), expected);
    }
}

#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TokenBreakdown {
    pub input: i32,
    pub cache_write5m: i32,
    pub cache_write1h: i32,
    pub cache_read: i32,
    pub output: i32,
    #[serde(rename = "isFast")]
    pub is_fast: bool,
}

impl TokenBreakdown {
    pub fn total_tokens(&self) -> i32 {
        self.input + self.cache_write5m + self.cache_write1h + self.cache_read + self.output
    }
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelDayUsage {
    pub input_tokens: i32,
    pub output_tokens: i32,
    pub cache_creation_tokens: i32,
    pub cache_read_tokens: i32,
    pub total_tokens: i32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub total_cost: Option<f64>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DailyUsageRow {
    pub date: String,
    pub input_tokens: i32,
    pub output_tokens: i32,
    pub cache_creation_tokens: i32,
    pub cache_read_tokens: i32,
    pub total_tokens: i32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub total_cost: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cost_usd: Option<f64>,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub models: BTreeMap<String, ModelDayUsage>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LogScanStatus {
    Ok,
    NoData,
}

/// Calendar date in `offset` (`YYYY-MM-DD`). Unix/`Z` timestamps are UTC; plugins
/// match Today/Yesterday with local `Date` keys, so callers pass the machine offset.
#[cfg(test)]
fn day_key_at_offset(dt: &chrono::DateTime<chrono::Utc>, offset: chrono::FixedOffset) -> String {
    dt.with_timezone(&offset).format("%Y-%m-%d").to_string()
}

pub fn local_day_key_from_offset(dt: &chrono::DateTime<chrono::Utc>) -> String {
    dt.with_timezone(&chrono::Local).format("%Y-%m-%d").to_string()
}

pub fn since_local_midnight(days_back: i32) -> chrono::DateTime<chrono::Utc> {
    let date = chrono::Utc::now().date_naive() - chrono::Duration::days(days_back as i64);
    date.and_hms_opt(0, 0, 0).expect("midnight").and_utc()
}

pub fn expand_tilde(path: &str) -> std::path::PathBuf {
    let trimmed = path.trim();
    if trimmed == "~" {
        return dirs::home_dir().unwrap_or_else(|| std::path::PathBuf::from("."));
    }
    if let Some(rest) = trimmed.strip_prefix("~/") {
        if let Some(home) = dirs::home_dir() {
            return home.join(rest);
        }
    }
    std::path::PathBuf::from(trimmed)
}

pub fn host_query_response(status: LogScanStatus, daily: Vec<DailyUsageRow>) -> String {
    let status_str = match status {
        LogScanStatus::Ok => "ok",
        LogScanStatus::NoData => "no_data",
    };
    serde_json::json!({
        "status": status_str,
        "data": { "daily": daily }
    })
    .to_string()
}

fn sum_opt_f64(a: Option<f64>, b: Option<f64>) -> Option<f64> {
    match (a, b) {
        (None, None) => None,
        (a, b) => Some(a.unwrap_or(0.0) + b.unwrap_or(0.0)),
    }
}

/// Sum token/cost fields by date and merge per-model maps (native + pi fold-in).
pub fn merge_daily_rows(a: Vec<DailyUsageRow>, b: Vec<DailyUsageRow>) -> Vec<DailyUsageRow> {
    let mut by_date: BTreeMap<String, DailyUsageRow> = BTreeMap::new();
    for row in a.into_iter().chain(b) {
        if let Some(existing) = by_date.get_mut(&row.date) {
            existing.input_tokens += row.input_tokens;
            existing.output_tokens += row.output_tokens;
            existing.cache_creation_tokens += row.cache_creation_tokens;
            existing.cache_read_tokens += row.cache_read_tokens;
            existing.total_tokens += row.total_tokens;
            existing.total_cost = sum_opt_f64(existing.total_cost, row.total_cost);
            existing.cost_usd = sum_opt_f64(existing.cost_usd, row.cost_usd);
            for (model, usage) in row.models {
                match existing.models.get_mut(&model) {
                    Some(e) => {
                        e.input_tokens += usage.input_tokens;
                        e.output_tokens += usage.output_tokens;
                        e.cache_creation_tokens += usage.cache_creation_tokens;
                        e.cache_read_tokens += usage.cache_read_tokens;
                        e.total_tokens += usage.total_tokens;
                        e.total_cost = sum_opt_f64(e.total_cost, usage.total_cost);
                    }
                    None => {
                        existing.models.insert(model, usage);
                    }
                }
            }
        } else {
            by_date.insert(row.date.clone(), row);
        }
    }
    by_date.into_values().rev().collect()
}
