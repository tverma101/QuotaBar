//! The same export may be filed under several provider instances and cache versions.
//! Keep the most complete copy of each receipt without summing those aliases.

use super::{usage_row, CursorUsageCSVRow, ModelPricing, T3_USAGE_CACHE};
use crate::context::{CancelToken, Cancelled};
use crate::host::plugin_tag;
use crate::pricing::TokenBreakdown;
use crate::qlog;
use serde::Deserialize;
use std::collections::{HashMap, HashSet};
use std::io::Read;
use std::path::Path;

pub(super) const EXPORTS: [(&str, u32); 2] = [
    (T3_USAGE_CACHE, 2),
    (".t3/userdata/usage-cursor-account-cache-v1.json", 1),
];

const MAX_CACHE_BYTES: u64 = 256 * 1024 * 1024;

#[derive(Deserialize)]
struct Cache {
    version: u32,
    strings: Vec<String>,
    accounts: HashMap<String, Account>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Account {
    #[serde(default)]
    since_ms: f64,
    until_ms: f64,
    records: Vec<Record>,
}

// Timestamp, model and session dictionary indices, uncached input, cache read, cache write,
// output, reported cost, and a receipt ID which can include the provider instance.
type Record = (f64, usize, usize, i64, i64, i64, i64, Option<f64>, String);

fn read_cache(path: &Path, version: u32) -> Result<Option<Cache>, String> {
    let file = match std::fs::File::open(path) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.to_string()),
    };
    let mut bytes = Vec::new();
    file.take(MAX_CACHE_BYTES + 1)
        .read_to_end(&mut bytes)
        .map_err(|error| error.to_string())?;
    if bytes.len() as u64 > MAX_CACHE_BYTES {
        return Err("file is too large".into());
    }
    let cache: Cache = serde_json::from_slice(&bytes).map_err(|error| error.to_string())?;
    if cache.version != version {
        return Err(format!("unsupported version {}", cache.version));
    }
    Ok(Some(cache))
}

#[derive(Default)]
pub(super) struct Coverage(HashMap<String, Vec<(f64, f64)>>);

impl Coverage {
    pub(super) fn contains(&self, session: &str, finished: f64) -> bool {
        self.0.get(session).is_some_and(|windows| {
            windows
                .iter()
                .any(|&(start, end)| (start..=end).contains(&finished))
        })
    }
}

#[derive(Clone, Copy, Hash, Eq, PartialEq)]
struct Receipt<'a> {
    at_ms: u64,
    model: &'a str,
    // A missing session cannot establish that two different IDs describe one request.
    session: Option<&'a str>,
    id_if_anonymous: Option<&'a str>,
    counts: [i64; 4],
}

pub(super) fn append(
    home: &Path,
    window: std::ops::RangeInclusive<f64>,
    pricing: &ModelPricing,
    cancel: &CancelToken,
    rows: &mut Vec<CursorUsageCSVRow>,
) -> Result<Coverage, Cancelled> {
    let mut exports = Vec::new();
    for (filename, version) in EXPORTS {
        cancel.check()?;
        match read_cache(&home.join(filename), version) {
            Ok(Some(cache)) => exports.push(cache),
            Ok(None) => {}
            Err(error) => qlog!(
                Warn,
                plugin_tag("cursor"),
                "could not read T3 Code's v{version} Grok Build usage: {error}"
            ),
        }
    }
    let mut coverage = Coverage::default();
    let mut copies = HashMap::new();
    for cache in &exports {
        for account in cache.accounts.values() {
            let mut seen_ids = HashSet::new();
            let mut seen_sessions = HashSet::new();
            let mut occurrences = HashMap::new();
            for (at_ms, model, session, input, read, write, output, _, id) in &account.records {
                cancel.check()?;
                let date = at_ms / 1000.0;
                let Some(model) = cache
                    .strings
                    .get(*model)
                    .map(|s| s.trim())
                    .filter(|m| !m.is_empty())
                else {
                    continue;
                };
                let counts = [*input, *read, *write, *output];
                if !window.contains(&date)
                    || counts.iter().any(|n| *n < 0)
                    || counts
                        .iter()
                        .try_fold(0_i64, |a, n| a.checked_add(*n))
                        .is_none_or(|n| n == 0)
                    || (!id.is_empty() && !seen_ids.insert(id.as_str()))
                {
                    continue;
                }
                let session = cache
                    .strings
                    .get(*session)
                    .map(|s| s.trim())
                    .filter(|s| !s.is_empty());
                if let Some(session) = session {
                    if seen_sessions.insert(session) {
                        coverage
                            .0
                            .entry(session.to_owned())
                            .or_default()
                            .push((account.since_ms / 1000.0, account.until_ms / 1000.0));
                    }
                }
                let receipt = Receipt {
                    at_ms: at_ms.to_bits(),
                    model,
                    session,
                    id_if_anonymous: session.is_none().then_some(id.as_str()),
                    counts,
                };
                // Preserve distinct requests with identical payloads inside one export. Across
                // aliases take the highest observed multiplicity, independent of account order.
                let n = occurrences.entry(receipt).or_insert(0_usize);
                *n += 1;
                let max = copies.entry(receipt).or_insert(0_usize);
                if *n <= *max {
                    continue;
                }
                *max = *n;
                let tokens = TokenBreakdown {
                    input: *input,
                    cache_read: *read,
                    cache_write_5m: *write,
                    output: *output,
                    ..TokenBreakdown::default()
                };
                rows.extend(usage_row(date, model, tokens, pricing));
            }
        }
    }
    Ok(coverage)
}
