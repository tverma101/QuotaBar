//! Native Claude Code session log scanner (ports upstream ClaudeLogUsageScanner).

use crate::log_usage_types::{
    DailyUsageRow, LogScanStatus, ModelDayUsage, TokenBreakdown, cap_log_files_by_mtime,
    expand_tilde, host_query_response, local_day_key_from_offset, merge_daily_rows,
    warn_unreadable_usage_file, UsageFileCache, USAGE_FILE_CACHE_MAX_FILES,
    ScanResultCache, contains_bytes, usage_scan_file_token, usage_scan_result_key,
};
use crate::model_pricing::{ModelPricing, default_pricing};
use chrono::{DateTime, Utc};
use serde_json::Value;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

static FILE_CACHE: Mutex<Option<UsageFileCache<ClaudeEntry>>> = Mutex::new(None);
static SCAN_RESULT_CACHE: Mutex<Option<ScanResultCache>> = Mutex::new(None);


#[derive(Clone)]
struct ClaudeEntry {
    timestamp: DateTime<Utc>,
    tokens: TokenBreakdown,
    message_id: Option<String>,
    request_id: Option<String>,
    is_sidechain: bool,
    has_speed: bool,
    cost_usd: Option<f64>,
    model: Option<String>,
}

struct DiscoveredFile {
    path: PathBuf,
    size: u64,
    mtime: SystemTime,
}

pub fn query_daily_since(since_compact: &str, home_path: Option<&str>) -> (LogScanStatus, Vec<DailyUsageRow>) {
    let since = parse_since(since_compact);
    let pricing = default_pricing();
    let native = scan_since(since, home_path, pricing).unwrap_or_default();
    let pi = crate::pi_usage_scanner::query_daily_for_card("claude", since_compact);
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
    let (status, daily) = query_daily_since(since, home_path);
    host_query_response(status, daily)
}

/// The queried `YYYYMMDD` is a local calendar date (plugins format it from
/// their local today), so its cutoff is that date's local midnight. Missing
/// or impossible dates fall back to a bounded 30-day-back local window.
fn parse_since(since: &str) -> DateTime<Utc> {
    crate::log_usage_types::since_from_compact(since, 30)
}

#[cfg(test)]
fn scan(days_back: i32, home_path: Option<&str>, pricing: &ModelPricing) -> Option<Vec<DailyUsageRow>> {
    scan_since(crate::log_usage_types::since_local_midnight(days_back), home_path, pricing)
}

fn scan_since(since: DateTime<Utc>, home_path: Option<&str>, pricing: &ModelPricing) -> Option<Vec<DailyUsageRow>> {
    scan_roots(&claude_roots(home_path), since, pricing)
}

fn scan_roots(roots: &[PathBuf], since: DateTime<Utc>, pricing: &ModelPricing) -> Option<Vec<DailyUsageRow>> {
    let files = usage_files(roots);
    if files.is_empty() {
        return None;
    }
    let result_key = usage_scan_result_key(
        since,
        pricing.revision(),
        files.iter().filter(|file| !file_mtime_before(&file.mtime, since)).map(|file| {
            usage_scan_file_token(&file.path, file.size, file.mtime)
        }),
    );
    if let Some(rows) = ScanResultCache::lookup(&SCAN_RESULT_CACHE, &result_key) {
        return Some(rows);
    }
    let mut cached_entry_files = Vec::new();
    if let Ok(mut guard) = FILE_CACHE.lock() {
        let cache = guard.get_or_insert_with(|| {
            UsageFileCache::with_heap_bytes(|entry| {
                entry.message_id.as_ref().map_or(0, String::capacity)
                    + entry.request_id.as_ref().map_or(0, String::capacity)
                    + entry.model.as_ref().map_or(0, String::capacity)
            })
        });
        let mut scanned_paths = HashSet::new();
        for file in &files {
            if file_mtime_before(&file.mtime, since) {
                continue;
            }
            scanned_paths.insert(file.path.to_string_lossy().to_string());
            let file_entries = cache.get_or_parse(&file.path, file.size, file.mtime, || {
                parse_file(&file.path)
            });
            cached_entry_files.push(file_entries);
        }
        cache.finish_scan(
            &scanned_paths,
            |mtime| !file_mtime_before(mtime, since),
            USAGE_FILE_CACHE_MAX_FILES,
        );
    }
    let entries = cached_entry_files
        .iter()
        .flat_map(|entries| entries.iter().filter(|entry| entry.timestamp >= since));
    let rows = aggregate(dedup(entries), since, pricing);
    ScanResultCache::store(&SCAN_RESULT_CACHE, result_key, &rows);
    Some(rows)
}


