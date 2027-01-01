use crate::log_usage_types::{TokenBreakdown, expand_tilde, find_bytes};
use crate::model_pricing::default_pricing;
use quotabar_engine::providers::zai::zcode::source::{
    LevelDbSignature, leveldb_signature, local_zone_key,
};
use quotabar_engine::sqlite::{SourceSignature, source_signature};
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
const VALID_START: &str =
    "typeof(started_at) IN ('integer','real') AND started_at>=0 AND started_at<=253402300799999";
const ENTITLEMENT_KEY: &str = "zcode:usage-entitlement:subscription-v2:account:";
pub fn scan() -> Value {
    let sqlite_path = expand_tilde("~/.zcode/cli/db/db.sqlite");
    let leveldb_dir = dirs::data_dir()
        .map(|path| path.join("ZCode/session/Local Storage/leveldb"))
        .unwrap_or_default();
    scan_with(
        &sqlite_path,
        &leveldb_dir,
        default_pricing().revision(),
        &CACHE,
    )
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

struct HistoryEntry {
    path: PathBuf,
    stamp: SourceSignature,
    pricing_revision: u64,
    local_zone: String,
    local_offset_secs: i32,
    daily: Vec<Value>,
    plan: Option<String>,
    damaged: i64,
}

struct EntitlementEntry {
    dir: PathBuf,
    files: LevelDbSignature,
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
    cache
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn scan_with(
    sqlite_path: &Path,
    leveldb_dir: &Path,
    pricing_revision: u64,
    cache: &Mutex<ScanCache>,
) -> Value {
    // The SQL groups by local dates, including historical DST rules. Two zones
    // can share today's offset while assigning older usage to different dates.
    let local_zone = local_zone_key();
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
    let stamp = source_signature(path);
    {
        let guard = lock(cache);
        if let Some(entry) = &guard.history {
            if stamp.is_reusable()
                && entry.stamp.is_reusable()
                && entry.path == path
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
    if let Some(local_zone) =
        local_zone.filter(|_| stamp.is_reusable() && source_signature(path) == stamp)
    {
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
    let files = leveldb_signature(dir);
    let cacheable = files.as_ref().is_some_and(LevelDbSignature::is_reusable);
    if cacheable {
        let guard = lock(cache);
        if let Some(entry) = &guard.entitlement {
            if entry.dir == dir && Some(&entry.files) == files.as_ref() && entry.files.is_reusable()
            {
                return entry.snapshot.clone();
            }
        }
    }
    #[cfg(test)]
    {
        lock(cache).entitlement_scans += 1;
    }
    // Read the captured inventory so a transient add/read/remove cannot cache
    // a grant under an unchanged empty pre/post signature.
    let (snapshot, complete) = files.as_ref().map_or_else(
        || read_entitlements_tracked(dir),
        |files| read_entitlement_paths(files.paths()),
    );
    if cacheable && complete && leveldb_signature(dir) == files {
        lock(cache).entitlement = Some(EntitlementEntry {
            dir: dir.to_path_buf(),
            files: files.expect("cacheable LevelDB inventory"),
            snapshot: snapshot.clone(),
        });
    }
    snapshot
}

fn scan_history(path: &Path) -> rusqlite::Result<(Vec<Value>, Option<String>, i64)> {
    if matches!(fs::metadata(path), Err(error) if error.kind() == std::io::ErrorKind::NotFound) {
        return Ok((vec![], None, 0));
    }
    let conn = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let columns: Vec<String> = conn
        .prepare("PRAGMA table_info(model_usage)")?
        .query_map([], |row| row.get(1))?
        .collect::<rusqlite::Result<_>>()?;
    let has = |name: &str| columns.iter().any(|col| col == name);
    let damaged = conn.query_row(
        &format!("SELECT count(*) FROM model_usage WHERE NOT ({VALID_COUNTS} AND {VALID_START})"),
        [],
        |row| row.get(0),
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
    } else {
        None
    };
    // Non-text models and non-numeric cache counts become unknown-price input
    // rather than failing the typed row reads and emptying every day; TOTAL
    // (unlike SUM) saturates through REAL instead of erroring on overflow.
    let model = if has("model_id") {
        "CASE WHEN typeof(model_id)='text' THEN model_id END"
    } else {
        "NULL"
    };
    let cache_sum = |column: &str| {
        if has(column) {
            format!(
                "CAST(TOTAL(CASE WHEN typeof({column}) IN ('integer','real') AND {column}>0 THEN CAST({column} AS INTEGER) ELSE 0 END) AS INTEGER)"
            )
        } else {
            "0".into()
        }
    };
    let sql = format!(
        "SELECT date(started_at / 1000, 'unixepoch', 'localtime') AS day, {model},
                CAST(TOTAL(input_tokens) AS INTEGER), CAST(TOTAL(output_tokens) AS INTEGER), {}, {}
         FROM model_usage WHERE {VALID_COUNTS} AND {VALID_START} AND day IS NOT NULL
         GROUP BY day, {model} ORDER BY day",
        cache_sum("cache_read_input_tokens"),
        cache_sum("cache_creation_input_tokens")
    );
    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, Option<String>>(1)?,
            row.get::<_, i64>(2)?,
            row.get::<_, i64>(3)?,
            row.get::<_, i64>(4)?,
            row.get::<_, i64>(5)?,
        ))
    })?;
    let mut days: BTreeMap<String, (i64, Option<f64>, bool)> = BTreeMap::new();
    for row in rows {
        let (day, model, input, output, read, write) = row?;
        if input == 0 && output == 0 {
            continue;
        }
        let cost = model.and_then(|name| {
            default_pricing().estimated_cost_dollars(
                &name,
                &TokenBreakdown {
                    input: i32::try_from(input.saturating_sub(read).saturating_sub(write).max(0))
                        .ok()?,
                    output: i32::try_from(output).ok()?,
                    cache_read: i32::try_from(read).ok()?,
                    cache_write5m: i32::try_from(write).ok()?,
                    ..TokenBreakdown::default()
                },
            )
        });
        let entry = days.entry(day).or_default();
        entry.0 = entry.0.saturating_add(input.saturating_add(output));
        if let Some(cost) = cost {
            *entry.1.get_or_insert(0.0) += cost;
        } else {
            entry.2 = true;
        }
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
            let mut candidates = serde_json::Deserializer::from_slice(
                &bytes[from..(from + 25_000).min(bytes.len())],
            )
            .into_iter::<Value>();
            if let Some(Ok(candidate)) = candidates.next() {
                if candidate["snapshot"].is_object()
                    && cached_at(&candidate) > best.as_ref().and_then(cached_at)
                {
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
        Value::Object(
            fields
                .iter()
                .filter_map(|field| {
                    value
                        .get(field)
                        .filter(|value| value.is_string() || value.is_number())
                        .map(|value| ((*field).to_string(), value.clone()))
                })
                .collect(),
        )
    };
    let rows = |value: &Value| value.as_array().cloned().unwrap_or_default();
    let quota = &snapshot["quota"];
    let limits: Vec<_> = rows(&quota["limits"])
        .iter()
        .map(|limit| {
            pick(
                limit,
                &[
                    "planId",
                    "period",
                    "unit",
                    "usage",
                    "remaining",
                    "nextResetTime",
                ],
            )
        })
        .collect();
    let details: Vec<_> = rows(&snapshot["subscription"]["details"])
        .iter()
        .map(|detail| {
            let mut output = pick(
                detail,
                &[
                    "productId",
                    "productName",
                    "billingCycle",
                    "expireTime",
                    "beginTime",
                ],
            );
            output["entitlements"] = Value::Array(
                rows(&detail["entitlements"])
                    .iter()
                    .map(|entry| pick(entry, &["effectiveTime"]))
                    .collect(),
            );
            output
        })
        .collect();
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
    if let Some(files) = leveldb_signature(path) {
        return read_entitlement_paths(files.paths());
    }
    let entries = match fs::read_dir(path) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return (None, true),
        Err(_) => {
            log::warn!("ZCode entitlements could not be listed; retrying next refresh.");
            return (None, false);
        }
    };
    let mut complete = true;
    let mut files = Vec::new();
    for entry in entries {
        let entry = match entry {
            Ok(entry) => entry,
            Err(_) => {
                complete = false;
                continue;
            }
        };
        let entry_path = entry.path();
        if !matches!(
            entry_path.extension().and_then(|ext| ext.to_str()),
            Some("ldb" | "log")
        ) {
            continue;
        }
        files.push(entry_path);
    }
    let (snapshot, reads_complete) = read_entitlement_paths(files.iter().map(PathBuf::as_path));
    if !complete {
        log::warn!("Some ZCode entitlements could not be listed; retrying next refresh.");
    }
    (snapshot, complete && reads_complete)
}

fn read_entitlement_paths<'a>(files: impl Iterator<Item = &'a Path>) -> (Option<Value>, bool) {
    let mut complete = true;
    let mut candidates: Vec<Value> = Vec::new();
    for path in files {
        match fs::read(path) {
            Ok(bytes) => {
                if let Some(candidate) = latest_snapshot(&bytes) {
                    candidates.push(candidate);
                }
            }
            Err(_) => complete = false,
        }
    }
    if !complete {
        log::warn!("Some ZCode entitlements could not be read; retrying next refresh.");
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
#[path = "zcode_usage_tests.rs"]
mod tests;
