//! Generation Speed scanning and report aggregation.
//!
//! This is cross-provider local history, not a provider refresh: ZCode's SQLite timing rows and
//! Antigravity planner responses are folded into the same windowed report the dashboard renders.
//! The host supplies local-calendar day ranges and window starts, so Rust performs every scan and
//! numeric aggregation while Foundation remains the authority for the user's calendar and DST.

use crate::context::{CancelToken, Cancelled};
use crate::sqlite;
use rusqlite::params;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;

pub const ZCODE: &str = "ZCode";
pub const ANTIGRAVITY: &str = "Antigravity";
pub const UNATTRIBUTED: &str = "Unattributed";

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalDayRange {
    pub key: String,
    pub start_ms: i64,
    pub end_ms: i64,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowRange {
    pub id: String,
    pub start_ms: i64,
    #[serde(default)]
    pub end_ms: Option<i64>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CalendarInput {
    pub days: Vec<LocalDayRange>,
    pub windows: Vec<WindowRange>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SpeedSample {
    pub finished_ms: i64,
    pub seconds: f64,
    pub output_tokens: i64,
    #[serde(default)]
    pub model: Option<String>,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize)]
pub struct Totals {
    pub tokens: f64,
    pub seconds: f64,
    pub samples: i64,
}

impl Totals {
    fn add_sample(&mut self, sample: &SpeedSample) {
        self.tokens += sample.output_tokens as f64;
        self.seconds += sample.seconds;
        self.samples += 1;
    }

    fn add_totals(&mut self, other: &Totals) {
        self.tokens += other.tokens;
        self.seconds += other.seconds;
        self.samples += other.samples;
    }
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct ModelRow {
    pub id: String,
    pub totals: Totals,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct SourceRow {
    pub id: String,
    pub totals: Totals,
    pub models: Vec<ModelRow>,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GenerationSpeedReport {
    pub rows_by_window: BTreeMap<String, Vec<SourceRow>>,
    pub unavailable: Vec<String>,
    pub unsupported: Vec<String>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScanRequest {
    pub zcode_path: String,
    #[serde(default)]
    pub antigravity_home: Option<String>,
    pub now_ms: i64,
    pub calendar: CalendarInput,
}

/// Aggregate already-loaded rows for both sources. Kept separate from disk scanning so the exact
/// report semantics are directly testable through the engine boundary.
pub fn aggregate_report(
    zcode_samples: &[SpeedSample],
    antigravity_samples: &[SpeedSample],
    calendar: &CalendarInput,
    now_ms: i64,
    unavailable: &[String],
    unsupported: &[String],
) -> Result<GenerationSpeedReport, String> {
    let days = normalized_days(calendar)?;
    if calendar.windows.is_empty() {
        return Err("calendar windows are empty".into());
    }
    let zcode = bucket_samples(zcode_samples, &days, now_ms);
    let antigravity = bucket_samples(antigravity_samples, &days, now_ms);
    let mut rows_by_window = BTreeMap::new();
    for window in &calendar.windows {
        let rows = [
            source_row(ZCODE, &zcode, &days, window),
            source_row(ANTIGRAVITY, &antigravity, &days, window),
        ]
        .into_iter()
        .flatten()
        .collect::<Vec<_>>();
        rows_by_window.insert(window.id.clone(), rows);
    }
    let dedup = |values: &[String]| {
        values
            .iter()
            .cloned()
            .collect::<BTreeSet<_>>()
            .into_iter()
            .collect()
    };
    Ok(GenerationSpeedReport {
        rows_by_window,
        unavailable: dedup(unavailable),
        unsupported: dedup(unsupported),
    })
}

/// Run both local scans and aggregate their rows. Missing ZCode databases are an empty source,
/// while schema/query failures are disclosed exactly as the Swift scanner disclosed them.
pub fn scan_report(
    request: &ScanRequest,
    cancel: &CancelToken,
) -> Result<GenerationSpeedReport, Cancelled> {
    let days = match normalized_days(&request.calendar) {
        Ok(days) => days,
        Err(_) => return Ok(GenerationSpeedReport::default()),
    };
    let since_ms = days
        .first()
        .map(|day| day.start_ms)
        .unwrap_or(request.now_ms);
    cancel.check()?;
    let zcode = scan_zcode(
        &PathBuf::from(&request.zcode_path),
        since_ms,
        request.now_ms,
        cancel,
    )?;
    cancel.check()?;
    let home = request
        .antigravity_home
        .as_deref()
        .map(PathBuf::from)
        .unwrap_or_else(crate::paths::home);
    let antigravity = crate::providers::antigravity::timing::scan_responses(
        &home,
        since_ms,
        request.now_ms,
        cancel,
    )?;
    cancel.check()?;

    let mut unavailable = Vec::new();
    let mut unsupported = Vec::new();
    let zcode_samples = match zcode {
        ZcodeScan::Samples(samples) => samples,
        ZcodeScan::Unsupported => {
            unsupported.push(ZCODE.to_string());
            Vec::new()
        }
        ZcodeScan::Unavailable => {
            unavailable.push(ZCODE.to_string());
            Vec::new()
        }
    };
    if antigravity.has_read_failures {
        unavailable.push(ANTIGRAVITY.to_string());
    }
    let antigravity_samples = antigravity
        .responses
        .iter()
        .filter_map(|row| {
            let start = row.start_ms?;
            (row.end_ms >= start).then(|| SpeedSample {
                finished_ms: row.end_ms,
                seconds: (row.end_ms - start) as f64 / 1000.0,
                output_tokens: row.output_tokens,
                model: row.model.clone(),
            })
        })
        .collect::<Vec<_>>();
    Ok(aggregate_report(
        &zcode_samples,
        &antigravity_samples,
        &request.calendar,
        request.now_ms,
        &unavailable,
        &unsupported,
    )
    .unwrap_or_default())
}

fn normalized_days(calendar: &CalendarInput) -> Result<Vec<LocalDayRange>, String> {
    if calendar.days.is_empty() {
        return Err("calendar days are empty".into());
    }
    let mut days = calendar.days.clone();
    days.sort_by(|left, right| {
        left.start_ms
            .cmp(&right.start_ms)
            .then_with(|| left.key.cmp(&right.key))
    });
    if days.iter().any(|day| day.end_ms <= day.start_ms) {
        return Err("calendar day ranges must be non-empty".into());
    }
    Ok(days)
}

fn bucket_samples(
    samples: &[SpeedSample],
    days: &[LocalDayRange],
    now_ms: i64,
) -> BTreeMap<usize, BTreeMap<String, Totals>> {
    let mut buckets: BTreeMap<usize, BTreeMap<String, Totals>> = BTreeMap::new();
    let Some(first_start) = days.first().map(|day| day.start_ms) else {
        return buckets;
    };
    for sample in samples {
        if !(0.2..=300.0).contains(&sample.seconds)
            || sample.output_tokens <= 0
            || sample.finished_ms < first_start
            || sample.finished_ms > now_ms
        {
            continue;
        }
        let Some(day_index) = days
            .iter()
            .position(|day| sample.finished_ms >= day.start_ms && sample.finished_ms < day.end_ms)
        else {
            continue;
        };
        let model = sample
            .model
            .as_deref()
            .map(str::trim)
            .filter(|model| !model.is_empty())
            .unwrap_or(UNATTRIBUTED)
            .to_string();
        buckets
            .entry(day_index)
            .or_default()
            .entry(model)
            .or_default()
            .add_sample(sample);
    }
    buckets
}

fn source_row(
    source: &str,
    buckets: &BTreeMap<usize, BTreeMap<String, Totals>>,
    days: &[LocalDayRange],
    window: &WindowRange,
) -> Option<SourceRow> {
    let mut models: BTreeMap<String, Totals> = BTreeMap::new();
    for (index, day) in days.iter().enumerate() {
        if day.start_ms < window.start_ms || window.end_ms.is_some_and(|end| day.start_ms >= end) {
            continue;
        }
        let Some(day_models) = buckets.get(&index) else {
            continue;
        };
        for (model, totals) in day_models {
            models.entry(model.clone()).or_default().add_totals(totals);
        }
    }
    if models.is_empty() {
        return None;
    }
    let mut models = models
        .into_iter()
        .map(|(id, totals)| ModelRow { id, totals })
        .collect::<Vec<_>>();
    models.sort_by(|left, right| {
        right
            .totals
            .samples
            .cmp(&left.totals.samples)
            .then_with(|| left.id.cmp(&right.id))
    });
    let mut total = Totals::default();
    for model in &models {
        total.add_totals(&model.totals);
    }
    Some(SourceRow {
        id: source.to_string(),
        totals: total,
        models,
    })
}

enum ZcodeScan {
    Samples(Vec<SpeedSample>),
    Unsupported,
    Unavailable,
}

fn scan_zcode(
    path: &std::path::Path,
    since_ms: i64,
    now_ms: i64,
    cancel: &CancelToken,
) -> Result<ZcodeScan, Cancelled> {
    let connection = match sqlite::open_read_only(path) {
        Ok(Some(connection)) => connection,
        Ok(None) => return Ok(ZcodeScan::Samples(Vec::new())),
        Err(_) => return Ok(ZcodeScan::Unavailable),
    };
    let sql = "SELECT completed_at, first_token_at, output_tokens, \
               CASE WHEN typeof(model_id) = 'text' THEN model_id END \
               FROM model_usage \
               WHERE status = 'completed' AND typeof(completed_at) = 'integer' \
                 AND completed_at BETWEEN ?1 AND ?2 \
                 AND typeof(first_token_at) = 'integer' AND first_token_at > 0 \
                 AND completed_at - first_token_at BETWEEN 200 AND 300000 \
                 AND typeof(output_tokens) = 'integer' AND output_tokens > 0";
    let mut statement = match connection.prepare(sql) {
        Ok(statement) => statement,
        Err(error) => return Ok(zcode_error(&error.to_string())),
    };
    let mut rows = match statement.query(params![since_ms, now_ms]) {
        Ok(rows) => rows,
        Err(error) => return Ok(zcode_error(&error.to_string())),
    };
    let mut samples = Vec::new();
    loop {
        if cancel.is_cancelled() {
            return Err(Cancelled);
        }
        let row = match rows.next() {
            Ok(Some(row)) => row,
            Ok(None) => break,
            Err(error) => return Ok(zcode_error(&error.to_string())),
        };
        let (Ok(finished), Ok(first), Ok(output)) = (
            row.get::<_, i64>(0),
            row.get::<_, i64>(1),
            row.get::<_, i64>(2),
        ) else {
            continue;
        };
        let model = row.get::<_, Option<String>>(3).ok().flatten();
        samples.push(SpeedSample {
            finished_ms: finished,
            seconds: (finished - first) as f64 / 1000.0,
            output_tokens: output,
            model,
        });
    }
    Ok(ZcodeScan::Samples(samples))
}

fn zcode_error(message: &str) -> ZcodeScan {
    if message.contains("no such column") {
        ZcodeScan::Unsupported
    } else {
        ZcodeScan::Unavailable
    }
}

#[cfg(test)]
#[path = "generation_speed_tests.rs"]
mod tests;
