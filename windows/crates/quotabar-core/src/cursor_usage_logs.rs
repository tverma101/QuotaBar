//! Estimate daily Cursor activity from local agent transcript JSONL files (~/.cursor/projects).

use crate::log_usage_types::{USAGE_FILE_CACHE_MAX_FILES, UsageFileCache, for_each_line};
use std::collections::{BTreeMap, HashSet};
use std::io::BufReader;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

use chrono::{DateTime, Local, NaiveDate};
use serde::{Deserialize, Serialize};

const CHARS_PER_TOKEN: u64 = 4;
static FILE_CACHE: Mutex<Option<UsageFileCache<u64>>> = Mutex::new(None);

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CursorDailyUsage {
    pub date: String,
    pub total_tokens: u64,
    #[serde(rename = "estimated")]
    pub is_estimated: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CursorLogsStatus {
    Ok,
    NoData,
}

pub fn cursor_agent_home() -> PathBuf {
    if let Ok(v) = std::env::var("CURSOR_AGENT_HOME") {
        return expand_tilde(&v);
    }
    dirs::home_dir()
        .map(|h| h.join(".cursor"))
        .unwrap_or_else(|| PathBuf::from(".cursor"))
}

fn expand_tilde(path: &str) -> PathBuf {
    let trimmed = path.trim();
    if trimmed == "~" {
        return dirs::home_dir().unwrap_or_else(|| PathBuf::from("."));
    }
    if let Some(rest) = trimmed
        .strip_prefix("~/")
        .or_else(|| trimmed.strip_prefix("~\\"))
    {
        if let Some(home) = dirs::home_dir() {
            return home.join(rest);
        }
    }
    PathBuf::from(trimmed)
}

fn parse_since_day(since: &str) -> Option<NaiveDate> {
    let digits: String = since.chars().filter(|c| c.is_ascii_digit()).collect();
    if digits.len() >= 8 {
        let y: i32 = digits[0..4].parse().ok()?;
        let m: u32 = digits[4..6].parse().ok()?;
        let d: u32 = digits[6..8].parse().ok()?;
        return NaiveDate::from_ymd_opt(y, m, d);
    }
    NaiveDate::parse_from_str(since, "%Y-%m-%d").ok()
}

/// The calendar day on this computer, like every other local history source.
fn local_day(modified: SystemTime) -> NaiveDate {
    DateTime::<Local>::from(modified).date_naive()
}

#[cfg(test)]
fn yyyymmdd(date: NaiveDate) -> String {
    date.format("%Y%m%d").to_string()
}

fn estimate_tokens_in_jsonl(path: &Path) -> u64 {
    let Ok(file) = std::fs::File::open(path) else {
        return 0;
    };
    let mut chars = 0u64;
    let _ = for_each_line(BufReader::new(file), |line| {
        if line.iter().all(u8::is_ascii_whitespace) {
            return;
        }
        if let Ok(v) = serde_json::from_slice::<serde_json::Value>(line) {
            chars += extract_message_chars(&v);
        }
    });
    chars / CHARS_PER_TOKEN
}

fn extract_message_chars(v: &serde_json::Value) -> u64 {
    let mut chars = 0u64;
    if let Some(content) = v.pointer("/message/content").and_then(|c| c.as_array()) {
        for item in content {
            if let Some(text) = item.get("text").and_then(|t| t.as_str()) {
                chars += text.chars().count() as u64;
            }
        }
    }
    chars
}

fn collect_transcript_jsonl(projects_dir: &Path, out: &mut Vec<PathBuf>) {
    if !projects_dir.is_dir() {
        return;
    }
    let Ok(entries) = std::fs::read_dir(projects_dir) else {
        return;
    };
    let mut seen = HashSet::new();
    for entry in entries.flatten() {
        let transcripts = entry.path().join("agent-transcripts");
        if transcripts.is_dir() {
            walk_transcripts_dir(&transcripts, &mut seen, out);
        }
    }
}

fn walk_transcripts_dir(dir: &Path, seen: &mut HashSet<PathBuf>, out: &mut Vec<PathBuf>) {
    // Linked folders are followed once, so a link that points back up the tree
    // cannot recurse forever.
    if let Ok(real) = std::fs::canonicalize(dir) {
        if !seen.insert(real) {
            return;
        }
    }
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            walk_transcripts_dir(&path, seen, out);
        } else if path.extension().is_some_and(|e| e == "jsonl") {
            out.push(path);
        }
    }
}

/// Days already counted for each transcript. Transcript lines carry no time, so without this a
/// chat resumed today would move all of its earlier text to today as well.
#[derive(Debug, Default, PartialEq, Serialize, Deserialize)]
struct TranscriptDays {
    files: BTreeMap<String, BTreeMap<NaiveDate, u64>>,
}

