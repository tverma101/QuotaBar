//! Account exports cover a rolling month. On this computer the other account and
//! older receipts can still be present, even when the current export succeeds.

use super::{exports, sdk_stores, usage_rows};
use crate::accounting::{DayZone, UsageHistoryWindow};
use crate::context::{Cancelled, RefreshContext};
use crate::host::plugin_tag;
use crate::model::ProviderUsageHistory;
use crate::pricing::ModelPricing;
use crate::providers::cursor::{append_spend_lines, window_start, SPEND_CACHE_TTL_SECS};
use crate::qlog;
use crate::scan::{fingerprint_discovered, DiscoveredFile, Revision, ScanStore};
use chrono::Local;
use std::path::Path;

const CACHE_KEY: &str = "cursor.local-history.v1";

// Scan workers are short lived. Cache only the aggregated days, without receipt IDs, paths,
// account keys or raw sessions. Include active WAL files so live SDK writes are observed.
fn fingerprint(home: &Path, start: f64, pricing: &ModelPricing) -> Option<[u8; 16]> {
    let mut files = Vec::new();
    let exports = exports::EXPORTS.iter().map(|(name, _)| home.join(name));
    let databases = sdk_stores(home).into_iter().flat_map(|db| {
        [
            db.with_extension("db-wal"),
            db.with_extension("db-journal"),
            db,
        ]
    });
    for path in exports.chain(databases) {
        match Revision::read(&path) {
            Ok(revision) => files.push(DiscoveredFile { path, revision }),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => return None,
        }
    }
    if files.is_empty() {
        return None;
    }
    Some(fingerprint_discovered(
        &files,
        &[&start.to_string(), pricing.aggregate_cache_token()],
    ))
}

pub(crate) fn history(
    home: &Path,
    pricing: &ModelPricing,
    ctx: &RefreshContext,
) -> Result<Option<ProviderUsageHistory>, Cancelled> {
    ctx.cancel.check()?;
    let days = UsageHistoryWindow::lifetime_days(ctx.now, DayZone::Local);
    let Some(start) = window_start(ctx.now, &Local, days - 1) else {
        return Ok(None);
    };
    let stamp = fingerprint(home, start, pricing);
    if !ctx.is_manual {
        if let Some(data) = stamp.and_then(|key| ScanStore::shared().load_result(CACHE_KEY, &key)) {
            match serde_json::from_slice::<(f64, ProviderUsageHistory)>(&data) {
                Ok((at, history)) if (0.0..SPEND_CACHE_TTL_SECS).contains(&(ctx.now - at)) => {
                    ctx.cancel.check()?;
                    return Ok(Some(history));
                }
                Ok(_) => {}
                Err(error) => qlog!(
                    Warn,
                    plugin_tag("cursor"),
                    "invalid saved local usage: {error}"
                ),
            }
        }
    }
    let rows = usage_rows(home, start, ctx.now, pricing, &ctx.cancel)?;
    ctx.cancel.check()?;
    if rows.is_empty() {
        return Ok(None);
    }
    let history = append_spend_lines(&rows, ctx.now, pricing, &mut Vec::new());
    ctx.cancel.check()?;
    if let Some(key) = stamp.filter(|_| stamp == fingerprint(home, start, pricing)) {
        match serde_json::to_vec(&(ctx.now, &history)) {
            Ok(bytes) => ScanStore::shared().store_result(CACHE_KEY, &key, &bytes),
            Err(error) => qlog!(
                Warn,
                plugin_tag("cursor"),
                "could not cache local usage: {error}"
            ),
        }
    }
    Ok(Some(history))
}
