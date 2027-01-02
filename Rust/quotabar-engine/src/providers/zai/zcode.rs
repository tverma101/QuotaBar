//! Local ZCode SQLite + LevelDB scanner and source-coherent disk cache.

use super::zcode_leveldb::{
    scan_leveldb_entitlement_tracked, ZCodeAllowance, ZCodeEntitlementSnapshot,
};
use crate::accounting::LogUsageScan;
use crate::paths;
use crate::pricing::ModelPricing;
use crate::sqlite::{source_signature, SourceSignature, SqliteError};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use source::{CalendarKey, LevelDbSignature};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

#[cfg(test)]
#[path = "zcode_cache_tests.rs"]
mod cache_tests;
#[path = "zcode_history.rs"]
mod history;
#[path = "zcode_source.rs"]
pub mod source;
#[cfg(test)]
#[path = "zcode_sql_tests.rs"]
mod sql_tests;

pub const DEFAULT_SQLITE_PATH: &str = "~/.zcode/cli/db/db.sqlite";
pub const UNREADABLE_HISTORY_WARNING: &str = "Couldn't read ZCode token usage.";
const CACHE_SCHEMA: i32 = 3;
const MAX_CACHE_BYTES: usize = 64 * 1024 * 1024;
/// Frequent source changes update memory immediately but persist at most once per interval so a
/// large history cache cannot rewrite the SSD on every refresh.
const DISK_CACHE_WRITE_INTERVAL_SECONDS: f64 = 300.0;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ZCodeUsageResult {
    pub total_tokens: Option<f64>,
    pub plan_name: Option<String>,
    pub log_scan: Option<LogUsageScan>,
    pub weekend_build: Option<ZCodeAllowance>,
    pub damaged_rows: usize,
    pub sqlite_read_failure: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub entitlement: Option<Value>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct DiskCacheRecord {
    schema: i32,
    sqlite_path: PathBuf,
    leveldb_path: PathBuf,
    sqlite_stamp: SourceSignature,
    leveldb_stamp: LevelDbSignature,
    pricing_token: String,
    calendar: CalendarKey,
    scanned_at: f64,
    sqlite_part: SqlitePart,
    entitlement: Option<ZCodeEntitlementSnapshot>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct SqlitePart {
    total_tokens: Option<f64>,
    plan_name: Option<String>,
    log_scan: Option<LogUsageScan>,
    damaged_rows: usize,
    sqlite_error: Option<String>,
}

#[derive(Clone, Default)]
struct ScannerCache {
    sqlite_part: Option<SqlitePart>,
    sqlite_stamp: SourceSignature,
    sqlite_pricing_token: Option<String>,
    calendar: Option<CalendarKey>,
    entitlement: Option<ZCodeEntitlementSnapshot>,
    has_cached_entitlement: bool,
    leveldb_stamp: Option<LevelDbSignature>,
    scanned_at: Option<f64>,
    last_disk_write: Option<f64>,
    #[cfg(test)]
    reads: (usize, usize),
    #[cfg(test)]
    disk_writes: usize,
}

#[derive(Clone)]
pub struct ZCodeUsageScanner {
    pub sqlite_path: PathBuf,
    pub leveldb_dir: PathBuf,
    pub cache_dir_override: Option<PathBuf>,
    cache: Arc<Mutex<ScannerCache>>,
}

impl ZCodeUsageScanner {
    pub fn live() -> Self {
        Self::new(
            paths::expand_home(DEFAULT_SQLITE_PATH),
            paths::platform_app_support().join("ZCode/session/Local Storage/leveldb"),
        )
    }

    pub fn new(sqlite_path: PathBuf, leveldb_dir: PathBuf) -> Self {
        Self {
            sqlite_path,
            leveldb_dir,
            cache_dir_override: None,
            cache: Arc::new(Mutex::new(ScannerCache::default())),
        }
    }

    pub fn with_cache_dir(mut self, dir: PathBuf) -> Self {
        self.cache_dir_override = Some(dir);
        self
    }

    pub fn unload_caches(&self) {
        *self.cache.lock().unwrap_or_else(|e| e.into_inner()) = ScannerCache::default();
    }

    pub fn has_history(&self) -> bool {
        self.sqlite_path.exists() || self.leveldb_dir.exists()
    }

    pub fn usage(
        &self,
        now: Option<f64>,
        pricing: &ModelPricing,
    ) -> Result<Option<ZCodeUsageResult>, SqliteError> {
        self.usage_with(now, pricing, source::calendar_key, || {})
    }

    fn usage_with(
        &self,
        now: Option<f64>,
        pricing: &ModelPricing,
        calendar_key: impl Fn() -> Option<CalendarKey>,
        after_read: impl FnOnce(),
    ) -> Result<Option<ZCodeUsageResult>, SqliteError> {
        let sqlite_stamp = source_signature(&self.sqlite_path);
        let leveldb_stamp = source::leveldb_signature(&self.leveldb_dir);
        let sqlite_reusable = sqlite_stamp.is_reusable();
        let leveldb_reusable = leveldb_stamp
            .as_ref()
            .is_some_and(LevelDbSignature::is_reusable);
        let calendar = calendar_key();
        let pricing_token = pricing.aggregate_cache_token();
        let now = now.unwrap_or_else(current_unix_secs);
        let mut cached = self.cache.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let mut sqlite_hit = sqlite_reusable
            && calendar.is_some()
            && cached.sqlite_part.is_some()
            && cached.sqlite_stamp == sqlite_stamp
            && cached.sqlite_pricing_token.as_deref() == Some(pricing_token)
            && cached.calendar == calendar;
        let mut entitlement_hit = leveldb_reusable
            && cached.has_cached_entitlement
            && cached.leveldb_stamp == leveldb_stamp
            && promo_still_valid(
                cached
                    .entitlement
                    .as_ref()
                    .and_then(|e| e.weekend_build.as_ref()),
                cached.scanned_at,
                now,
            );

        if sqlite_reusable && leveldb_reusable && (!sqlite_hit || !entitlement_hit) {
            if let Some(record) = self.read_disk_cache().filter(|record| {
                record.sqlite_path == self.sqlite_path
                    && record.leveldb_path == self.leveldb_dir
                    && record.sqlite_stamp == sqlite_stamp
                    && Some(&record.leveldb_stamp) == leveldb_stamp.as_ref()
                    && record.pricing_token == pricing_token
                    && Some(&record.calendar) == calendar.as_ref()
                    && record.sqlite_part.sqlite_error.is_none()
                    && promo_still_valid(
                        record
                            .entitlement
                            .as_ref()
                            .and_then(|e| e.weekend_build.as_ref()),
                        Some(record.scanned_at),
                        now,
                    )
            }) {
                cached.sqlite_part = Some(record.sqlite_part);
                cached.entitlement = record.entitlement;
                cached.scanned_at = Some(record.scanned_at);
                sqlite_hit = true;
                entitlement_hit = true;
            }
        }

        let sqlite_part = if sqlite_hit {
            cached.sqlite_part.take().expect("cache hit")
        } else {
            history::read_sqlite_part(&self.sqlite_path, pricing)
        };
        let (entitlement, entitlement_complete) = if entitlement_hit {
            (cached.entitlement.take(), true)
        } else {
            let (files, inventory_complete) =
                source::load_leveldb_files(&self.leveldb_dir, leveldb_stamp.as_ref());
            let (snapshot, reads_complete) = scan_leveldb_entitlement_tracked(&files, Some(now));
            (snapshot, inventory_complete && reads_complete)
        };
        let scanned_at = if entitlement_hit {
            cached.scanned_at.unwrap_or(now)
        } else {
            now
        };
        after_read();
        // Unstable or partial reads may serve this refresh, but never become future cache hits.
        let sqlite_stable = sqlite_reusable
            && calendar.is_some()
            && calendar_key() == calendar
            && sqlite_part.sqlite_error.is_none()
            && source_signature(&self.sqlite_path) == sqlite_stamp;
        let leveldb_stable = leveldb_reusable
            && entitlement_complete
            && source::leveldb_signature(&self.leveldb_dir) == leveldb_stamp;
        {
            let mut guard = self.cache.lock().unwrap_or_else(|e| e.into_inner());
            #[cfg(test)]
            {
                guard.reads.0 += usize::from(!sqlite_hit);
                guard.reads.1 += usize::from(!entitlement_hit);
            }
            if sqlite_stable {
                guard.sqlite_part = Some(sqlite_part.clone());
                guard.sqlite_stamp = sqlite_stamp.clone();
                guard.sqlite_pricing_token = Some(pricing_token.to_string());
                guard.calendar = calendar.clone();
            } else {
                guard.sqlite_part = None;
            }
            guard.has_cached_entitlement = leveldb_stable;
            if leveldb_stable {
                guard.entitlement = entitlement.clone();
                guard.leveldb_stamp = leveldb_stamp.clone();
                guard.scanned_at = Some(scanned_at);
            }
        }
        if sqlite_stable && leveldb_stable && (!sqlite_hit || !entitlement_hit) {
            self.write_disk_cache(
                &DiskCacheRecord {
                    schema: CACHE_SCHEMA,
                    sqlite_path: self.sqlite_path.clone(),
                    leveldb_path: self.leveldb_dir.clone(),
                    sqlite_stamp,
                    leveldb_stamp: leveldb_stamp.expect("stable inventory"),
                    pricing_token: pricing_token.to_string(),
                    calendar: calendar.expect("stable calendar"),
                    scanned_at,
                    sqlite_part: sqlite_part.clone(),
                    entitlement: entitlement.clone(),
                },
                now,
            );
        }
        if sqlite_part.total_tokens.is_none()
            && sqlite_part.log_scan.is_none()
            && entitlement.is_none()
        {
            if let Some(error) = sqlite_part.sqlite_error {
                return Err(SqliteError::Unreadable(error));
            }
            return Ok(None);
        }
        let public_entitlement = entitlement
            .as_ref()
            .and_then(|e| e.public_entitlement.clone());
        Ok(Some(ZCodeUsageResult {
            total_tokens: sqlite_part.total_tokens,
            plan_name: sqlite_part
                .plan_name
                .or_else(|| entitlement.as_ref().and_then(|e| e.plan_name.clone())),
            log_scan: sqlite_part.log_scan,
            weekend_build: entitlement.and_then(|e| e.weekend_build),
            damaged_rows: sqlite_part.damaged_rows,
            sqlite_read_failure: sqlite_part.sqlite_error,
            entitlement: public_entitlement,
        }))
    }

    fn cache_path(&self) -> PathBuf {
        self.cache_dir_override
            .clone()
            .unwrap_or_else(|| paths::cache_dir("zcode-usage"))
            .join("zcode-usage.json")
    }

    fn read_cache_bytes(&self) -> Option<Vec<u8>> {
        use std::io::Read;
        let mut file = std::fs::File::open(self.cache_path())
            .ok()?
            .take((MAX_CACHE_BYTES + 1) as u64);
        let mut bytes = Vec::new();
        file.read_to_end(&mut bytes).ok()?;
        (bytes.len() <= MAX_CACHE_BYTES).then_some(bytes)
    }

    fn read_disk_cache(&self) -> Option<DiskCacheRecord> {
        let bytes = self.read_cache_bytes()?;
        let record: DiskCacheRecord = serde_json::from_slice(&bytes).ok()?;
        (record.schema == CACHE_SCHEMA).then_some(record)
    }

    fn write_disk_cache(&self, record: &DiskCacheRecord, now: f64) {
        let Ok(bytes) = serde_json::to_vec(record) else {
            return;
        };
        if bytes.len() > MAX_CACHE_BYTES {
            return;
        }
        let deadline = {
            let guard = self.cache.lock().unwrap_or_else(|error| error.into_inner());
            guard
                .last_disk_write
                .map(|last| last + DISK_CACHE_WRITE_INTERVAL_SECONDS)
        };
        if deadline.is_some_and(|deadline| now < deadline) {
            return;
        }
        if paths::write_atomic(&self.cache_path(), &bytes).is_err() {
            crate::qlog!(Warn, "auth.zai", "Couldn't save ZCode usage cache.");
            return;
        }
        let mut guard = self.cache.lock().unwrap_or_else(|error| error.into_inner());
        guard.last_disk_write = Some(now);
        #[cfg(test)]
        {
            guard.disk_writes += 1;
        }
    }
}

fn promo_still_valid(
    allowance: Option<&ZCodeAllowance>,
    scanned_at: Option<f64>,
    now: f64,
) -> bool {
    let Some(allowance) = allowance else {
        return true;
    };
    if allowance.expires_at.is_some_and(|exp| exp <= now) {
        return false;
    }
    let is_active_unused = allowance.effective_at.is_some_and(|e| e <= now)
        && allowance.used == 0.0
        && scanned_at.is_some_and(|s| allowance.effective_at.is_some_and(|e| e > s));
    !is_active_unused
}

fn current_unix_secs() -> f64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}
