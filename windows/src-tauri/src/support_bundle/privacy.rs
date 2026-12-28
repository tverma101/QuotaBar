//! Prepare the diagnostic log we offer to users for public issue reports.
use quotabar_core::log_redaction::redact_absolute_paths;
use serde_json::Value;
use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::path::Path;

/// Max tail bytes read from the log file for support-bundle processing.
const LOG_FILE_MAX_BYTES: u64 = 2 * 1024 * 1024;
/// How many **raw** lines from the end of the file we scan (before noise filter / dedupe).
pub(super) const RAW_TAIL_MAX_LINES: usize = 12_000;
/// Lines kept after processing (newest region).
pub(super) const OUT_MAX_LINES: usize = 200;
/// Hard cap on pasted characters (GitHub issue body limits).
pub(super) const OUT_MAX_CHARS: usize = 72_000;

/// Strip common secret patterns from free-form text (best-effort, not cryptographic).
pub fn redact_sensitive_text(input: &str) -> String {
    // Matching ignores case: logs carry both `Authorization:` and `authorization:`.
    /// Prefixes whose secret follows immediately.
    const PREFIXES: [&str; 10] = [
        "bearer ",
        "basic ",
        "sk-ant-",
        "sk-proj-",
        "sk-",
        "xoxb-",
        "ghp_",
        "gho_",
        "github_pat_",
        "session=",
    ];
    /// Key names whose value follows `=` or `:`, so prose such as "password not set" stays readable.
    const KEYS: [&str; 6] = [
        "refresh_token",
        "access_token",
        "api_key",
        "apikey",
        "password",
        "secret",
    ];

    let mut s = input.to_string();
    for (needle, is_key) in PREFIXES
        .iter()
        .map(|n| (*n, false))
        .chain(KEYS.iter().map(|n| (*n, true)))
    {
        let lower = s.to_ascii_lowercase();
        if !lower.contains(needle) {
            continue;
        }
        let bytes = s.as_bytes();
        let mut out = String::with_capacity(s.len());
        let mut copied = 0;
        while let Some(found) = lower[copied..].find(needle) {
            let value_from = copied + found + needle.len();
            let mut start = value_from;
            while start < bytes.len()
                && matches!(
                    bytes[start],
                    b' ' | b'\t' | b'=' | b':' | b'"' | b'\'' | b'\\'
                )
            {
                start += 1;
            }
            let assigned = bytes[value_from..start]
                .iter()
                .any(|b| matches!(b, b'=' | b':'));
            let length = bytes[start..]
                .iter()
                .take_while(|b| {
                    b.is_ascii_alphanumeric()
                        || matches!(b, b'-' | b'_' | b'.' | b'/' | b'+' | b'=' | b'%' | b'~')
                })
                .count();
            out.push_str(&s[copied..value_from]);
            copied = value_from;
            if length > 0 && (assigned || !is_key) {
                out.push_str("[REDACTED]");
                copied = start + length;
            }
        }
        out.push_str(&s[copied..]);
        s = out;
    }
    s
}

pub(super) fn enabled_instance_ids(plugins: Option<&Value>) -> Vec<String> {
    let Some(Value::Object(obj)) = plugins else {
        return vec![];
    };
    let order = obj
        .get("order")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let disabled: std::collections::HashSet<String> = obj
        .get("disabled")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(String::from))
                .collect()
        })
        .unwrap_or_default();
    order
        .iter()
        .filter_map(|v| v.as_str().map(String::from))
        .filter(|id| !disabled.contains(id))
        .collect()
}

pub(super) fn provider_instance_key_count(plugins: Option<&Value>) -> usize {
    let Some(Value::Object(obj)) = plugins else {
        return 0;
    };
    obj.get("providerInstances")
        .and_then(|v| v.as_object())
        .map(|m| m.len())
        .unwrap_or(0)
}

/// Account IDs may contain an immutable slug of the user's chosen account name.
#[derive(Default)]
pub(super) struct AccountAliases {
    aliases: BTreeMap<String, String>,
}

impl AccountAliases {
    /// Include disabled instances and older ID formats stored in settings, not just active accounts.
    pub(super) fn from_settings(plugins: Option<&Value>, enabled: &[String]) -> Self {
        let mut aliases = Self::default();
        if let Some(instances) = plugins
            .and_then(|value| value.get("providerInstances"))
            .and_then(Value::as_object)
        {
            for (id, instance) in instances {
                if let Some(base) = instance.get("baseProviderId").and_then(Value::as_str) {
                    aliases.insert(id, base);
                }
            }
        }
        for id in enabled {
            aliases.insert_tagged_id(id);
        }
        aliases
    }

