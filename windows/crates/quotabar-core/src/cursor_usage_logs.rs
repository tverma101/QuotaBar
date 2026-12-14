//! Estimate daily Cursor activity from local agent transcript JSONL files (~/.cursor/projects).

use crate::log_usage_types::{for_each_line, walk_jsonl, UsageFileCache, USAGE_FILE_CACHE_MAX_FILES};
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

fn local_day_from_mtime(modified: SystemTime) -> NaiveDate {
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

fn collect_transcript_jsonl(
    projects_dir: &Path,
    mut file: impl FnMut(PathBuf, u64, SystemTime),
) {
    let Ok(entries) = std::fs::read_dir(projects_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let transcripts = entry.path().join("agent-transcripts");
        if transcripts.is_dir() {
            walk_jsonl(&transcripts, &mut file);
        }
    }
}

/// Aggregate estimated tokens per local calendar day from transcript files modified on/after
/// `since` (YYYYMMDD or YYYY-MM-DD).
pub fn query_daily_since(since: &str) -> (CursorLogsStatus, Vec<CursorDailyUsage>) {
    query_transcripts_since(&cursor_agent_home().join("projects"), since)
}

fn query_transcripts_since(projects: &Path, since: &str) -> (CursorLogsStatus, Vec<CursorDailyUsage>) {
    let since_date = parse_since_day(since)
        .unwrap_or_else(|| Local::now().date_naive() - chrono::Duration::days(30));

    let mut files = Vec::new();
    collect_transcript_jsonl(projects, |path, size, modified| {
        files.push((path, size, modified));
    });

    let mut by_day: BTreeMap<NaiveDate, u64> = BTreeMap::new();
    let mut guard = FILE_CACHE.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    let cache = guard.get_or_insert_with(UsageFileCache::default);
    let mut scanned_paths = HashSet::new();
    for (path, size, modified) in files {
        let file_day = local_day_from_mtime(modified);
        if file_day < since_date {
            continue;
        }
        scanned_paths.insert(path.to_string_lossy().to_string());
        let tokens = cache
            .get_or_parse(&path, size, modified, || vec![estimate_tokens_in_jsonl(&path)])
            .first()
            .copied()
            .unwrap_or(0);
        if tokens == 0 {
            continue;
        }
        *by_day.entry(file_day).or_insert(0) += tokens;
    }
    cache.finish_scan(
        &scanned_paths,
        |mtime| local_day_from_mtime(*mtime) >= since_date,
        USAGE_FILE_CACHE_MAX_FILES,
    );

    if by_day.is_empty() {
        return (CursorLogsStatus::NoData, vec![]);
    }

    let daily = by_day
        .into_iter()
        .map(|(date, total_tokens)| CursorDailyUsage {
            date: date.format("%Y-%m-%d").to_string(),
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

        let since = yyyymmdd(Local::now().date_naive() - chrono::Duration::days(1));
        let (status, daily) = query_transcripts_since(&dir.path().join("projects"), &since);
        assert_eq!(status, CursorLogsStatus::Ok);
        assert_eq!(daily.len(), 1);
        assert_eq!(daily[0].total_tokens, 10);
    }

    #[test]
    fn transcript_estimates_follow_local_calendar_days() {
        let dir = tempfile::tempdir().unwrap();
        let transcripts = dir.path().join("demo").join("agent-transcripts");
        std::fs::create_dir_all(&transcripts).unwrap();
        let previous = NaiveDate::from_ymd_opt(2026, 6, 10).unwrap();
        let requested = previous.succ_opt().unwrap();
        for (day, hour, length) in [(previous, 23, 40), (requested, 0, 80)] {
            let file = transcripts.join(format!("{day}.jsonl"));
            std::fs::write(&file, serde_json::json!({
                "message": {"content": [{"text": "a".repeat(length)}]}
            }).to_string()).unwrap();
            let written = day.and_hms_opt(hour, 30, 0).unwrap()
                .and_local_timezone(chrono::Local).single().unwrap();
            std::fs::File::open(&file).unwrap().set_modified(written.into()).unwrap();
        }
        let (_, daily) = query_transcripts_since(dir.path(), "20260611");
        assert_eq!(daily.len(), 1);
        assert_eq!(daily[0].date, "2026-06-11");
        assert_eq!(daily[0].total_tokens, 20);
    }

    #[cfg(unix)]
    #[test]
    fn linked_transcript_directory_counts_once() {
        let dir = tempfile::tempdir().unwrap();
        let transcripts = dir.path().join("demo").join("agent-transcripts");
        let original = transcripts.join("original");
        std::fs::create_dir_all(&original).unwrap();
        std::fs::write(original.join("one.jsonl"), serde_json::json!({
            "message": {"content": [{"text": "a".repeat(40)}]}
        }).to_string()).unwrap();
        std::os::unix::fs::symlink(&original, transcripts.join("alias")).unwrap();
        std::os::unix::fs::symlink(&transcripts, original.join("cycle")).unwrap();
        let (_, daily) = query_transcripts_since(dir.path(), "20260601");
        assert_eq!(daily.len(), 1);
        assert_eq!(daily[0].total_tokens, 10);
    }
}