impl TranscriptDays {
    fn load(path: &Path) -> Self {
        let bytes = match std::fs::read(path) {
            Ok(bytes) => bytes,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Self::default(),
            Err(error) => {
                log::warn!("Cursor transcript days could not be read: {error}");
                return Self::default();
            }
        };
        serde_json::from_slice(&bytes).unwrap_or_else(|error| {
            log::warn!("Cursor transcript days are damaged, starting again: {error}");
            Self::default()
        })
    }

    /// Give growth to `day`. A shortened transcript gives tokens back from its newest day first.
    fn update(&mut self, file: &str, day: NaiveDate, total: u64) -> &BTreeMap<NaiveDate, u64> {
        let days = self.files.entry(file.to_string()).or_default();
        let counted: u64 = days.values().sum();
        if total > counted {
            *days.entry(day).or_insert(0) += total - counted;
        }
        let mut extra = counted.saturating_sub(total);
        while extra > 0
            && let Some(mut newest) = days.last_entry()
        {
            let removed = extra.min(*newest.get());
            *newest.get_mut() -= removed;
            extra -= removed;
            if *newest.get() == 0 {
                newest.remove();
            }
        }
        days
    }
}

/// Aggregate estimated tokens per calendar day from transcript files modified on/after `since` (YYYYMMDD or YYYY-MM-DD).
pub fn query_daily_since(since: &str, days_path: &Path) -> (CursorLogsStatus, Vec<CursorDailyUsage>) {
    let since_date = parse_since_day(since)
        .unwrap_or_else(|| Local::now().date_naive() - chrono::Duration::days(30));

    let projects = cursor_agent_home().join("projects");
    let mut files = Vec::new();
    collect_transcript_jsonl(&projects, &mut files);

    let mut by_day: BTreeMap<NaiveDate, u64> = BTreeMap::new();
    let mut guard = FILE_CACHE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let cache = guard.get_or_insert_with(UsageFileCache::default);
    let mut scanned_paths = HashSet::new();
    let saved_days = TranscriptDays::load(days_path);
    let mut transcript_days = TranscriptDays::default();
    // Keep resumed chats correct however long they were idle, and forget deleted ones.
    for path in &files {
        let key = path.to_string_lossy().to_string();
        if let Some(days) = saved_days.files.get(&key) {
            transcript_days.files.insert(key, days.clone());
        }
    }
    for path in files {
        let Ok(meta) = std::fs::metadata(&path) else {
            continue;
        };
        let Ok(modified) = meta.modified() else {
            continue;
        };
        let file_day = local_day(modified);
        if file_day < since_date {
            continue;
        }
        let key = path.to_string_lossy().to_string();
        scanned_paths.insert(key.clone());
        let tokens = cache
            .get_or_parse(&path, meta.len(), modified, || {
                vec![estimate_tokens_in_jsonl(&path)]
            })
            .first()
            .copied()
            .unwrap_or(0);
        if tokens == 0 {
            continue;
        }
        for (day, tokens) in transcript_days.update(&key, file_day, tokens).range(since_date..) {
            *by_day.entry(*day).or_insert(0) += tokens;
        }
    }
    if transcript_days != saved_days
        && let Err(error) = serde_json::to_vec(&transcript_days)
            .map_err(anyhow::Error::from)
            .and_then(|bytes| crate::model_pricing::write_atomic(days_path, &bytes))
    {
        log::warn!("Cursor transcript days could not be saved: {error}");
    }
    cache.finish_scan(
        &scanned_paths,
        |mtime| local_day(*mtime) >= since_date,
        USAGE_FILE_CACHE_MAX_FILES,
    );

    if by_day.is_empty() {
        return (CursorLogsStatus::NoData, vec![]);
    }

    let daily = by_day
        .into_iter()
        .map(|(date, total_tokens)| CursorDailyUsage {
            date: date.to_string(),
            total_tokens,
            is_estimated: true,
        })
        .collect();

    (CursorLogsStatus::Ok, daily)
}

/// Daily Grok Build usage saved on this computer by T3 Code and the Cursor SDK.
pub fn saved_daily_since(since: &str) -> Vec<serde_json::Value> {
    let Some(home) = dirs::home_dir() else {
        return Vec::new();
    };
    let since_date = parse_since_day(since)
        .unwrap_or_else(|| Local::now().date_naive() - chrono::Duration::days(30));
    saved_daily(&home, since_date, quotabar_engine::context::now_timestamp())
}

