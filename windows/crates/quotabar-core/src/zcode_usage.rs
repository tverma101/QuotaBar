use crate::log_usage_types::{TokenBreakdown, expand_tilde, find_bytes};
use crate::model_pricing::default_pricing;
use quotabar_engine::scan::Revision;
use rusqlite::{Connection, OpenFlags};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};

const VALID_COUNTS: &str = "typeof(input_tokens)='integer' AND input_tokens>=0 AND typeof(output_tokens)='integer' AND output_tokens>=0";
/// Numeric epoch-ms timestamps SQLite `date()` can represent (through
/// 9999-12-31T23:59:59Z). SQLite arithmetic coerces text to 0, and NULL,
/// negative, or out-of-range values have no local day, so those rows are
/// damaged rather than silently misdated to the epoch; the main query's
/// `day IS NOT NULL` guard still handles the localtime-shifted edge exactly.
const VALID_START: &str = "typeof(started_at) IN ('integer','real') AND started_at>=0 AND started_at<=253402300799999";
const ENTITLEMENT_KEY: &str = "zcode:usage-entitlement:subscription-v2:account:";
/// Above this many LevelDB files the entitlement result is never cached, so the
/// cached stamp vector stays bounded; correctness falls back to rescanning.
const MAX_CACHED_LEVELDB_FILES: usize = 512;

pub fn scan() -> Value {
    let sqlite_path = expand_tilde("~/.zcode/cli/db/db.sqlite");
    let leveldb_dir = dirs::data_dir()
        .map(|path| path.join("ZCode/session/Local Storage/leveldb"))
        .unwrap_or_default();
    scan_with(&sqlite_path, &leveldb_dir, default_pricing().revision(), &CACHE)
}

const EMPTY_CACHE: ScanCache = ScanCache {
    history: None,
    entitlement: None,
    #[cfg(test)]
    history_scans: 0,
    #[cfg(test)]
    entitlement_scans: 0,
};
static CACHE: Mutex<ScanCache> = Mutex::new(EMPTY_CACHE);

/// Metadata-only identity of the SQLite database plus its WAL sidecar, mirroring
/// the shared engine's ZCode scanner (`sqlite_stamp` in quotabar-engine).
#[derive(Clone, Debug, PartialEq, Eq)]
struct SqliteStamp {
    main: Revision,
    wal: Option<Revision>,
}

fn sqlite_stamp(path: &Path) -> Option<SqliteStamp> {
    let main = Revision::read(path).ok()?;
    let mut wal_os = path.as_os_str().to_os_string();
    wal_os.push("-wal");
    let wal = Revision::read(Path::new(&wal_os)).ok();
    Some(SqliteStamp { main, wal })
}

/// Metadata-only identity of one LevelDB data file. The per-file list (sorted by
/// path) changes on additions, removals, and content edits, unlike an aggregate
/// size/mtime pair which a same-size swap could collide with.
#[derive(Clone, Debug, PartialEq, Eq)]
struct LevelDbFileStamp {
    path: PathBuf,
    revision: Revision,
}

/// `None` when the directory cannot be read at all.
fn leveldb_files(dir: &Path) -> Option<Vec<LevelDbFileStamp>> {
    let mut files = Vec::new();
    for entry in fs::read_dir(dir).ok()?.flatten() {
        let path = entry.path();
        if !matches!(path.extension().and_then(|ext| ext.to_str()), Some("ldb" | "log")) {
            continue;
        }
        if let Ok(revision) = Revision::read(&path) {
            files.push(LevelDbFileStamp { path, revision });
        }
    }
    files.sort_by(|a, b| a.path.cmp(&b.path));
    Some(files)
}

struct HistoryEntry {
    path: PathBuf,
    stamp: Option<SqliteStamp>,
    pricing_revision: u64,
    local_zone: String,
    local_offset_secs: i32,
    daily: Vec<Value>,
    plan: Option<String>,
    damaged: i64,
}

struct EntitlementEntry {
    dir: PathBuf,
    files: Option<Vec<LevelDbFileStamp>>,
    snapshot: Option<Value>,
}

