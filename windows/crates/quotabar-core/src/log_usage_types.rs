//! Shared types for native Claude/Codex log scanners (ccusage-compatible daily output).

use serde::Serialize;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::hash::{Hash, Hasher};
use std::io::{BufRead, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::SystemTime;

/// SIMD-accelerated byte substring search used to cheaply reject irrelevant log lines.
pub fn find_bytes(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    memchr::memmem::find(haystack, needle)
}

pub fn contains_bytes(haystack: &[u8], needle: &[u8]) -> bool {
    find_bytes(haystack, needle).is_some()
}

/// Invoke `line` for every complete or final unterminated line without allocating a
/// fresh String/Vec for each line. JSON parsers accept the retained trailing newline.
pub fn for_each_line(
    mut reader: impl BufRead,
    mut line: impl FnMut(&[u8]),
) -> std::io::Result<()> {
    let mut bytes = Vec::new();
    loop {
        bytes.clear();
        if reader.read_until(b'\n', &mut bytes)? == 0 {
            return Ok(());
        }
        line(&bytes);
    }
}

/// Newest-N file cap per scan pass (upstream #888 bound for large log trees). One file per agent
/// session or message means an ordinary month can hold thousands.
#[cfg(not(test))]
pub const LOG_SCAN_MAX_FILES: usize = 20_000;
#[cfg(test)]
pub const LOG_SCAN_MAX_FILES: usize = 500;
/// Soft byte budget for files considered in one pass (always keeps ≥1 file if any). Files are
/// streamed line by line, so this bounds time, not memory.
pub const LOG_SCAN_MAX_BYTES: u64 = 4 * 1024 * 1024 * 1024;
pub const USAGE_FILE_CACHE_MAX_FILES: usize = 2 * LOG_SCAN_MAX_FILES;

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
    let found = files.len();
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
    if kept.len() < found {
        log::warn!("Usage history is too large to read in full: {} of {found} log files read", kept.len());
    }
    *files = kept;
}

/// Calls `file` for every `.jsonl` file under `root`. Linked folders are followed, and each real
/// folder is read once, so a symlink or Windows junction pointing back up the tree cannot repeat it.
pub fn walk_jsonl(root: &Path, mut file: impl FnMut(PathBuf, u64, SystemTime)) {
    let mut seen = HashSet::new();
    let mut pending = vec![root.to_path_buf()];
    while let Some(dir) = pending.pop() {
        let Ok(real) = std::fs::canonicalize(&dir) else { continue };
        if !seen.insert(real) {
            continue;
        }
        let Ok(entries) = std::fs::read_dir(&dir) else { continue };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                pending.push(path);
            } else if path.extension().is_some_and(|e| e == "jsonl") {
                if let Ok(meta) = entry.metadata() {
                    file(path, meta.len(), meta.modified().unwrap_or(SystemTime::UNIX_EPOCH));
                }
            }
        }
    }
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

/// Cheap content fingerprint for cache validation: size plus up to five 4 KiB samples
/// spread across the file. JSONL appends change the tail sample, while same-size rewrites
/// are caught without paying the cost of hashing every byte on each refresh.
pub fn usage_file_fingerprint(path: &Path, size: u64) -> u64 {
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    size.hash(&mut hasher);
    let Ok(mut file) = std::fs::File::open(path) else {
        // Force a fresh parse attempt for unreadable files rather than reusing stale data.
        SystemTime::now().hash(&mut hasher);
        return hasher.finish();
    };
    const SAMPLE: u64 = 4096;
    let offsets: &[u64] = if size <= SAMPLE {
        &[0]
    } else {
        &[0, size / 4, size / 2, (size * 3) / 4, size - SAMPLE]
    };
    let mut buf = [0u8; SAMPLE as usize];
    for &offset in offsets {
        let len = SAMPLE.min(size.saturating_sub(offset)) as usize;
        if len == 0 || file.seek(SeekFrom::Start(offset)).is_err() {
            continue;
        }
        if file.read_exact(&mut buf[..len]).is_ok() {
            hasher.write(&buf[..len]);
        }
    }
    hasher.finish()
}