fn saved_daily(home: &Path, since: NaiveDate, now: f64) -> Vec<serde_json::Value> {
    use crate::log_usage_types::TokenBreakdown;
    use quotabar_engine::context::CancelToken;
    use quotabar_engine::pricing::ModelPricing;
    use serde_json::json;

    #[derive(Default)]
    struct Totals {
        input: i64,
        output: i64,
        total: i64,
        cost: f64,
        priced: bool,
        missing: bool,
    }
    impl Totals {
        fn add(&mut self, input: i64, output: i64, cost: Option<f64>) {
            self.input = self.input.saturating_add(input);
            self.output = self.output.saturating_add(output);
            self.total = self.input.saturating_add(self.output);
            match cost {
                Some(cost) => {
                    self.cost += cost;
                    self.priced = true;
                }
                None => self.missing = true,
            }
        }
        fn cost(&self) -> Option<f64> {
            self.priced.then_some(self.cost)
        }
    }

    static UNPRICED: std::sync::OnceLock<ModelPricing> = std::sync::OnceLock::new();
    // Start a day early so every local zone's first day is complete; rows are trimmed below.
    let start = since
        .and_hms_opt(0, 0, 0)
        .map_or(0.0, |t| t.and_utc().timestamp() as f64)
        - 86_400.0;
    let Ok(rows) = quotabar_engine::providers::cursor::local::usage_rows(
        home,
        start,
        now,
        UNPRICED.get_or_init(ModelPricing::default),
        &CancelToken::default(),
    ) else {
        return Vec::new();
    };

    let pricing = crate::model_pricing::default_pricing();
    let clamp = |n: i64| n.min(i32::MAX as i64) as i32;
    let first = since.to_string();
    let mut days: BTreeMap<String, (Totals, BTreeMap<String, Totals>)> = BTreeMap::new();
    for row in rows {
        let day = quotabar_engine::accounting::day_key(row.date);
        if day < first {
            continue;
        }
        let t = row.tokens;
        let input = t.input + t.cache_write_5m + t.cache_read;
        let cost = (!row.cost_is_opaque_grok_bot)
            .then(|| pricing.resolve_cursor(&row.model))
            .flatten()
            .map(|rates| {
                rates.cost_dollars_with_options(
                    &TokenBreakdown {
                        input: clamp(t.input),
                        cache_write5m: clamp(t.cache_write_5m),
                        cache_write1h: 0,
                        cache_read: clamp(t.cache_read),
                        output: clamp(t.output),
                        is_fast: false,
                    },
                    false,
                )
            });
        let (total, models) = days.entry(day).or_default();
        total.add(input, t.output, cost);
        models
            .entry(row.model)
            .or_default()
            .add(input, t.output, cost);
    }
    days.into_iter().map(|(date, (total, models))| {
        let models: serde_json::Map<String, serde_json::Value> = models.into_iter().map(|(name, m)| {
            (name, json!({ "totalTokens": m.total, "costUsd": m.cost(), "costIncomplete": m.missing }))
        }).collect();
        json!({
            "date": date,
            "totalTokens": total.total,
            "inputTokens": total.input,
            "outputTokens": total.output,
            "costUsd": total.cost(),
            "models": models,
        })
    }).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn saved_usage_is_summed_by_day_and_model() {
        let home = tempfile::tempdir().unwrap();
        let dir = home.path().join(".t3/userdata");
        std::fs::create_dir_all(&dir).unwrap();
        let now = 1_780_000_000.0;
        let at = (now - 60.0) * 1000.0;
        let cache = serde_json::json!({
            "version": 2,
            "strings": ["composer-2", "session"],
            "accounts": { "a": { "untilMs": at, "records": [
                [at, 0, 1, 100, 50, 0, 20, null, "one"],
                [at, 0, 1, 10, 0, 0, 5, null, "two"],
            ] } },
        });
        std::fs::write(
            dir.join("usage-cursor-account-cache-v2.json"),
            cache.to_string(),
        )
        .unwrap();
        let day = quotabar_engine::accounting::day_key(now - 60.0);
        let since = NaiveDate::parse_from_str(&day, "%Y-%m-%d").unwrap();
        let daily = saved_daily(home.path(), since, now);
        assert_eq!(daily.len(), 1);
        assert_eq!(daily[0]["date"], day);
        assert_eq!(daily[0]["totalTokens"], 185);
        assert_eq!(daily[0]["outputTokens"], 25);
        assert_eq!(daily[0]["models"]["composer-2"]["totalTokens"], 185);
        assert!(saved_daily(home.path(), since.succ_opt().unwrap(), now).is_empty());
    }

    #[test]
    fn expand_tilde_handles_windows_separator() {
        let home = dirs::home_dir().expect("home dir");
        assert_eq!(expand_tilde(r"~\custom-cursor"), home.join("custom-cursor"));
    }

    #[cfg(unix)]
    #[test]
    fn transcript_walk_terminates_on_symlink_loop() {
        let dir = tempfile::tempdir().expect("tempdir");
        let transcripts = dir.path().join("agent-transcripts");
        std::fs::create_dir_all(transcripts.join("nested")).unwrap();
        std::fs::write(transcripts.join("nested").join("session.jsonl"), "{}").unwrap();
        std::os::unix::fs::symlink(&transcripts, transcripts.join("nested").join("loop")).unwrap();
        let mut files = Vec::new();
        let mut seen = HashSet::new();
        walk_transcripts_dir(&transcripts, &mut seen, &mut files);
        assert_eq!(files.len(), 1);
        assert!(files[0].ends_with("session.jsonl"));
    }

    #[test]
    fn transcript_growth_counts_only_on_the_day_it_was_added() {
        let day = |d| NaiveDate::from_ymd_opt(2026, 12, d).unwrap();
        let mut days = TranscriptDays::default();
        days.update("chat", day(1), 100);
        // Reopened without new text, then continued two days later.
        assert_eq!(days.update("chat", day(2), 100), &BTreeMap::from([(day(1), 100)]));
        let expected = BTreeMap::from([(day(1), 100), (day(3), 40)]);
        assert_eq!(days.update("chat", day(3), 140), &expected);
        assert_eq!(days.update("chat", day(4), 90), &BTreeMap::from([(day(1), 90)]));
        let file = tempfile::tempdir().unwrap();
        let path = file.path().join("new/days.json");
        crate::model_pricing::write_atomic(&path, &serde_json::to_vec(&days).unwrap()).unwrap();
        assert_eq!(TranscriptDays::load(&path), days);
        std::fs::write(&path, "{").unwrap();
        assert_eq!(TranscriptDays::load(&path), TranscriptDays::default());
    }

    #[test]
    fn estimates_tokens_from_transcript_jsonl() {
        let dir = tempfile::tempdir().expect("tempdir");
        let projects = dir
            .path()
            .join("projects")
            .join("demo")
            .join("agent-transcripts");
        std::fs::create_dir_all(&projects).expect("mkdir");
        let jsonl = projects.join("sess.jsonl");
        let mut f = std::fs::File::create(&jsonl).expect("create");
        writeln!(
            f,
            r#"{{"role":"user","message":{{"content":[{{"type":"text","text":"{:040}"}}]}}}}"#,
            "a".repeat(40)
        )
        .expect("write");
        drop(f);

        let prev = std::env::var("CURSOR_AGENT_HOME").ok();
        // SAFETY: test-only env override; single-threaded test.
        unsafe {
            std::env::set_var("CURSOR_AGENT_HOME", dir.path());
        }

        let since = yyyymmdd(Local::now().date_naive() - chrono::Duration::days(1));
        let days_path = dir.path().join("days.json");
        let (status, daily) = query_daily_since(&since, &days_path);
        assert_eq!(status, CursorLogsStatus::Ok);
        assert_eq!(daily.len(), 1);
        assert_eq!(daily[0].total_tokens, 10);

        // Written at 23:30 local time, which is already the next day in UTC across the Americas.
        let late =
            Local::now().date_naive().and_hms_opt(0, 0, 0).unwrap() - chrono::Duration::minutes(30);
        let late = late.and_local_timezone(Local).unwrap();
        std::fs::File::options()
            .write(true)
            .open(&jsonl)
            .unwrap()
            .set_modified(late.into())
            .expect("set mtime");
        let (_, daily) = query_daily_since(&since, &dir.path().join("fresh.json"));
        assert_eq!(daily[0].date, late.date_naive().to_string());

        // Continue the same chat today: yesterday keeps its tokens and today gets only the new text.
        let (_, _) = query_daily_since(&since, &dir.path().join("late.json"));
        let mut f = std::fs::File::options().append(true).open(&jsonl).unwrap();
        writeln!(f, r#"{{"message":{{"content":[{{"type":"text","text":"{}"}}]}}}}"#, "b".repeat(20)).unwrap();
        f.set_modified(SystemTime::now()).unwrap();
        drop(f);
        let (_, daily) = query_daily_since(&since, &dir.path().join("late.json"));
        let totals: Vec<_> = daily.iter().map(|day| day.total_tokens).collect();
        assert_eq!(totals, [10, 5]);

        // SAFETY: test-only env restore; single-threaded test.
        unsafe {
            if let Some(p) = prev {
                std::env::set_var("CURSOR_AGENT_HOME", p);
            } else {
                std::env::remove_var("CURSOR_AGENT_HOME");
            }
        }
    }
}