#[derive(Default)]
struct ScanCache {
    history: Option<HistoryEntry>,
    entitlement: Option<EntitlementEntry>,
    #[cfg(test)]
    history_scans: u64,
    #[cfg(test)]
    entitlement_scans: u64,
}

fn lock(cache: &Mutex<ScanCache>) -> MutexGuard<'_, ScanCache> {
    cache.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn scan_with(
    sqlite_path: &Path,
    leveldb_dir: &Path,
    pricing_revision: u64,
    cache: &Mutex<ScanCache>,
) -> Value {
    // The SQL groups by local dates, including historical DST rules. Two zones
    // can share today's offset while assigning older usage to different dates.
    let local_zone = iana_time_zone::get_timezone().ok();
    let local_offset_secs = chrono::Local::now().offset().local_minus_utc();
    let (daily, plan, damaged) = history_through_cache(
        sqlite_path,
        pricing_revision,
        local_zone,
        local_offset_secs,
        cache,
    );
    let entitlement =
        entitlement_through_cache(leveldb_dir, cache).map(|snapshot| public_entitlement(&snapshot));
    json!({ "daily": daily, "plan": plan, "damagedRows": damaged, "entitlement": entitlement })
}

fn history_through_cache(
    path: &Path,
    pricing_revision: u64,
    local_zone: Option<String>,
    local_offset_secs: i32,
    cache: &Mutex<ScanCache>,
) -> (Vec<Value>, Option<String>, i64) {
    let stamp = sqlite_stamp(path);
    {
        let guard = lock(cache);
        if let Some(entry) = &guard.history {
            if entry.path == path
                && entry.stamp == stamp
                && entry.pricing_revision == pricing_revision
                && Some(entry.local_zone.as_str()) == local_zone.as_deref()
                && entry.local_offset_secs == local_offset_secs
            {
                return (entry.daily.clone(), entry.plan.clone(), entry.damaged);
            }
        }
    }
    #[cfg(test)]
    {
        lock(cache).history_scans += 1;
    }
    let (daily, plan, damaged) = match scan_history(path) {
        Ok(result) => result,
        Err(error) => {
            // Read failures are never cached: the next probe retries, as before.
            log::warn!("ZCode history could not be read: {error}");
            return (vec![], None, 0);
        }
    };
    // Only cache a stable read: if the database changed under the scan, serve
    // this result but let the next probe rescan instead of caching a torn read.
    if let Some(local_zone) = local_zone.filter(|_| sqlite_stamp(path) == stamp) {
        lock(cache).history = Some(HistoryEntry {
            path: path.to_path_buf(),
            stamp,
            pricing_revision,
            local_zone,
            local_offset_secs,
            daily: daily.clone(),
            plan: plan.clone(),
            damaged,
        });
    }
    (daily, plan, damaged)
}

fn entitlement_through_cache(dir: &Path, cache: &Mutex<ScanCache>) -> Option<Value> {
    let files = leveldb_files(dir);
    let cacheable = files
        .as_ref()
        .is_none_or(|files| files.len() <= MAX_CACHED_LEVELDB_FILES);
    if cacheable {
        let guard = lock(cache);
        if let Some(entry) = &guard.entitlement {
            if entry.dir == dir && entry.files == files {
                return entry.snapshot.clone();
            }
        }
    }
    #[cfg(test)]
    {
        lock(cache).entitlement_scans += 1;
    }
    let (snapshot, complete) = read_entitlements_tracked(dir);
    if cacheable && complete && leveldb_files(dir) == files {
        lock(cache).entitlement = Some(EntitlementEntry {
            dir: dir.to_path_buf(),
            files,
            snapshot: snapshot.clone(),
        });
    }
    snapshot
}