/// Whole-scan memo for providers whose output is deterministic for an exact set of
/// fingerprinted input files. Rows are small (one per day), while input events can number
/// in the hundreds of thousands, so cloning rows is far cheaper than re-folding events.
pub struct ScanResultCache {
    key: String,
    rows: Vec<DailyUsageRow>,
}

impl ScanResultCache {
    pub fn lookup(cache: &Mutex<Option<ScanResultCache>>, key: &str) -> Option<Vec<DailyUsageRow>> {
        let guard = cache.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        guard.as_ref().filter(|cached| cached.key == key).map(|cached| cached.rows.clone())
    }

    pub fn store(cache: &Mutex<Option<ScanResultCache>>, key: String, rows: &[DailyUsageRow]) {
        *cache.lock().unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(Self {
            key,
            rows: rows.to_vec(),
        });
    }
}

pub fn usage_scan_result_key(
    since: chrono::DateTime<chrono::Utc>,
    pricing_revision: u64,
    file_tokens: impl Iterator<Item = String>,
) -> String {
    // Rows are grouped by local calendar day. Including the active offset prevents a
    // long-running process from reusing rows after the machine crosses time zones.
    let local_offset = chrono::Local::now().offset().local_minus_utc();
    format!(
        "{}:{}:{}:{}",
        since.timestamp_micros(),
        pricing_revision,
        local_offset,
        file_tokens.collect::<Vec<_>>().join("|")
    )
}

pub fn usage_scan_file_token(path: &Path, size: u64, mtime: SystemTime) -> String {
    format!(
        "{}:{}:{:?}:{:x}",
        path.to_string_lossy(),
        size,
        mtime,
        usage_file_fingerprint(path, size)
    )
}

const USAGE_FILE_CACHE_MAX_BYTES: usize = 32 * 1024 * 1024;

pub struct UsageFileCache<T> {
    files: HashMap<Arc<str>, CachedUsageFile<T>>,
    oldest_first: BTreeSet<(SystemTime, Arc<str>)>,
    retained_bytes: usize,
    max_bytes: usize,
    entry_heap_bytes: Option<fn(&T) -> usize>,
}

struct CachedUsageFile<T> {
    size: u64,
    mtime: SystemTime,
    fingerprint: u64,
    entries: Arc<Vec<T>>,
    bytes: usize,
}

impl<T> Default for UsageFileCache<T> {
    fn default() -> Self {
        Self {
            files: HashMap::new(),
            oldest_first: BTreeSet::new(),
            retained_bytes: 0,
            max_bytes: USAGE_FILE_CACHE_MAX_BYTES,
            entry_heap_bytes: None,
        }
    }
}

impl<T> UsageFileCache<T> {
    pub fn with_heap_bytes(entry_heap_bytes: fn(&T) -> usize) -> Self {
        Self { entry_heap_bytes: Some(entry_heap_bytes), ..Self::default() }
    }

    pub fn get_or_parse(
        &mut self,
        path: &Path,
        size: u64,
        mtime: SystemTime,
        parse: impl FnOnce() -> Vec<T>,
    ) -> Arc<Vec<T>> {
        self.get_or_parse_cached(&path.to_string_lossy(), path, size, mtime, || {
            Ok::<_, std::convert::Infallible>(parse())
        }).unwrap()
    }

    pub fn try_get_or_parse<E>(
        &mut self,
        path: &Path,
        size: u64,
        mtime: SystemTime,
        parse: impl FnOnce() -> Result<Vec<T>, E>,
    ) -> Result<Arc<Vec<T>>, E> {
        self.get_or_parse_cached(&path.to_string_lossy(), path, size, mtime, parse)
    }

    /// Include any external parser inputs in `key` (for example, the default model).
    pub fn get_or_parse_with_key(
        &mut self,
        key: String,
        path: &Path,
        size: u64,
        mtime: SystemTime,
        parse: impl FnOnce() -> Vec<T>,
    ) -> Arc<Vec<T>> {
        self.get_or_parse_cached(&key, path, size, mtime, || Ok::<_, std::convert::Infallible>(parse())).unwrap()
    }

