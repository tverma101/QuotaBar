//! Read-only TPS snapshots. Each provider keeps its own recorded interval and token totals.

#[path = "generation_speed_transcripts.rs"]
mod transcripts;

#[path = "generation_speed_custom.rs"]
mod custom;

pub(crate) fn custom_usage(params: serde_json::Value) -> Result<serde_json::Value, String> {
    let command = serde_json::from_value(params)
        .map_err(|_| "Invalid custom provider command or receipt fields.")?;
    custom::execute(command)
}

use crate::context::{CancelToken, Cancelled};
use crate::{paths, sqlite};
use rusqlite::params;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

pub(crate) fn clear_cache() {
    transcripts::clear_cache();
    crate::providers::antigravity::timing::clear_cache();
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScanRequest {
    pub zcode_path: String,
    pub home: Option<String>,
    #[serde(default)]
    pub codex_homes: Vec<String>,
    pub window: ScanWindow,
    #[serde(default)]
    pub request_id: Option<u64>,
}

#[derive(Clone, Copy, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScanWindow {
    now_ms: i64,
    today_ms: i64,
    yesterday_ms: i64,
    week_ms: i64,
}

struct Sample {
    finished_ms: i64,
    duration_ms: i64,
    output_tokens: i64,
    model: Option<String>,
}

fn model_name(value: &str) -> Option<String> {
    let name = value.trim();
    (!name.is_empty() && name.len() <= 256 && !name.chars().any(char::is_control))
        .then(|| name.to_owned())
}

impl Sample {
    fn is_valid(&self, since_ms: i64, now_ms: i64) -> bool {
        (since_ms..=now_ms).contains(&self.finished_ms)
            && (200..=300_000).contains(&self.duration_ms)
            && self.output_tokens > 0
    }
}

#[derive(Debug, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Totals {
    tokens: f64,
    seconds: f64,
    samples: usize,
}