fn scan_history(path: &Path) -> rusqlite::Result<(Vec<Value>, Option<String>, i64)> {
    if !path.exists() {
        return Ok((vec![], None, 0));
    }
    let conn = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let columns: Vec<String> = conn.prepare("PRAGMA table_info(model_usage)")?
        .query_map([], |row| row.get(1))?.collect::<rusqlite::Result<_>>()?;
    let has = |name: &str| columns.iter().any(|col| col == name);
    let damaged = conn.query_row(
        &format!("SELECT count(*) FROM model_usage WHERE NOT ({VALID_COUNTS} AND {VALID_START})"),
        [], |row| row.get(0),
    )?;
    let plan = if has("provider_id") {
        conn.query_row(
            &format!("SELECT provider_id FROM model_usage WHERE provider_id LIKE 'account:zai%' AND {VALID_START} ORDER BY started_at DESC LIMIT 1"),
            [], |row| row.get::<_, String>(0),
        ).ok().and_then(|id| {
            if id.contains("start-plan") { Some("Start Plan".into()) }
            else if id.contains("coding-plan") { Some("Coding Plan".into()) }
            else { None }
        })
    } else { None };
    // Non-text models and non-numeric cache counts become unknown-price input
    // rather than failing the typed row reads and emptying every day; TOTAL
    // (unlike SUM) saturates through REAL instead of erroring on overflow.
    let model = if has("model_id") { "CASE WHEN typeof(model_id)='text' THEN model_id END" } else { "NULL" };
    let cache_sum = |column: &str| if has(column) {
        format!("CAST(TOTAL(CASE WHEN typeof({column}) IN ('integer','real') AND {column}>0 THEN CAST({column} AS INTEGER) ELSE 0 END) AS INTEGER)")
    } else { "0".into() };
    let sql = format!(
        "SELECT date(started_at / 1000, 'unixepoch', 'localtime') AS day, {model},
                CAST(TOTAL(input_tokens) AS INTEGER), CAST(TOTAL(output_tokens) AS INTEGER), {}, {}
         FROM model_usage WHERE {VALID_COUNTS} AND {VALID_START} AND day IS NOT NULL
         GROUP BY day, {model} ORDER BY day",
        cache_sum("cache_read_input_tokens"), cache_sum("cache_creation_input_tokens")
    );
    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map([], |row| Ok((
        row.get::<_, String>(0)?, row.get::<_, Option<String>>(1)?,
        row.get::<_, i64>(2)?, row.get::<_, i64>(3)?, row.get::<_, i64>(4)?, row.get::<_, i64>(5)?,
    )))?;
    let mut days: BTreeMap<String, (i64, Option<f64>, bool)> = BTreeMap::new();
    for row in rows {
        let (day, model, input, output, read, write) = row?;
        if input == 0 && output == 0 { continue; }
        let cost = model.and_then(|name| {
            default_pricing().estimated_cost_dollars(&name, &TokenBreakdown {
                input: i32::try_from(input.saturating_sub(read).saturating_sub(write).max(0)).ok()?,
                output: i32::try_from(output).ok()?,
                cache_read: i32::try_from(read).ok()?,
                cache_write5m: i32::try_from(write).ok()?,
                ..TokenBreakdown::default()
            })
        });
        let entry = days.entry(day).or_default();
        entry.0 = entry.0.saturating_add(input.saturating_add(output));
        if let Some(cost) = cost { *entry.1.get_or_insert(0.0) += cost; }
        else { entry.2 = true; }
    }
    Ok((days.into_iter().map(|(date, (tokens, cost, unpriced))| {
        json!({ "date": date, "totalTokens": tokens, "totalCost": if unpriced { None } else { cost } })
    }).collect(), plan, damaged))
}

fn latest_snapshot(bytes: &[u8]) -> Option<Value> {
    let mut best: Option<Value> = None;
    let key = ENTITLEMENT_KEY.as_bytes();
    let marker = b"{\"cachedAt\"";
    let mut start = 0;
    while let Some(offset) = find_bytes(&bytes[start..], key) {
        start += offset + key.len();
        let end = (start + 512).min(bytes.len());
        if let Some(offset) = find_bytes(&bytes[start..end], marker) {
            let from = start + offset;
            let mut candidates = serde_json::Deserializer::from_slice(&bytes[from..(from + 25_000).min(bytes.len())])
                .into_iter::<Value>();
            if let Some(Ok(candidate)) = candidates.next() {
                if candidate["snapshot"].is_object() && cached_at(&candidate) > best.as_ref().and_then(cached_at) {
                    best = Some(candidate);
                }
            }
        }
    }
    best
}