    fn get_or_parse_cached<E>(
        &mut self,
        key: &str,
        path: &Path,
        size: u64,
        mtime: SystemTime,
        parse: impl FnOnce() -> Result<Vec<T>, E>,
    ) -> Result<Arc<Vec<T>>, E> {
        let fingerprint = usage_file_fingerprint(path, size);
        if let Some(cached) = self.files.get(key) {
            if cached.size == size && cached.mtime == mtime && cached.fingerprint == fingerprint {
                return Ok(Arc::clone(&cached.entries));
            }
            self.remove(key);
        }

        let entries = Arc::new(parse()?);
        let fixed = std::mem::size_of::<CachedUsageFile<T>>()
            + std::mem::size_of::<(SystemTime, Arc<str>)>()
            + std::mem::size_of::<Vec<T>>();
        let mut bytes = fixed
            .saturating_add(key.len())
            .saturating_add(entries.capacity().saturating_mul(std::mem::size_of::<T>()));
        if let Some(heap_bytes) = self.entry_heap_bytes {
            for entry in entries.iter() {
                if bytes > self.max_bytes {
                    break;
                }
                bytes = bytes.saturating_add(heap_bytes(entry));
            }
        }
        if bytes > self.max_bytes {
            return Ok(entries);
        }

        // An older overflow file still contributes to this scan. Keep newer parses warm
        // and plan eviction before touching the cache so a rejected candidate changes nothing.
        let mut available = self.max_bytes - self.retained_bytes;
        let mut slots = USAGE_FILE_CACHE_MAX_FILES - self.files.len();
        let mut evictions = 0;
        for (cached_time, cached_key) in &self.oldest_first {
            if available >= bytes && slots > 0 {
                break;
            }
            if (*cached_time, cached_key.as_ref()) >= (mtime, key) {
                break;
            }
            available += self.files[cached_key.as_ref()].bytes;
            slots += 1;
            evictions += 1;
        }
        if available < bytes || slots == 0 {
            return Ok(entries);
        }
        for _ in 0..evictions {
            self.remove_oldest();
        }

        let key = Arc::<str>::from(key);
        self.oldest_first.insert((mtime, Arc::clone(&key)));
        self.retained_bytes += bytes;
        self.files.insert(
            key,
            CachedUsageFile {
                size,
                mtime,
                fingerprint,
                entries: Arc::clone(&entries),
                bytes,
            },
        );
        Ok(entries)
    }

    fn remove(&mut self, key: &str) {
        if let Some((key, cached)) = self.files.remove_entry(key) {
            self.oldest_first.remove(&(cached.mtime, key));
            self.retained_bytes -= cached.bytes;
        }
    }

    fn remove_oldest(&mut self) {
        let (_, key) = self.oldest_first.pop_first().expect("cache eviction has an entry");
        let cached = self.files.remove(key.as_ref()).expect("eviction key is cached");
        self.retained_bytes -= cached.bytes;
    }

    pub fn finish_scan(
        &mut self,
        scanned_paths: &HashSet<String>,
        reusable_mtime: impl Fn(&SystemTime) -> bool,
        max_files: usize,
    ) {
        let expired: Vec<_> = self.files
            .iter()
            .filter(|(key, cached)| {
                !scanned_paths.contains(key.as_ref()) && !reusable_mtime(&cached.mtime)
            })
            .map(|(key, _)| Arc::clone(key))
            .collect();
        for key in expired {
            self.remove(&key);
        }
        while self.files.len() > max_files {
            self.remove_oldest();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::time::Duration;

    #[test]
    fn expand_tilde_handles_windows_separator() {
        let home = dirs::home_dir().expect("home dir");
        assert_eq!(expand_tilde(r"~\.claude"), home.join(".claude"));
        assert_eq!(expand_tilde("~"), home);
    }

    #[test]
    fn usage_file_cache_reuses_unchanged_parse_and_reparses_changed_files() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("usage.jsonl");
        std::fs::write(&path, b"0123456789").unwrap();
        let mut cache = UsageFileCache::default();
        let mtime = SystemTime::UNIX_EPOCH + Duration::from_secs(10);
        let parses = std::cell::Cell::new(0);

        let first = cache.get_or_parse(&path, 10, mtime, || {
            parses.set(parses.get() + 1);
            vec![1u8]
        });
        let second = cache.get_or_parse(&path, 10, mtime, || {
            parses.set(parses.get() + 1);
            vec![2u8]
        });
        assert!(Arc::ptr_eq(&first, &second));
        assert_eq!(parses.get(), 1);

        std::fs::write(&path, b"01234567890").unwrap();
        let changed = cache.get_or_parse(&path, 11, mtime, || {
            parses.set(parses.get() + 1);
            vec![3u8]
        });
        assert_eq!(changed.as_slice(), &[3]);
        assert_eq!(parses.get(), 2);
    }

    #[test]
    fn usage_file_cache_fingerprint_catches_same_size_rewrite() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("usage.jsonl");
        std::fs::write(&path, b"abcdefghij").unwrap();
        let mut cache = UsageFileCache::default();
        let mtime = SystemTime::UNIX_EPOCH + Duration::from_secs(10);
        let first = cache.get_or_parse(&path, 10, mtime, || vec![1u8]);
        std::fs::write(&path, b"bbcdefghij").unwrap();
        let second = cache.get_or_parse(&path, 10, mtime, || vec![2u8]);
        assert_eq!(first.as_slice(), &[1]);
        assert_eq!(second.as_slice(), &[2]);
    }