    fn insert(&mut self, id: &str, base: &str) {
        if id.is_empty() || base.is_empty() || id == base || self.aliases.contains_key(id) {
            return;
        }
        let prefix = format!("{base}:account#");
        let number = self
            .aliases
            .values()
            .filter(|alias| alias.starts_with(&prefix))
            .count()
            + 1;
        self.aliases
            .insert(id.to_owned(), format!("{prefix}{number}"));
    }

    /// The current format includes a colon. Old logs may mention an account since removed from settings.
    fn insert_tagged_id(&mut self, id: &str) {
        if let Some((base, _)) = id.split_once(':') {
            self.insert(id, base);
        }
    }

    pub(super) fn alias(&self, id: &str) -> String {
        self.aliases
            .get(id)
            .cloned()
            .unwrap_or_else(|| id.to_owned())
    }

    fn redact(&self, input: &str) -> String {
        // Match the longest ID at the earliest position and never scan replacement text.
        // This keeps overlapping slugs and generated aliases from corrupting one another.
        let mut matches: Vec<_> = self
            .aliases
            .iter()
            .map(|(id, alias)| (id, alias, input.match_indices(id).peekable()))
            .collect();
        let mut copied = 0;
        let mut output = String::with_capacity(input.len());
        loop {
            let next = matches
                .iter_mut()
                .filter_map(|(id, alias, positions)| {
                    while positions.peek().is_some_and(|(start, _)| *start < copied) {
                        positions.next();
                    }
                    positions
                        .peek()
                        .map(|&(start, _)| (start, id.len(), *alias))
                })
                .min_by_key(|(start, len, _)| (*start, std::cmp::Reverse(*len)));
            let Some((start, len, alias)) = next else {
                output.push_str(&input[copied..]);
                return output;
            };
            output.push_str(&input[copied..start]);
            output.push_str(alias);
            copied = start + len;
        }
    }
}

/// Extract `[plugin:INSTANCE]` tag from a log line, if present.
fn plugin_id_tag_in_line(line: &str) -> Option<&str> {
    const PREFIX: &str = "[plugin:";
    let start = line.find(PREFIX)? + PREFIX.len();
    let rest = line.get(start..)?;
    let end = rest.find(']')?;
    Some(rest.get(..end)?.trim())
}

/// Drop lines for provider instances the user has **disabled** (not in sidebar order).
/// When `enabled` is empty we keep all plugin lines (cannot infer intent).
fn should_keep_line_for_enabled_plugins(line: &str, enabled: &HashSet<String>) -> bool {
    if enabled.is_empty() {
        return true;
    }
    let Some(pid) = plugin_id_tag_in_line(line) else {
        return true;
    };
    enabled.contains(pid)
}

/// High-churn lines that drown out real probe/account errors in a short tail window.
fn is_support_bundle_log_noise(line: &str) -> bool {
    if line.contains("tauri_plugin_updater::updater")
        && line.contains("update endpoint did not respond")
    {
        return true;
    }
    if line.contains("tauri_plugin_aptabase::dispatcher][TRACE]") {
        return line.contains("flushing tracking events")
            || line.contains("nothing to send")
            || line.contains("preparing ")
            || line.contains("sent ");
    }
    // Every session repeats these; they are not actionable in issue reports.
    if line.contains("quotabar_lib") && line.contains("QuotaBar v") && line.contains(" starting") {
        return true;
    }
    if line.contains("[quotabar_lib][DEBUG] app_data_dir:") {
        return true;
    }
    if line.contains("[quotabar_lib][DEBUG] resource_dir:") {
        return true;
    }
    if line.contains("quotabar_lib::local_http_api::server")
        && line.contains("local HTTP API listening")
    {
        return true;
    }
    // One-time startup / env; not actionable for issue triage.
    if line.contains("quotabar_core::proxy_config][DEBUG]")
        || line.contains("quotabar_lib::config][DEBUG]")
    {
        return true;
    }
    if line.contains("tauri_plugin_aptabase::dispatcher][DEBUG]")
        && line.contains("failed to track_event")
    {
        return true;
    }
    false
}

/// Collapse consecutive identical lines into one line with a repeat count (×N).
fn collapse_consecutive_identical_runs(lines: Vec<String>) -> Vec<String> {
    if lines.is_empty() {
        return lines;
    }
    let mut out: Vec<String> = Vec::with_capacity(lines.len());
    let mut i = 0;
    while i < lines.len() {
        let cur = &lines[i];
        let mut count = 1usize;
        while i + count < lines.len() && lines[i + count] == *cur {
            count += 1;
        }
        if count == 1 {
            out.push(cur.clone());
        } else {
            out.push(format!("{cur}  (×{count})"));
        }
        i += count;
    }
    out
}