fn cached_at(value: &Value) -> Option<i64> {
    value["cachedAt"].as_i64().filter(|n| *n >= 0)
}

fn public_entitlement(snapshot: &Value) -> Value {
    let pick = |value: &Value, fields: &[&str]| -> Value {
        Value::Object(fields.iter().filter_map(|field| {
            value.get(field).filter(|value| value.is_string() || value.is_number())
                .map(|value| ((*field).to_string(), value.clone()))
        }).collect())
    };
    let rows = |value: &Value| value.as_array().cloned().unwrap_or_default();
    let quota = &snapshot["quota"];
    let limits: Vec<_> = rows(&quota["limits"]).iter().map(|limit|
        pick(limit, &["planId", "period", "unit", "usage", "remaining", "nextResetTime"])).collect();
    let details: Vec<_> = rows(&snapshot["subscription"]["details"]).iter().map(|detail| {
        let mut output = pick(detail, &["productId", "productName", "billingCycle", "expireTime", "beginTime"]);
        output["entitlements"] = Value::Array(rows(&detail["entitlements"]).iter()
            .map(|entry| pick(entry, &["effectiveTime"])).collect());
        output
    }).collect();
    json!({ "quota": { "level": quota["level"].as_str(), "limits": limits }, "subscription": { "details": details } })
}

#[cfg(test)]
fn read_entitlements(path: &Path) -> Option<Value> {
    read_entitlements_tracked(path).0
}