    #[test]
    fn usage_file_cache_key_variant_separates_external_parser_inputs() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("usage.jsonl");
        std::fs::write(&path, b"0123456789").unwrap();
        let mut cache = UsageFileCache::default();
        let mtime = SystemTime::UNIX_EPOCH + Duration::from_secs(10);
        let first = cache.get_or_parse_with_key("log\u{1f}model-a".into(), &path, 10, mtime, || vec![1u8]);
        let second = cache.get_or_parse_with_key("log\u{1f}model-b".into(), &path, 10, mtime, || vec![2u8]);
        let first_again = cache.get_or_parse_with_key("log\u{1f}model-a".into(), &path, 10, mtime, || vec![3u8]);
        assert_eq!(first.as_slice(), &[1]);
        assert_eq!(second.as_slice(), &[2]);
        assert!(Arc::ptr_eq(&first, &first_again));
    }

    #[test]
    fn usage_file_cache_retains_reusable_entries_and_evicts_expired_or_overflow() {
        let mut cache = UsageFileCache::default();
        let old = SystemTime::UNIX_EPOCH + Duration::from_secs(1);
        let new = SystemTime::UNIX_EPOCH + Duration::from_secs(100);
        for index in 0..4 {
            let path = PathBuf::from(format!("usage-{index}.jsonl"));
            cache.get_or_parse(&path, 1, if index == 0 { old } else { new }, || vec![index]);
        }

        cache.finish_scan(&HashSet::new(), |mtime| *mtime == new, 3);
        assert!(!cache.files.contains_key("usage-0.jsonl"));
        assert!(cache.files.contains_key("usage-1.jsonl"));
        assert_eq!(cache.files.len(), 3);
    }

    #[test]
    fn usage_file_cache_bounds_heap_and_keeps_overflow_available() {
        let root = tempfile::tempdir().unwrap();
        let mut cache = UsageFileCache::with_heap_bytes(String::capacity);
        cache.max_bytes = 1024;
        let new = SystemTime::UNIX_EPOCH + Duration::from_secs(2);
        let old = SystemTime::UNIX_EPOCH + Duration::from_secs(1);
        let parse = || vec!["x".repeat(600)];
        let warm_path = root.path().join("warm");
        std::fs::write(&warm_path, []).unwrap();
        let warm = cache.get_or_parse(&warm_path, 0, new, parse);

        for i in 0..100 {
            let path = root.path().join(format!("old-{i}"));
            assert_eq!(cache.get_or_parse(&path, 0, old, parse)[0].len(), 600);
        }
        let oversized = cache.get_or_parse(&root.path().join("huge"), 0, new, || vec!["x".repeat(2000)]);
        assert_eq!(oversized[0].len(), 2000);
        let reused = cache.get_or_parse(&warm_path, 0, new, || panic!("warm file was evicted"));
        assert!(Arc::ptr_eq(&warm, &reused));

        let newest = new + Duration::from_secs(1);
        let newest_path = root.path().join("newest");
        cache.get_or_parse(&newest_path, 0, newest, parse);
        assert_eq!(cache.files.len(), 1);
        assert!(cache.files.contains_key(newest_path.to_str().unwrap()));
        assert!(cache.retained_bytes <= cache.max_bytes);
    }

    #[test]
    fn caps_newest_files_and_byte_budget() {
        let t0 = SystemTime::UNIX_EPOCH;
        let newest = LOG_SCAN_MAX_FILES as u32 + 99;
        let mut files: Vec<(SystemTime, u64, u32)> = (0u32..=newest)
            .map(|i| (t0 + Duration::from_secs(u64::from(i)), 1024u64, i))
            .collect();
        cap_log_files_by_mtime(&mut files, |f| f.0, |f| f.1);
        assert!(files.len() <= LOG_SCAN_MAX_FILES);
        assert_eq!(files.len(), LOG_SCAN_MAX_FILES);
        // Newest ids survive.
        assert!(files.iter().any(|f| f.2 == newest));
        assert!(!files.iter().any(|f| f.2 == 0));
    }

    #[cfg(unix)]
    fn link_dir(target: &Path, link: &Path) {
        std::os::unix::fs::symlink(target, link).unwrap();
    }

    #[cfg(windows)]
    fn link_dir(target: &Path, link: &Path) {
        // A junction, because creating a symlink needs extra rights on Windows.
        let status = std::process::Command::new("cmd").args(["/C", "mklink", "/J"]).arg(link).arg(target).status();
        assert!(status.unwrap().success());
    }

    #[test]
    fn linked_folders_are_read_once_and_cannot_loop() {
        let temp = tempfile::TempDir::new().unwrap();
        let base = temp.path();
        let root = base.join("projects");
        std::fs::create_dir_all(root.join("a")).unwrap();
        std::fs::create_dir_all(base.join("elsewhere")).unwrap();
        std::fs::write(root.join("a").join("one.jsonl"), "1").unwrap();
        std::fs::write(base.join("elsewhere").join("two.jsonl"), "2").unwrap();
        link_dir(&root, &root.join("a").join("loop"));
        link_dir(&base.join("elsewhere"), &root.join("moved"));

        let mut names = Vec::new();
        walk_jsonl(&root, |path, _, _| names.push(path.file_name().unwrap().to_string_lossy().into_owned()));
        names.sort();
        assert_eq!(names, ["one.jsonl", "two.jsonl"]);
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
    pub input_tokens: i64,
    pub output_tokens: i64,
    pub cache_creation_tokens: i64,
    pub cache_read_tokens: i64,
    pub total_tokens: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub total_cost: Option<f64>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DailyUsageRow {
    pub date: String,
    pub input_tokens: i64,
    pub output_tokens: i64,
    pub cache_creation_tokens: i64,
    pub cache_read_tokens: i64,
    pub total_tokens: i64,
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
    Incomplete,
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
    let date = chrono::Local::now().date_naive() - chrono::Duration::days(i64::from(days_back));
    local_day_start(date)
}

pub fn log_scan_start(since: &str) -> chrono::DateTime<chrono::Utc> {
    let digits: String = since.chars().filter(char::is_ascii_digit).take(8).collect();
    if digits.len() != 8 {
        return since_local_midnight(30);
    }
    chrono::NaiveDate::parse_from_str(&digits, "%Y%m%d")
        .map(local_day_start)
        .unwrap_or_else(|_| since_local_midnight(30))
}

pub fn local_day_start(date: chrono::NaiveDate) -> chrono::DateTime<chrono::Utc> {
    use chrono::{Duration, Local, NaiveTime, TimeZone, Utc};

    let midnight = date.and_time(NaiveTime::MIN);
    // A calendar offset change can skip midnight or the entire date. Find the first valid
    // local minute, keeping the earlier occurrence when the clock moves backward.
    for minutes in 0..=24 * 60 {
        let Some(candidate) = midnight.checked_add_signed(Duration::minutes(minutes)) else { break };
        if let Some(local) = Local.from_local_datetime(&candidate).earliest() {
            return local.with_timezone(&Utc);
        }
    }
    midnight.and_utc()
}

pub fn expand_tilde(path: &str) -> std::path::PathBuf {
    let trimmed = path.trim();
    if trimmed == "~" {
        return dirs::home_dir().unwrap_or_else(|| std::path::PathBuf::from("."));
    }
    if let Some(rest) = trimmed
        .strip_prefix("~/")
        .or_else(|| trimmed.strip_prefix("~\\"))
    {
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
        LogScanStatus::Incomplete => "incomplete",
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