fn claude_roots(home_path: Option<&str>) -> Vec<PathBuf> {
    let configured = std::env::var("CLAUDE_CONFIG_DIR").ok();
    let configured = home_path.filter(|s| !s.trim().is_empty()).or(configured.as_deref());
    let home = dirs::home_dir();
    let xdg = std::env::var("XDG_CONFIG_HOME").ok().filter(|s| !s.is_empty());
    #[cfg(windows)]
    let desktop = windows_desktop_roots(dirs::config_dir().as_deref(), dirs::data_local_dir().as_deref());
    #[cfg(not(windows))]
    let desktop: Vec<_> = home.iter().map(|home| home.join("Library/Application Support/Claude")).collect();
    claude_roots_for(configured, home.as_deref(), xdg.as_deref(), &desktop)
}

fn claude_roots_for(
    configured: Option<&str>,
    home: Option<&Path>,
    xdg: Option<&str>,
    desktop: &[PathBuf],
) -> Vec<PathBuf> {
    let mut roots = Vec::new();
    let mut seen = HashSet::new();

    fn push_root(roots: &mut Vec<PathBuf>, seen: &mut HashSet<PathBuf>, url: PathBuf) {
        if url.join("projects").is_dir() {
            let key = fs::canonicalize(&url).unwrap_or_else(|_| url.clone());
            if seen.insert(key) {
                roots.push(url);
            }
        }
    }

    if let Some(raw) = configured.filter(|s| !s.trim().is_empty()) {
        for part in raw.split(',') {
            let part = part.trim();
            if part.is_empty() {
                continue;
            }
            let mut url = expand_tilde(part);
            if url.file_name().is_some_and(|n| n == "projects") && url.is_dir() {
                if let Some(parent) = url.parent() {
                    url = parent.to_path_buf();
                }
            }
            push_root(&mut roots, &mut seen, url);
        }
        if roots.is_empty() {
            log::debug!("configured Claude roots contain no projects directories");
        }
    } else if let Some(home) = home {
        let xdg = xdg.map(expand_tilde).unwrap_or_else(|| home.join(".config"));
        push_root(&mut roots, &mut seen, xdg.join("claude"));
        push_root(&mut roots, &mut seen, home.join(".claude"));
    }
    for dir in desktop {
        for sandbox in cowork_claude_dirs(&dir.join("local-agent-mode-sessions")) {
            push_root(&mut roots, &mut seen, sandbox);
        }
    }

    roots
}

#[cfg(any(windows, test))]
fn windows_desktop_roots(roaming: Option<&Path>, local: Option<&Path>) -> Vec<PathBuf> {
    let mut roots = Vec::new();
    if let Some(local) = local {
        roots.push(local.join("Claude-Data/claude_pzs8sxrjxfjjc"));
        roots.push(local.join("Packages/Claude_pzs8sxrjxfjjc/LocalCache/Roaming/Claude"));
    }
    if let Some(roaming) = roaming {
        roots.push(roaming.join("Claude"));
    }
    roots
}

fn cowork_claude_dirs(base: &Path) -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    let Ok(groups) = fs::read_dir(base) else {
        return vec![];
    };
    for group in groups.flatten() {
        let Ok(subs) = fs::read_dir(group.path()) else {
            continue;
        };
        for sub in subs.flatten() {
            let Ok(sessions) = fs::read_dir(sub.path()) else {
                continue;
            };
            for session in sessions.flatten() {
                let path = session.path();
                if session.file_name() == "agent" && let Ok(children) = fs::read_dir(&path) {
                    dirs.extend(children.flatten().map(|entry| entry.path().join(".claude")));
                }
                dirs.push(path.join(".claude"));
            }
        }
    }
    dirs.sort();
    dirs
}

