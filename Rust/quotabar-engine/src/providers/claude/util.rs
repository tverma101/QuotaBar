//! Small helpers shared by the Claude log modules.

use chrono::{DateTime, Datelike, Days, Local, LocalResult, NaiveDate, TimeZone, Utc};
use sha2::{Digest, Sha256};
use std::path::{Component, Path, PathBuf};

/// Start of the local-calendar day `days_back` days before `now` (Swift `JSONLScanning.sinceDate`):
/// the lower bound of the scan window, in the machine's time zone.
pub fn since_date(days_back: usize, now: f64) -> f64 {
    let Some(utc) = DateTime::from_timestamp(now.floor() as i64, 0) else {
        return now;
    };
    let today = utc.with_timezone(&Local).date_naive();
    today
        .checked_sub_days(Days::new(days_back as u64))
        .and_then(start_of_local_day)
        .unwrap_or(now)
}

/// The first instant of `date` in the local zone (a midnight skipped by a DST jump starts at the first
/// valid hour; an ambiguous midnight takes the earlier instant).
fn start_of_local_day(date: NaiveDate) -> Option<f64> {
    (0..4).find_map(|hour| {
        let midnight = date.and_hms_opt(hour, 0, 0)?;
        match Local.from_local_datetime(&midnight) {
            LocalResult::Single(t) | LocalResult::Ambiguous(t, _) => Some(t.timestamp() as f64),
            LocalResult::None => None,
        }
    })
}

fn metadata_mtime_nanos(metadata: &std::fs::Metadata) -> u128 {
    metadata
        .modified()
        .ok()
        .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|duration| duration.as_nanos())
        .unwrap_or(0)
}

/// Stable identity of the local time zone rules: `TZ`, the `/etc/localtime` target and metadata
/// (size + mtime), the matching zoneinfo file metadata, and the tzdata version marker. A tzdata
/// update or system zone change invalidates fold keys once; a sliding scan window does not.
fn zone_identity() -> String {
    let mut parts = Vec::new();
    if let Ok(tz) = std::env::var("TZ") {
        if !tz.is_empty() {
            parts.push(format!("tz={tz}"));
            let name = tz.trim_start_matches(':');
            if !name.is_empty() {
                for base in ["/usr/share/zoneinfo", "/var/db/timezone/zoneinfo"] {
                    let path = Path::new(base).join(name);
                    if let Ok(meta) = std::fs::metadata(&path) {
                        parts.push(format!(
                            "{base}/{name}:{}:{}",
                            meta.len(),
                            metadata_mtime_nanos(&meta)
                        ));
                        break;
                    }
                }
            }
        }
    }
    if let Ok(target) = std::fs::read_link("/etc/localtime") {
        parts.push(format!("localtime={}", target.display()));
    }
    if let Ok(meta) = std::fs::metadata("/etc/localtime") {
        parts.push(format!(
            "localtime-meta={}:{}",
            meta.len(),
            metadata_mtime_nanos(&meta)
        ));
    }
    for marker in [
        "/var/db/timezone/zoneinfo/+VERSION",
        "/usr/share/zoneinfo/+VERSION",
    ] {
        if let Ok(version) = std::fs::read_to_string(marker) {
            parts.push(format!("tzdata={}", version.trim()));
            break;
        }
    }
    parts.join("|")
}

fn utc_month_day(year: i32, month: u32, day: u32) -> Option<f64> {
    Utc.with_ymd_and_hms(year, month, day, 0, 0, 0)
        .single()
        .map(|time| time.timestamp() as f64)
}

fn utc_year_range(since: f64, now: f64) -> Option<(i32, i32)> {
    let start = DateTime::from_timestamp(since.floor() as i64, 0)?
        .with_timezone(&Utc)
        .year();
    let end = DateTime::from_timestamp(now.floor() as i64, 0)?
        .with_timezone(&Utc)
        .year();
    (start <= end).then_some((start, end))
}

fn zone_signature_with(
    since: f64,
    now: f64,
    identity: &str,
    offset: &dyn Fn(f64) -> String,
) -> String {
    let mut raw = identity.to_string();
    raw.push('|');
    raw.push_str(&offset(since));
    raw.push('/');
    raw.push_str(&offset(now));
    if let Some((start, end)) = utc_year_range(since, now) {
        let start = start.max(end - 200);
        for year in start..=end {
            for month in 1..=12u32 {
                for day in [1u32, 15u32] {
                    if let Some(t) = utc_month_day(year, month, day) {
                        raw.push('/');
                        raw.push_str(&offset(t));
                    }
                }
            }
        }
    }
    stable_fingerprint(&raw)
}