fn truncate_chars_with_note(s: &str, max_chars: usize) -> String {
    let n = s.chars().count();
    if n <= max_chars {
        return s.to_string();
    }
    let head: String = s.chars().take(max_chars.saturating_sub(48)).collect();
    format!("{head}\n… (log tail truncated: {n} → ~{max_chars} chars)")
}

fn process_log_tail_for_bundle(
    raw: &str,
    enabled_plugin_instance_ids: Option<&HashSet<String>>,
    aliases: &mut AccountAliases,
) -> String {
    let lines: Vec<&str> = raw.lines().collect();
    let start = lines.len().saturating_sub(RAW_TAIL_MAX_LINES);
    let filtered: Vec<String> = lines[start..]
        .iter()
        .filter(|line| !is_support_bundle_log_noise(line))
        .filter(|line| {
            enabled_plugin_instance_ids
                .map(|set| should_keep_line_for_enabled_plugins(line, set))
                .unwrap_or(true)
        })
        .map(|s| (*s).to_string())
        .collect();

    let collapsed = collapse_consecutive_identical_runs(filtered);
    let take_start = collapsed.len().saturating_sub(OUT_MAX_LINES);
    for line in &collapsed[take_start..] {
        // Older reports contain this untagged producer even after its account was
        // removed from settings. Harvest the full ID before replacing shorter IDs.
        if let Some((_, rest)) = line.split_once("publishing probe ") {
            if let Some((id, _)) = rest.split_once(" panicked") {
                aliases.insert_tagged_id(id.trim());
            }
        }
        for tag in line.split("[plugin:").skip(1) {
            if let Some((id, _)) = tag.split_once(']') {
                aliases.insert_tagged_id(id.trim());
            }
        }
    }
    let tail: String = collapsed[take_start..].join("\n");
    // Redact before truncating: a long ID or secret can otherwise be cut in half.
    let redacted = redact_sensitive_text(&aliases.redact(&redact_absolute_paths(&tail)));
    truncate_chars_with_note(&redacted, OUT_MAX_CHARS)
}

fn read_log_tail_text(path: &Path, max_bytes: u64) -> Option<String> {
    let mut file = fs::File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    read_log_tail_snapshot(&mut file, len, max_bytes)
}

/// Read only the bytes in the captured length, never content appended during the read.
fn read_log_tail_snapshot(
    file: &mut (impl std::io::Read + std::io::Seek),
    len: u64,
    max_bytes: u64,
) -> Option<String> {
    use std::io::SeekFrom;
    let count = len.min(max_bytes);
    if count == 0 {
        return Some(String::new());
    }
    let start = len - count;
    let mut starts_in_line = false;
    if start > 0 {
        // One bounded lookbehind byte tells whether the tail begins at a full line.
        file.seek(SeekFrom::Start(start - 1)).ok()?;
        let mut preceding = [0u8; 1];
        file.read_exact(&mut preceding).ok()?;
        starts_in_line = preceding[0] != b'\n';
    } else {
        file.seek(SeekFrom::Start(0)).ok()?;
    }
    let mut bytes = vec![0u8; usize::try_from(count).ok()?];
    // A short read means the file was truncated during the snapshot; do not
    // publish a fragment from an inconsistent snapshot.
    file.read_exact(&mut bytes).ok()?;
    let safe_start = if starts_in_line {
        // The missing prefix might identify the remaining bytes as secret.
        // If the fragment has no newline, none of this tail is safe to keep.
        bytes
            .iter()
            .position(|&byte| byte == b'\n')
            .map_or(bytes.len(), |i| i + 1)
    } else {
        0
    };
    if start == 0 {
        String::from_utf8(bytes).ok()
    } else {
        Some(String::from_utf8_lossy(&bytes[safe_start..]).into_owned())
    }
}

pub(super) fn read_log_tail_redacted(
    path: &Path,
    enabled_plugin_instance_ids: Option<&HashSet<String>>,
    aliases: &mut AccountAliases,
) -> Option<String> {
    read_log_tail_redacted_with_limit(
        path,
        LOG_FILE_MAX_BYTES,
        enabled_plugin_instance_ids,
        aliases,
    )
}

fn read_log_tail_redacted_with_limit(
    path: &Path,
    max_bytes: u64,
    enabled_plugin_instance_ids: Option<&HashSet<String>>,
    aliases: &mut AccountAliases,
) -> Option<String> {
    let raw = read_log_tail_text(path, max_bytes)?;
    Some(process_log_tail_for_bundle(
        &raw,
        enabled_plugin_instance_ids,
        aliases,
    ))
}

#[cfg(test)]
#[path = "privacy_tests.rs"]
mod tests;