fn usage_files(roots: &[PathBuf]) -> Vec<DiscoveredFile> {
    let mut files = Vec::new();
    for root in roots {
        walk_jsonl(&root.join("projects"), &mut files);
    }
    cap_log_files_by_mtime(&mut files, |f| f.mtime, |f| f.size);
    // Stable path order for keep-first dedup after the newest-N / byte cap.
    files.sort_by(|a, b| a.path.cmp(&b.path));
    files
}

fn walk_jsonl(dir: &Path, out: &mut Vec<DiscoveredFile>) {
    crate::log_usage_types::walk_jsonl(dir, |path, size, mtime| out.push(DiscoveredFile { path, size, mtime }));
}

fn file_mtime_before(mtime: &SystemTime, since: DateTime<Utc>) -> bool {
    let Ok(duration) = mtime.duration_since(SystemTime::UNIX_EPOCH) else {
        return false;
    };
    let Some(file_dt) = DateTime::<Utc>::from_timestamp(duration.as_secs() as i64, 0) else {
        return false;
    };
    file_dt < since
}

fn parse_file(path: &Path) -> Vec<ClaudeEntry> {
    let mut reader = match fs::File::open(path) {
        Ok(file) => BufReader::new(file),
        Err(_) => {
            warn_unreadable_usage_file(path);
            return vec![];
        }
    };
    let marker = br#""usage""#;
    let mut entries = Vec::new();
    let mut line = Vec::new();
    loop {
        match reader.read_until(b'\n', &mut line) {
            Ok(0) => break,
            Ok(_) => {}
            Err(_) => {
                warn_unreadable_usage_file(path);
                return vec![];
            }
        }
        if contains_bytes(&line, marker) {
            entries.extend(parse_entries(&line));
        }
        line.clear();
    }
    entries
}

/// Parent entry from top-level usage; advisor_message iterations become extra entries.
fn parse_entries(line: &[u8]) -> Vec<ClaudeEntry> {
    let Ok(v) = serde_json::from_slice::<Value>(line) else {
        return vec![];
    };
    if v.get("type").is_some_and(|kind| kind.as_str() != Some("assistant")) {
        return vec![];
    }
    let Some(timestamp_raw) = v.get("timestamp").and_then(|t| t.as_str()) else {
        return vec![];
    };
    let Some(timestamp) = parse_iso_timestamp(timestamp_raw) else {
        return vec![];
    };
    let Some(message) = v.get("message") else {
        return vec![];
    };
    let Some(usage) = message.get("usage") else {
        return vec![];
    };
    let Some((tokens, has_speed)) = token_breakdown(usage) else {
        return vec![];
    };
    if !is_valid_entry(&v, message) {
        return vec![];
    }
    let model = message
        .get("model")
        .and_then(|m| m.as_str())
        .filter(|m| *m != "<synthetic>")
        .map(str::to_string);
    let message_id = message
        .get("id")
        .and_then(|id| id.as_str())
        .map(str::to_string);
    let request_id = v
        .get("requestId")
        .and_then(|id| id.as_str())
        .map(str::to_string);
    let is_sidechain = v
        .get("isSidechain")
        .and_then(|b| b.as_bool())
        .unwrap_or(false);
    let cost_usd = match v.get("costUSD").filter(|c| !c.is_null()) {
        Some(value) => match value.as_f64().filter(|cost| (0.0..=1e12).contains(cost)) {
            Some(cost) => Some(cost),
            None => return vec![],
        },
        None => None,
    };

    let parent = ClaudeEntry {
        timestamp,
        tokens,
        message_id: message_id.clone(),
        request_id: request_id.clone(),
        is_sidechain,
        has_speed,
        cost_usd,
        model,
    };

    let Some(iterations) = usage.get("iterations").and_then(|i| i.as_array()) else {
        return vec![parent];
    };

    let mut entries = vec![parent];
    let mut advisor_index = 0usize;
    for iteration in iterations {
        if iteration.get("type").and_then(|t| t.as_str()) != Some("advisor_message") {
            continue;
        }
        let advisor_model = iteration
            .get("model")
            .and_then(|m| m.as_str())
            .map(str::trim)
            .filter(|m| !m.is_empty())
            .map(str::to_string);
        let Some((advisor_tokens, advisor_has_speed)) = token_breakdown(iteration) else {
            continue;
        };
        entries.push(ClaudeEntry {
            timestamp,
            tokens: advisor_tokens,
            message_id: message_id
                .as_ref()
                .map(|id| format!("{id}:advisor:{advisor_index}")),
            request_id: request_id.clone(),
            is_sidechain,
            has_speed: advisor_has_speed,
            cost_usd: None,
            model: advisor_model,
        });
        advisor_index += 1;
    }
    entries
}