/// A stable signature of the local time zone and its UTC offsets across `[since, now]`: part of
/// persisted fold keys, so a zone change, tzdata update, or changed regional DST rule inside the
/// window never reuses day buckets cut in the old calendar. Fixed UTC calendar probes detect
/// interior offsets without sampling at moving timestamps, keeping the key stable as the window
/// slides.
pub fn zone_signature(since: f64, now: f64) -> String {
    let offset = |t: f64| {
        DateTime::from_timestamp(t.floor() as i64, 0).map_or_else(
            || "?".to_string(),
            |utc| utc.with_timezone(&Local).offset().to_string(),
        )
    };
    zone_signature_with(since, now, &zone_identity(), &offset)
}

/// Stable short fingerprint for diagnostic keys and partition names (Swift
/// `JSONLScanCachePaths.stableFingerprint`), so a user's paths never appear in either.
pub fn stable_fingerprint(value: &str) -> String {
    Sha256::digest(value.as_bytes())
        .iter()
        .take(8)
        .map(|b| format!("{b:02x}"))
        .collect()
}

/// Swift `resolvingSymlinksInPath().standardizedFileURL`: symlinks resolved as far as the path exists
/// (the missing tail is kept), `.` and `..` folded away.
pub fn resolve_path(path: &Path) -> PathBuf {
    let absolute = std::path::absolute(path).unwrap_or_else(|_| path.to_path_buf());
    if let Ok(real) = std::fs::canonicalize(&absolute) {
        return real;
    }
    let mut existing = standardize(&absolute);
    let mut tail = Vec::new();
    while let Some(name) = existing.file_name().map(|n| n.to_owned()) {
        tail.push(name);
        existing.pop();
        if let Ok(mut real) = std::fs::canonicalize(&existing) {
            real.extend(tail.iter().rev());
            return real;
        }
    }
    standardize(&absolute)
}

fn standardize(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for component in path.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            other => out.push(other.as_os_str()),
        }
    }
    out
}

/// Swift `expandHome` against an explicit home directory.
pub fn expand_home(home: &Path, path: &str) -> PathBuf {
    if path == "~" {
        return home.to_path_buf();
    }
    match path.strip_prefix("~/").or_else(|| path.strip_prefix("~\\")) {
        Some(rest) => home.join(rest),
        None => PathBuf::from(path),
    }
}

/// Swift `UUID(uuidString:)` followed by `.uuidString.lowercased()`: the canonical 8-4-4-4-12 hex
/// spelling only.
pub fn normalized_uuid(raw: &str) -> Option<String> {
    let bytes = raw.as_bytes();
    let shaped = bytes.len() == 36
        && bytes.iter().enumerate().all(|(i, b)| match i {
            8 | 13 | 18 | 23 => *b == b'-',
            _ => b.is_ascii_hexdigit(),
        });
    shaped.then(|| raw.to_ascii_lowercase())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn utc_seconds(year: i32, month: u32, day: u32) -> f64 {
        utc_month_day(year, month, day).unwrap()
    }

    #[test]
    fn zone_signature_stays_stable_while_the_window_slides_within_a_rule_period() {
        let since = utc_seconds(2024, 1, 1);
        let now = utc_seconds(2026, 6, 15);
        let summer_rule = |t: f64| {
            let utc = DateTime::from_timestamp(t.floor() as i64, 0)
                .unwrap()
                .with_timezone(&Utc);
            if (4..=10).contains(&utc.month()) {
                "+02".to_string()
            } else {
                "+01".to_string()
            }
        };
        let base = zone_signature_with(since, now, "zone-a", &summer_rule);
        let later = zone_signature_with(since, now + 5.0 * 86_400.0, "zone-a", &summer_rule);
        assert_eq!(base, later);
        assert_ne!(
            base,
            zone_signature_with(since, now, "zone-b", &summer_rule)
        );

        // A changed DST rule with the same endpoints must still change the signature.
        let earlier_spring = |t: f64| {
            let utc = DateTime::from_timestamp(t.floor() as i64, 0)
                .unwrap()
                .with_timezone(&Utc);
            if (3..=10).contains(&utc.month()) {
                "+02".to_string()
            } else {
                "+01".to_string()
            }
        };
        assert_ne!(
            base,
            zone_signature_with(since, now, "zone-a", &earlier_spring)
        );
    }

    #[test]
    fn zone_signature_changes_when_the_endpoint_offset_changes() {
        let since = utc_seconds(2024, 1, 1);
        let before = utc_seconds(2026, 4, 1);
        let after = utc_seconds(2026, 11, 1);
        let rule = |t: f64| {
            let utc = DateTime::from_timestamp(t.floor() as i64, 0)
                .unwrap()
                .with_timezone(&Utc);
            if (4..=10).contains(&utc.month()) {
                "+02".to_string()
            } else {
                "+01".to_string()
            }
        };
        assert_ne!(
            zone_signature_with(since, before, "zone-a", &rule),
            zone_signature_with(since, after, "zone-a", &rule)
        );
    }
}