/// Like reading the latest entitlement snapshot, plus whether every listed data
/// file could be read. Incomplete reads are never cached, so the next probe
/// retries them instead of serving a snapshot parsed from a partial file set.
fn read_entitlements_tracked(path: &Path) -> (Option<Value>, bool) {
    let entries = match fs::read_dir(path) {
        Ok(entries) => entries,
        Err(_) => return (None, false),
    };
    let mut complete = true;
    let mut candidates: Vec<Value> = Vec::new();
    for entry in entries.flatten() {
        let entry_path = entry.path();
        if !matches!(entry_path.extension().and_then(|ext| ext.to_str()), Some("ldb" | "log")) {
            continue;
        }
        match fs::read(&entry_path) {
            Ok(bytes) => {
                if let Some(candidate) = latest_snapshot(&bytes) {
                    candidates.push(candidate);
                }
            }
            Err(_) => complete = false,
        }
    }
    (
        candidates
            .into_iter()
            .max_by_key(cached_at)
            .and_then(|value| value.get("snapshot").cloned()),
        complete,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scans_minimal_history_without_counting_invalid_rows() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("db.sqlite");
        let db = Connection::open(&path).unwrap();
        db.execute_batch("CREATE TABLE model_usage(started_at, input_tokens, output_tokens, provider_id);
            INSERT INTO model_usage VALUES
                (1770206400000, 12, 4, 'account:zai:coding-plan'),
                (1770206400000, 'invalid', 5, NULL);").unwrap();
        let (rows, plan, damaged) = scan_history(&path).unwrap();
        assert_eq!(damaged, 1);
        assert_eq!(plan.as_deref(), Some("Coding Plan"));
        assert_eq!(rows[0]["totalTokens"], 16);
        assert!(rows[0]["totalCost"].is_null());
    }

    #[test]
    fn selects_latest_entitlement_across_compacted_records() {
        let dir = tempfile::tempdir().unwrap();
        for (name, revision) in [("001.log", 11), ("002.ldb", 7)] {
            fs::write(dir.path().join(name), format!(
                "binary\0{ENTITLEMENT_KEY}example\0{{\"cachedAt\":{revision},\"snapshot\":{{\"revision\":{revision}}}}}tail"
            )).unwrap();
        }
        assert_eq!(read_entitlements(dir.path()).unwrap()["revision"], 11);
    }

    fn scan_counts(cache: &Mutex<ScanCache>) -> (u64, u64) {
        let guard = lock(cache);
        (guard.history_scans, guard.entitlement_scans)
    }

    fn write_leveldb(dir: &Path, name: &str, cached_at: i64, level: &str) {
        fs::write(
            dir.join(name),
            format!(
                "binary\0{ENTITLEMENT_KEY}example\0{{\"cachedAt\":{cached_at},\"snapshot\":{{\"quota\":{{\"level\":\"{level}\",\"limits\":[]}},\"subscription\":{{\"details\":[]}}}}}}tail"
            ),
        )
        .unwrap();
    }

    fn write_history_db(path: &Path) {
        let db = Connection::open(path).unwrap();
        db.execute_batch(
            "CREATE TABLE model_usage(started_at, input_tokens, output_tokens, provider_id, model_id);
             INSERT INTO model_usage VALUES (1770206400000, 12, 4, 'account:zai:coding-plan', 'glm-5');",
        )
        .unwrap();
    }

    #[test]
    fn changing_zones_with_the_same_current_offset_invalidates_history() {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("db.sqlite");
        write_history_db(&db_path);
        let cache = Mutex::new(ScanCache::default());
        for zone in ["America/Phoenix", "America/Denver", "America/Denver"] {
            history_through_cache(&db_path, 7, Some(zone.into()), -7 * 3600, &cache);
        }
        assert_eq!(scan_counts(&cache), (2, 0));
    }

    #[test]
    fn repeated_scan_with_unchanged_sources_does_not_rescan() {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("db.sqlite");
        write_history_db(&db_path);
        let leveldb = dir.path().join("leveldb");
        fs::create_dir(&leveldb).unwrap();
        write_leveldb(&leveldb, "001.log", 11, "pro");
        let cache = Mutex::new(ScanCache::default());

        let first = scan_with(&db_path, &leveldb, 7, &cache);
        let second = scan_with(&db_path, &leveldb, 7, &cache);

        assert_eq!(first, second);
        assert_eq!(first["daily"][0]["totalTokens"], 16);
        assert_eq!(first["plan"], "Coding Plan");
        assert_eq!(first["entitlement"]["quota"]["level"], "pro");
        // One real SQL group-by and one LevelDB read served both probes.
        assert_eq!(scan_counts(&cache), (1, 1));
    }

    #[test]
    fn sqlite_insert_and_leveldb_addition_invalidate_cache() {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("db.sqlite");
        write_history_db(&db_path);
        let leveldb = dir.path().join("leveldb");
        fs::create_dir(&leveldb).unwrap();
        write_leveldb(&leveldb, "001.log", 11, "pro");
        let cache = Mutex::new(ScanCache::default());
        let first = scan_with(&db_path, &leveldb, 7, &cache);
        assert_eq!(first["daily"][0]["totalTokens"], 16);
        assert_eq!(scan_counts(&cache), (1, 1));

        // Real invalidation: a new usage row changes the database stamp.
        {
            let db = Connection::open(&db_path).unwrap();
            db.execute(
                "INSERT INTO model_usage VALUES (1770206400000, 3, 1, NULL, 'glm-5')",
                [],
            )
            .unwrap();
        }
        // A newly added LevelDB file changes the entitlement stamp.
        write_leveldb(&leveldb, "002.ldb", 12, "max");

        let after = scan_with(&db_path, &leveldb, 7, &cache);
        assert_eq!(after["daily"][0]["totalTokens"], 20);
        assert_eq!(after["entitlement"]["quota"]["level"], "max");
        assert_eq!(scan_counts(&cache), (2, 2));

        // The refreshed results are cached again for unchanged sources.
        let again = scan_with(&db_path, &leveldb, 7, &cache);
        assert_eq!(again, after);
        assert_eq!(scan_counts(&cache), (2, 2));
    }

    #[test]
    fn pricing_revision_change_rescans_history_only() {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("db.sqlite");
        write_history_db(&db_path);
        let leveldb = dir.path().join("leveldb");
        fs::create_dir(&leveldb).unwrap();
        write_leveldb(&leveldb, "001.log", 11, "pro");
        let cache = Mutex::new(ScanCache::default());

        scan_with(&db_path, &leveldb, 7, &cache);
        scan_with(&db_path, &leveldb, 7, &cache);
        assert_eq!(scan_counts(&cache), (1, 1));

        scan_with(&db_path, &leveldb, 8, &cache);
        // Pricing feeds only the history costs; the entitlement stays cached.
        assert_eq!(scan_counts(&cache), (2, 1));
    }

    #[test]
    fn sqlite_read_errors_are_not_cached() {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("db.sqlite");
        {
            // A valid SQLite file without the model_usage table fails the scan.
            let db = Connection::open(&db_path).unwrap();
            db.execute_batch("CREATE TABLE other(x);").unwrap();
        }
        let leveldb = dir.path().join("missing-leveldb");
        let cache = Mutex::new(ScanCache::default());

        let first = scan_with(&db_path, &leveldb, 7, &cache);
        let second = scan_with(&db_path, &leveldb, 7, &cache);

        assert!(first["daily"].as_array().unwrap().is_empty());
        assert_eq!(first, second);
        // Both probes retried the failing reads instead of caching the failure.
        assert_eq!(scan_counts(&cache), (2, 2));
    }

    #[test]
    fn sqlite_stamp_changes_when_wal_file_appears() {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("db.sqlite");
        {
            let db = Connection::open(&db_path).unwrap();
            db.execute_batch("CREATE TABLE t(x);").unwrap();
        }
        let before = sqlite_stamp(&db_path).unwrap();
        assert!(before.wal.is_none());

        fs::write(dir.path().join("db.sqlite-wal"), b"wal").unwrap();

        let after = sqlite_stamp(&db_path).unwrap();
        assert!(after.wal.is_some());
        assert_ne!(before, after);
    }

    #[test]
    fn malformed_timestamps_are_damaged_not_misdated_to_the_epoch() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("db.sqlite");
        let db = Connection::open(&path).unwrap();
        db.execute_batch(
            "CREATE TABLE model_usage(started_at, input_tokens, output_tokens, provider_id, model_id);
             INSERT INTO model_usage VALUES
                 (1770206400000, 12, 4, 'account:zai:coding-plan', 'glm-5'),
                 ('not-a-time', 10, 5, NULL, 'glm-5'),
                 (NULL, 7, 3, NULL, 'glm-5'),
                 (-1500, 1, 1, NULL, 'glm-5'),
                 (9223372036854775807, 2, 2, NULL, 'glm-5');",
        )
        .unwrap();
        let (rows, plan, damaged) = scan_history(&path).unwrap();
        assert_eq!(damaged, 4);
        assert_eq!(plan.as_deref(), Some("Coding Plan"));
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0]["totalTokens"], 16);
    }

    #[test]
    fn non_text_model_and_non_integer_cache_values_do_not_empty_history() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("db.sqlite");
        let db = Connection::open(&path).unwrap();
        db.execute_batch(
            "CREATE TABLE model_usage(started_at, input_tokens, output_tokens, cache_read_input_tokens, cache_creation_input_tokens, model_id);
             INSERT INTO model_usage VALUES
                 (1770206400000, 100, 20, 30, 0, 'glm-5'),
                 (1770206400000, 10, 5, 1.5, 0, 42),
                 (1770206400000, 3, 2, 0, 0, x'00ff'),
                 (1770206400000, 1, 1, 'abc', 0, 'glm-5');",
        )
        .unwrap();
        let (rows, _plan, damaged) = scan_history(&path).unwrap();
        assert_eq!(damaged, 0);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0]["totalTokens"], 142);
        // The non-text model rows have no readable price, so the day cost stays unknown.
        assert!(rows[0]["totalCost"].is_null());
    }

    #[test]
    fn overflowing_token_sums_saturate_instead_of_emptying_history() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("db.sqlite");
        let db = Connection::open(&path).unwrap();
        db.execute_batch(
            "CREATE TABLE model_usage(started_at, input_tokens, output_tokens, model_id);
             INSERT INTO model_usage VALUES
                 (1770206400000, 9223372036854775807, 0, 'glm-5'),
                 (1770206400000, 9223372036854775807, 0, 'glm-5');",
        )
        .unwrap();
        let (rows, _plan, _damaged) = scan_history(&path).unwrap();
        assert_eq!(rows[0]["totalTokens"], i64::MAX);
        assert!(rows[0]["totalCost"].is_null());
    }
}