fn token_breakdown(usage: &Value) -> Option<(TokenBreakdown, bool)> {
    let input = nonnegative_token_count(usage.get("input_tokens")?)?;
    let output = nonnegative_token_count(usage.get("output_tokens")?)?;
    let speed = match usage.get("speed").filter(|s| !s.is_null()) {
        Some(value) => Some(value.as_str().filter(|s| matches!(*s, "fast" | "standard"))?),
        None => None,
    };
    let (cache_write5m, cache_write1h) = if let Some(cache_creation) = usage.get("cache_creation").filter(|c| !c.is_null()) {
        let cache_creation = cache_creation.as_object()?;
        (
            optional_token_count(cache_creation.get("ephemeral_5m_input_tokens"))?,
            optional_token_count(cache_creation.get("ephemeral_1h_input_tokens"))?,
        )
    } else {
        (
            optional_token_count(usage.get("cache_creation_input_tokens"))?,
            0,
        )
    };
    Some((
        TokenBreakdown {
            input,
            cache_write5m,
            cache_write1h,
            cache_read: optional_token_count(usage.get("cache_read_input_tokens"))?,
            output,
            is_fast: speed == Some("fast"),
        },
        speed.is_some(),
    ))
}

fn nonnegative_token_count(value: &Value) -> Option<i32> {
    let count = value.as_f64()?;
    if !(0.0..=1e15).contains(&count) || count.fract() != 0.0 {
        return None;
    }
    Some(count as i32)
}

fn optional_token_count(value: Option<&Value>) -> Option<i32> {
    match value.filter(|v| !v.is_null()) {
        Some(value) => nonnegative_token_count(value),
        None => Some(0),
    }
}

fn is_valid_entry(object: &Value, message: &Value) -> bool {
    if let Some(version) = object.get("version") {
        if !version.as_str().is_some_and(is_semver_prefix) {
            return false;
        }
    }
    for value in [object.get("sessionId"), object.get("requestId"), message.get("id")].into_iter().flatten() {
        if !value.as_str().is_some_and(|text| !text.is_empty()) {
            return false;
        }
    }
    !object.get("isSidechain").is_some_and(|v| !v.is_boolean())
        && !message.get("model").is_some_and(|v| !v.as_str().is_some_and(|s| !s.trim().is_empty()))
}

fn is_semver_prefix(value: &str) -> bool {
    let parts: Vec<&str> = value.split('.').collect();
    parts.len() >= 3
        && parts[0].chars().all(|c| c.is_ascii_digit())
        && parts[1].chars().all(|c| c.is_ascii_digit())
        && parts[2]
            .chars()
            .next()
            .is_some_and(|c| c.is_ascii_digit())
}

pub fn parse_iso_timestamp(raw: &str) -> Option<DateTime<Utc>> {
    DateTime::parse_from_rfc3339(raw).ok().map(|dt| dt.with_timezone(&Utc))
}

#[derive(Clone, Copy, Hash, PartialEq, Eq)]
struct ExactKey<'a> {
    message_id: &'a str,
    request_id: Option<&'a str>,
}