impl Totals {
    fn add(&mut self, sample: &Sample) {
        self.tokens += sample.output_tokens as f64;
        self.seconds += sample.duration_ms as f64 / 1000.0;
        self.samples += 1;
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
enum ReadIssue {
    Unavailable,
    Unsupported,
}

#[derive(Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
struct Reading {
    today: Totals,
    yesterday: Totals,
    week: Totals,
    issue: Option<ReadIssue>,
    files: Option<TranscriptFiles>,
    databases: Option<DatabaseFiles>,
    models: ModelPeriods,
}

#[derive(Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
struct TranscriptFiles {
    eligible: usize,
    parsed: usize,
    cache_hits: usize,
    unreadable: usize,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct DatabaseFiles {
    parsed: usize,
    cache_hits: usize,
}

#[derive(Debug, Default, Serialize)]
struct ModelPeriods {
    today: BTreeMap<String, Totals>,
    yesterday: BTreeMap<String, Totals>,
    week: BTreeMap<String, Totals>,
}

impl Reading {
    fn add(&mut self, sample: &Sample, window: ScanWindow) {
        if !sample.is_valid(window.week_ms, window.now_ms) {
            return;
        }
        // Empty is a wire key for unattributed timing. Validated model names are always non-empty.
        let model = sample.model.as_deref().unwrap_or_default();
        self.week.add(sample);
        self.models
            .week
            .entry(model.to_owned())
            .or_default()
            .add(sample);
        if sample.finished_ms >= window.today_ms {
            self.today.add(sample);
            self.models
                .today
                .entry(model.to_owned())
                .or_default()
                .add(sample);
        } else if sample.finished_ms >= window.yesterday_ms {
            self.yesterday.add(sample);
            self.models
                .yesterday
                .entry(model.to_owned())
                .or_default()
                .add(sample);
        }
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GenerationSpeedReport {
    claude: Reading,
    codex: Reading,
    antigravity: Reading,
    zcode: Reading,
    custom_providers: Vec<custom::ProviderReading>,
    custom_unavailable: bool,
}

pub fn scan_report(
    request: &ScanRequest,
    cancel: &CancelToken,
) -> Result<GenerationSpeedReport, Cancelled> {
    let window = request.window;
    let home = request
        .home
        .as_deref()
        .map(PathBuf::from)
        .unwrap_or_else(paths::home);
    let environment = |name: &str| {
        request
            .home
            .is_none()
            .then(|| crate::host::env_var(name))
            .flatten()
    };

    let claude_roots = configured_roots(environment("CLAUDE_CONFIG_DIR"));
    let claude_roots = if claude_roots.is_empty() {
        vec![
            environment("XDG_CONFIG_HOME")
                .filter(|value| !value.trim().is_empty())
                .map(|value| paths::expand_home(&value))
                .unwrap_or_else(|| home.join(".config"))
                .join("claude/projects"),
            home.join(".claude/projects"),
        ]
    } else {
        claude_roots
            .into_iter()
            .map(|root| {
                if root.ends_with("projects") {
                    root
                } else {
                    root.join("projects")
                }
            })
            .collect()
    };
    let claude = transcripts::scan(&claude_roots, transcripts::Source::Claude, window, cancel)?;

    let mut codex_homes = configured_roots(environment("CODEX_HOME"));
    codex_homes.push(home.join(".codex"));
    codex_homes.extend(
        request
            .codex_homes
            .iter()
            .map(|path| paths::expand_home(path)),
    );
    let codex_roots = codex_homes
        .iter()
        .flat_map(|root| [root.join("sessions"), root.join("archived_sessions")])
        .collect::<Vec<_>>();
    let codex = transcripts::scan(&codex_roots, transcripts::Source::Codex, window, cancel)?;

    let responses = crate::providers::antigravity::timing::scan_responses(
        &home,
        window.week_ms,
        window.now_ms,
        cancel,
    )?;
    let mut antigravity = Reading {
        issue: responses
            .has_read_failures
            .then_some(ReadIssue::Unavailable),
        databases: Some(DatabaseFiles {
            parsed: responses.databases_parsed,
            cache_hits: responses.database_cache_hits,
        }),
        ..Default::default()
    };
    for row in responses.responses {
        antigravity.add(
            &Sample {
                finished_ms: row.end_ms,
                duration_ms: row.end_ms.saturating_sub(row.start_ms),
                output_tokens: row.output_tokens,
                model: row.model.as_deref().and_then(model_name),
            },
            window,
        );
    }
    let zcode = scan_zcode(Path::new(&request.zcode_path), window, cancel)?;
    let (custom_providers, custom_unavailable) =
        match custom::scan(&custom::location(&home), window, cancel)? {
            Ok(providers) => (providers, false),
            Err(error) => {
                crate::qlog!(Error, "tps", "{error}");
                (Vec::new(), true)
            }
        };

    cancel.check()?;
    Ok(GenerationSpeedReport {
        claude,
        codex,
        antigravity,
        zcode,
        custom_providers,
        custom_unavailable,
    })
}

fn configured_roots(raw: Option<String>) -> Vec<PathBuf> {
    raw.iter()
        .flat_map(|value| value.split(','))
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(paths::expand_home)
        .collect()
}

fn scan_zcode(path: &Path, window: ScanWindow, cancel: &CancelToken) -> Result<Reading, Cancelled> {
    let mut reading = Reading::default();
    let connection = match sqlite::open_read_only(path) {
        Ok(Some(connection)) => connection,
        Ok(None) => return Ok(reading),
        Err(_) => {
            reading.issue = Some(ReadIssue::Unavailable);
            return Ok(reading);
        }
    };
    let has_model = connection
        .query_row(
            "SELECT count(*) FROM pragma_table_info('model_usage') WHERE name = 'model_id'",
            [],
            |row| row.get::<_, i64>(0),
        )
        .is_ok_and(|count| count > 0);
    let model_column = if has_model {
        "CASE WHEN typeof(model_id) = 'text' THEN model_id END"
    } else {
        "NULL"
    };
    let sql = format!(
        "SELECT completed_at, first_token_at, output_tokens, {model_column} FROM model_usage \
               WHERE status = 'completed' AND typeof(completed_at) = 'integer' \
                 AND completed_at BETWEEN ?1 AND ?2 \
                 AND typeof(first_token_at) = 'integer' AND first_token_at > 0 \
                 AND completed_at - first_token_at BETWEEN 200 AND 300000 \
                 AND typeof(output_tokens) = 'integer' AND output_tokens > 0"
    );
    let result = (|| -> rusqlite::Result<()> {
        let mut statement = connection.prepare(&sql)?;
        let mut rows = statement.query(params![window.week_ms, window.now_ms])?;
        while !cancel.is_cancelled() {
            let Some(row) = rows.next()? else { break };
            let finished_ms: i64 = row.get(0)?;
            let first_ms: i64 = row.get(1)?;
            reading.add(
                &Sample {
                    finished_ms,
                    duration_ms: finished_ms - first_ms,
                    output_tokens: row.get(2)?,
                    model: row
                        .get::<_, Option<String>>(3)?
                        .as_deref()
                        .and_then(model_name),
                },
                window,
            );
        }
        Ok(())
    })();
    cancel.check()?;
    if let Err(error) = result {
        reading.issue = Some(if error.to_string().contains("no such column") {
            ReadIssue::Unsupported
        } else {
            ReadIssue::Unavailable
        });
    }
    Ok(reading)
}

#[cfg(test)]
#[path = "generation_speed_tests.rs"]
mod tests;
