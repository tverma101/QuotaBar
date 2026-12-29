//! Estimate daily Cursor activity from local agent transcript JSONL files (~/.cursor/projects).

use crate::log_usage_types::{for_each_line, UsageFileCache, USAGE_FILE_CACHE_MAX_FILES};
use std::collections::{BTreeMap, HashSet};
use std::io::BufReader;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

use chrono::{DateTime, Local, NaiveDate};
use serde::Serialize;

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

/// Aggregate estimated tokens per calendar day from transcript files modified on/after `since` (YYYYMMDD or YYYY-MM-DD).
pub fn query_daily_since(since: &str) -> (CursorLogsStatus, Vec<CursorDailyUsage>) {
    let since_date = parse_since_day(since)
        .unwrap_or_else(|| Local::now().date_naive() - chrono::Duration::days(30));

    let projects = cursor_agent_home().join("projects");
    let mut files = Vec::new();
    collect_transcript_jsonl(&projects, &mut files);

    let mut by_day: BTreeMap<String, u64> = BTreeMap::new();
    let mut guard = FILE_CACHE.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    let cache = guard.get_or_insert_with(UsageFileCache::default);
    let mut scanned_paths = HashSet::new();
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
        scanned_paths.insert(path.to_string_lossy().to_string());
        let tokens = cache
            .get_or_parse(&path, meta.len(), modified, || vec![estimate_tokens_in_jsonl(&path)])
            .first()
            .copied()
            .unwrap_or(0);
        if tokens == 0 {
            continue;
        }
        *by_day.entry(file_day.to_string()).or_insert(0) += tokens;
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
            date,
            total_tokens,
            is_estimated: true,
        })
        .collect();

    (CursorLogsStatus::Ok, daily)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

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
    fn estimates_tokens_from_transcript_jsonl() {
        let dir = tempfile::tempdir().expect("tempdir");
        let projects = dir.path().join("projects").join("demo").join("agent-transcripts");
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
        let (status, daily) = query_daily_since(&since);
        assert_eq!(status, CursorLogsStatus::Ok);
        assert_eq!(daily.len(), 1);
        assert_eq!(daily[0].total_tokens, 10);

        // Written at 23:30 local time, which is already the next day in UTC across the Americas.
        let late = Local::now().date_naive().and_hms_opt(0, 0, 0).unwrap() - chrono::Duration::minutes(30);
        let late = late.and_local_timezone(Local).unwrap();
        std::fs::File::options().write(true).open(&jsonl).unwrap()
            .set_modified(late.into()).expect("set mtime");
        let (_, daily) = query_daily_since(&since);
        assert_eq!(daily[0].date, late.date_naive().to_string());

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