fn dedup<'a>(entries: impl IntoIterator<Item = &'a ClaudeEntry>) -> Vec<&'a ClaudeEntry> {
    let mut deduped = Vec::new();
    let mut exact_index: HashMap<ExactKey<'a>, usize> = HashMap::new();
    let mut message_index: HashMap<&'a str, Vec<usize>> = HashMap::new();

    for entry in entries {
        let Some(message_id) = entry.message_id.as_deref() else {
            deduped.push(entry);
            continue;
        };
        let key = ExactKey {
            message_id,
            request_id: entry.request_id.as_deref(),
        };
        let collision = exact_index.get(&key).copied().or_else(|| {
            message_index.get(message_id).and_then(|indices| {
                indices.iter().copied().find(|&idx| {
                    entry.is_sidechain || deduped[idx].is_sidechain
                })
            })
        });

        if let Some(index) = collision {
            if should_replace(entry, deduped[index]) {
                let old = deduped[index];
                if let Some(old_id) = old.message_id.as_deref() {
                    exact_index.remove(&ExactKey {
                        message_id: old_id,
                        request_id: old.request_id.as_deref(),
                    });
                }
                deduped[index] = entry;
                exact_index.insert(key, index);
            }
            continue;
        }

        let index = deduped.len();
        deduped.push(entry);
        exact_index.insert(key, index);
        message_index.entry(message_id).or_default().push(index);
    }
    deduped
}

fn should_replace(candidate: &ClaudeEntry, existing: &ClaudeEntry) -> bool {
    if candidate.is_sidechain != existing.is_sidechain {
        return existing.is_sidechain;
    }
    let ct = total_tokens(&candidate.tokens);
    let et = total_tokens(&existing.tokens);
    if ct != et {
        return ct > et;
    }
    candidate.has_speed && !existing.has_speed
}

fn total_tokens(tokens: &TokenBreakdown) -> i32 {
    [tokens.input, tokens.cache_write5m, tokens.cache_write1h, tokens.cache_read, tokens.output]
        .into_iter()
        .fold(0, i32::saturating_add)
}

fn aggregate<'a>(entries: impl IntoIterator<Item = &'a ClaudeEntry>, since: DateTime<Utc>, pricing: &ModelPricing) -> Vec<DailyUsageRow> {
    let mut by_day: BTreeMap<String, DailyUsageRow> = BTreeMap::new();

    for entry in entries {
        if entry.timestamp < since {
            continue;
        }
        let day = local_day_key_from_offset(&entry.timestamp);
        let model_name = entry
            .model
            .as_deref()
            .map(str::trim)
            .filter(|m| !m.is_empty());
        let cost = entry.cost_usd.or_else(|| {
            model_name.and_then(|m| pricing.estimated_cost_dollars_at(m, &entry.tokens, entry.timestamp))
        });

        let row = by_day.entry(day).or_insert_with_key(|date| DailyUsageRow {
            date: date.clone(),
            input_tokens: 0,
            output_tokens: 0,
            cache_creation_tokens: 0,
            cache_read_tokens: 0,
            total_tokens: 0,
            total_cost: None,
            cost_usd: None,
            models: BTreeMap::new(),
        });
        let tokens = &entry.tokens;
        let total = total_tokens(tokens);
        let cache_creation = tokens.cache_write5m.saturating_add(tokens.cache_write1h);
        row.input_tokens = row.input_tokens.saturating_add(tokens.input);
        row.output_tokens = row.output_tokens.saturating_add(tokens.output);
        row.cache_creation_tokens = row.cache_creation_tokens.saturating_add(cache_creation);
        row.cache_read_tokens = row.cache_read_tokens.saturating_add(tokens.cache_read);
        row.total_tokens = row.total_tokens.saturating_add(total);

        let model = row.models.entry(model_name.unwrap_or("Unattributed").to_string()).or_insert(ModelDayUsage {
            input_tokens: 0,
            output_tokens: 0,
            cache_creation_tokens: 0,
            cache_read_tokens: 0,
            total_tokens: 0,
            total_cost: None,
        });
        model.input_tokens = model.input_tokens.saturating_add(tokens.input);
        model.output_tokens = model.output_tokens.saturating_add(tokens.output);
        model.cache_creation_tokens = model.cache_creation_tokens.saturating_add(cache_creation);
        model.cache_read_tokens = model.cache_read_tokens.saturating_add(tokens.cache_read);
        model.total_tokens = model.total_tokens.saturating_add(total);
        if let Some(cost) = cost {
            let daily_cost = row.total_cost.unwrap_or_default() + cost;
            row.total_cost = Some(daily_cost);
            row.cost_usd = Some(daily_cost);
            model.total_cost = Some(model.total_cost.unwrap_or_default() + cost);
        }
    }

    by_day.into_values().rev().collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use tempfile::TempDir;

    #[test]
    fn windows_cowork_and_multi_home_logs_fold_into_one_readout() {
        let tmp = TempDir::new().unwrap();
        let home = tmp.path().join("user");
        let roaming = tmp.path().join("roaming");
        let local = tmp.path().join("local");
        let desktop = windows_desktop_roots(Some(&roaming), Some(&local));
        let cli = [tmp.path().join("code-one"), tmp.path().join("code-two")];
        let make_log = |root: &Path, id: &str, input: i32| {
            let projects = root.join("projects/test");
            fs::create_dir_all(&projects).unwrap();
            let line = serde_json::json!({
                "type": "assistant",
                "timestamp": "2026-07-12T12:00:00Z",
                "requestId": id,
                "costUSD": 0.0,
                "message": {
                    "id": id,
                    "model": "claude-sonnet-4-20250514",
                    "usage": { "input_tokens": input, "output_tokens": 1 }
                }
            });
            fs::write(projects.join("session.jsonl"), line.to_string()).unwrap();
        };
        make_log(&cli[0], "first", 10);
        make_log(&cli[1], "shared", 20);
        make_log(&home.join(".claude"), "default", 1000);
        for (index, base) in desktop.iter().enumerate() {
            let group = base.join("local-agent-mode-sessions/account/org");
            make_log(&group.join("local_session/.claude"), "shared", 20);
            make_log(&group.join("agent/local_session/.claude"), &format!("desktop-{index}"), 5);
        }
        let configured = format!("{}, {}", cli[0].display(), cli[1].join("projects").display());
        let roots = claude_roots_for(Some(&configured), Some(&home), None, &desktop);
        assert_eq!(roots.len(), 8);
        let since = parse_since("2026-07-11");
        let rows = scan_roots(&roots, since, default_pricing()).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].input_tokens, 45);
        assert_eq!(rows[0].output_tokens, 5);
        assert_eq!(rows[0].total_tokens, 50);
        assert_eq!(rows[0].total_cost, Some(0.0));
        assert_eq!(rows[0].models["claude-sonnet-4-20250514"].total_tokens, 50);
        let missing = tmp.path().join("missing");
        let roots = claude_roots_for(missing.to_str(), Some(&home), None, &desktop);
        assert_eq!(roots.len(), 6);
        assert!(!roots.contains(&home.join(".claude")));
        let cowork_only = scan_roots(&roots, since, default_pricing()).unwrap();
        assert_eq!(cowork_only[0].total_tokens, 39);
    }

    #[test]
    fn parses_usage_line_and_aggregates() {
        let tmp = TempDir::new().unwrap();
        let projects = tmp.path().join("projects").join("demo");
        fs::create_dir_all(&projects).unwrap();
        let log = projects.join("sess.jsonl");
        let line = format!(
            r#"{{"timestamp":"{}","message":{{"id":"m1","model":"claude-sonnet-4-20250514","usage":{{"input_tokens":100,"output_tokens":50}}}},"requestId":"r1","version":"1.0.0"}}"#,
            Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Secs, true)
        );
        let mut f = fs::File::create(&log).unwrap();
        writeln!(f, "{line}").unwrap();

        let rows = scan(1, Some(&tmp.path().to_string_lossy()), default_pricing()).unwrap();
        assert!(!rows.is_empty());
        assert!(rows[0].total_tokens >= 150);
    }

    #[test]
    fn scan_result_cache_reuses_rows_and_fingerprint_catches_same_size_same_mtime_rewrite() {
        let tmp = TempDir::new().unwrap();
        let projects = tmp.path().join("projects").join("demo");
        fs::create_dir_all(&projects).unwrap();
        let log = projects.join("sess.jsonl");
        let write_line = |input: i32, id: &str| {
            format!(
                r#"{{"timestamp":"{}","message":{{"id":"{}","model":"claude-sonnet-4-20250514","usage":{{"input_tokens":{},"output_tokens":50}}}},"requestId":"{}","version":"1.0.0"}}"#,
                Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Secs, true),
                id,
                input,
                id
            )
        };
        fs::write(&log, format!("{}
", write_line(100, "m1"))).unwrap();
        let home = tmp.path().to_string_lossy().to_string();
        let first = scan(1, Some(&home), default_pricing()).unwrap();
        assert_eq!(first[0].total_tokens, 150);
        let second = scan(1, Some(&home), default_pricing()).unwrap();
        assert_eq!(second[0].total_tokens, 150);

        let original_mtime = fs::metadata(&log).unwrap().modified().unwrap();
        let rewritten = format!("{}
", write_line(200, "m1"));
        assert_eq!(rewritten.len(), fs::metadata(&log).unwrap().len() as usize);
        fs::write(&log, rewritten).unwrap();
        fs::File::options().write(true).open(&log).unwrap().set_modified(original_mtime).unwrap();
        assert_eq!(fs::metadata(&log).unwrap().modified().unwrap(), original_mtime);
        let third = scan(1, Some(&home), default_pricing()).unwrap();
        assert_eq!(third[0].total_tokens, 250);
    }

    #[test]
    fn parse_entries_emits_advisor_iterations() {
        let line = br#"{"timestamp":"2026-07-12T10:00:00.000Z","message":{"id":"m1","model":"claude-sonnet-4-20250514","usage":{"input_tokens":100,"output_tokens":50,"iterations":[{"type":"advisor_message","model":"claude-opus-4-20250514","input_tokens":10,"output_tokens":5},{"type":"other","model":"x","input_tokens":1,"output_tokens":1}]}},"requestId":"r1","version":"1.0.0"}"#;
        let entries = parse_entries(line);
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0].message_id.as_deref(), Some("m1"));
        assert_eq!(entries[0].tokens.input, 100);
        assert_eq!(entries[1].message_id.as_deref(), Some("m1:advisor:0"));
        assert_eq!(entries[1].model.as_deref(), Some("claude-opus-4-20250514"));
        assert_eq!(entries[1].tokens.input, 10);
        assert_eq!(entries[1].tokens.output, 5);
        assert!(entries[1].cost_usd.is_none());
    }

    #[test]
    fn nested_iteration_null_model_counts_unattributed_tokens_without_cost() {
        let line = br#"{"timestamp":"2026-07-12T10:00:00.000Z","message":{"id":"m1","model":"claude-sonnet-4-20250514","usage":{"input_tokens":100,"output_tokens":50,"iterations":[{"type":"advisor_message","model":null,"input_tokens":10,"output_tokens":5}]}},"requestId":"r1","version":"1.0.0"}"#;
        let entries = parse_entries(line);
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0].tokens.input, 100);
        assert_eq!(entries[0].model.as_deref(), Some("claude-sonnet-4-20250514"));
        assert_eq!(entries[1].model, None);
        let rows = aggregate(&entries, entries[0].timestamp, default_pricing());
        assert_eq!(rows[0].total_tokens, 165);
        assert_eq!(rows[0].models["Unattributed"].total_tokens, 15);
        assert_eq!(rows[0].models["Unattributed"].total_cost, None);
    }

    #[test]
    fn top_level_null_model_is_still_rejected() {
        let line = br#"{"timestamp":"2026-07-12T10:00:00.000Z","message":{"id":"m1","model":null,"usage":{"input_tokens":100,"output_tokens":50}},"requestId":"r1","version":"1.0.0"}"#;
        assert!(parse_entries(line).is_empty());
    }

    #[test]
    fn folds_nullable_assistant_rows_without_counting_tool_results_or_invalid_counts() {
        let tmp = TempDir::new().unwrap();
        let log = tmp.path().join("session.jsonl");
        let usage = r#"{"type":"assistant","timestamp":"2026-02-20T12:00:00Z","costUSD":null,"message":{"usage" : {"input_tokens":10,"output_tokens":2,"cache_creation":null,"cache_creation_input_tokens":3,"cache_read_input_tokens":null,"speed":null}}}"#;
        let tool_result = r#"{"type":"user","timestamp":"2026-02-20T12:00:00Z","message":{"usage":{"input_tokens":999,"output_tokens":999}}}"#;
        let invalid = r#"{"type":"assistant","timestamp":"2026-02-20T12:00:00Z","message":{"usage":{"input_tokens":-1,"output_tokens":2}}}"#;
        fs::write(&log, [usage, tool_result, invalid].join("\n")).unwrap();

        let entries = parse_file(&log);
        assert_eq!(entries.len(), 1);
        let rows = aggregate(&entries, entries[0].timestamp, default_pricing());
        assert_eq!(rows[0].total_tokens, 15);
        assert_eq!(rows[0].cache_creation_tokens, 3);
        assert_eq!(rows[0].total_cost, None);
    }

    #[test]
    fn queried_local_since_opens_at_local_midnight_and_never_widens() {
        // Whichever zone the machine is in, the queried local date opens at
        // its own local midnight — asserted by converting back to Local.
        let parsed = parse_since("20260730").with_timezone(&chrono::Local);
        assert_eq!(parsed.format("%Y-%m-%d %H:%M").to_string(), "2026-07-30 00:00");
        let today = chrono::Local::now().date_naive();
        for invalid in ["", "20261301"] {
            let fallback = parse_since(invalid).with_timezone(&chrono::Local);
            assert_eq!(fallback.date_naive(), today - chrono::Duration::days(30), "{invalid}");
            assert_eq!(fallback.format("%H:%M").to_string(), "00:00", "{invalid}");
        }
    }

    #[test]
    fn scan_since_includes_the_opening_midnight_and_excludes_the_day_before() {
        let tmp = TempDir::new().unwrap();
        let projects = tmp.path().join("projects").join("demo");
        fs::create_dir_all(&projects).unwrap();
        let today = chrono::Local::now().date_naive();
        let window_open = today - chrono::Duration::days(29);
        let day_before = window_open - chrono::Duration::days(1);
        let line = |date: chrono::NaiveDate, hour: u32, id: &str, input: i32| {
            let at = crate::log_usage_types::local_midnight_on(date)
                + chrono::Duration::hours(i64::from(hour));
            serde_json::json!({
                "type": "assistant",
                "timestamp": at.to_rfc3339_opts(chrono::SecondsFormat::Secs, true),
                "requestId": id,
                "costUSD": 0.0,
                "message": {
                    "id": id,
                    "model": "claude-sonnet-4-20250514",
                    "usage": { "input_tokens": input, "output_tokens": 1 }
                }
            })
            .to_string()
        };
        fs::write(
            projects.join("session.jsonl"),
            [
                line(day_before, 12, "before-window", 1000),
                line(window_open, 0, "window-open", 10),
                line(today, 1, "today", 20),
            ]
            .join("\n"),
        )
        .unwrap();

        let since = parse_since(&window_open.format("%Y%m%d").to_string());
        let rows = scan_roots(&[tmp.path().to_path_buf()], since, default_pricing()).unwrap();
        let dates: Vec<&str> = rows.iter().map(|row| row.date.as_str()).collect();
        let today_key = today.format("%Y-%m-%d").to_string();
        let open_key = window_open.format("%Y-%m-%d").to_string();
        assert_eq!(dates, [today_key.as_str(), open_key.as_str()]);
        assert_eq!(rows.iter().map(|row| row.total_tokens).sum::<i32>(), 32);
    }
}
