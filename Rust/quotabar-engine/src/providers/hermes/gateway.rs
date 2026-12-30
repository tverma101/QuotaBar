use crate::model::ModelUsageEntry;
use crate::pricing::TokenBreakdown;
use std::fmt;
use std::path::Path;
use std::time::Duration;

#[derive(Debug, PartialEq)]
pub enum GatewayError {
    Cancelled,
    Unreadable,
}

impl fmt::Display for GatewayError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            GatewayError::Cancelled => "Hermes gateway scan cancelled.",
            GatewayError::Unreadable => "Hermes gateway history could not be read.",
        })
    }
}

impl std::error::Error for GatewayError {}

pub struct GatewayUsage {
    pub timestamp: f64,
    pub model: String,
    pub go: bool,
    pub tokens: TokenBreakdown,
    pub recorded_cost: Option<f64>,
    pub in_progress: bool,
}

/// Visits normalized OpenCode-billed Hermes sessions; discard the caller's fold on error.
pub fn visit_gateway_usage(
    path: &Path,
    since: f64,
    latest: f64,
    timeout: Duration,
    mut is_cancelled: impl FnMut() -> bool,
    mut visit: impl FnMut(GatewayUsage),
) -> Result<(), GatewayError> {
    if !since.is_finite() || !latest.is_finite() || since > latest {
        return Err(GatewayError::Unreadable);
    }
    if is_cancelled() {
        return Err(GatewayError::Cancelled);
    }
    let sql = format!(
        "SELECT started_at, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens, estimated_cost_usd, model, billing_provider, billing_base_url, ended_at FROM sessions WHERE started_at >= {since} AND (COALESCE(LOWER(TRIM(billing_provider)), '') LIKE 'opencode%' OR COALESCE(LOWER(billing_base_url), '') LIKE '%opencode%')"
    );
    let mut cancelled = false;
    let result = crate::sqlite::for_each_row_within(path, &sql, true, timeout, |row| {
        if is_cancelled() {
            cancelled = true;
            return Err("cancelled".into());
        }
        let timestamp = row
            .get::<_, Option<f64>>(0)
            .map_err(|_| "timestamp".to_string())?
            .unwrap_or(0.0);
        if !timestamp.is_finite() || timestamp <= 0.0 {
            return Err("timestamp".into());
        }
        if timestamp > latest {
            return Ok(());
        }
        let count = |index: usize| -> Result<i64, String> {
            let value = row
                .get::<_, Option<f64>>(index)
                .map_err(|_| "token count".to_string())?
                .unwrap_or(0.0);
            if !value.is_finite() || value < 0.0 || value.fract() != 0.0 || value > 1e15 {
                return Err("token count".into());
            }
            Ok(value as i64)
        };
        let input = count(1)?;
        // Output already includes reasoning (column 5), which is only validated here.
        let output = count(2)?;
        count(5)?;
        let cache_read = count(3)?;
        let cache_write_5m = count(4)?;
        let cost = row
            .get::<_, Option<f64>>(6)
            .map_err(|_| "recorded cost".to_string())?;
        let recorded_cost = match cost {
            None | Some(0.0) => None,
            Some(value) if value.is_finite() && value > 0.0 && value <= 1e12 => Some(value),
            _ => return Err("recorded cost".into()),
        };
        if input + output + cache_read + cache_write_5m == 0 && recorded_cost.is_none() {
            return Ok(());
        }
        let model = row
            .get::<_, Option<String>>(7)
            .map_err(|_| "model".to_string())?
            .map(|model| model.trim().to_string())
            .filter(|model| !model.is_empty())
            .unwrap_or_else(|| ModelUsageEntry::UNATTRIBUTED.to_string());
        let provider = row
            .get::<_, Option<String>>(8)
            .map_err(|_| "provider".to_string())?;
        let base_url = row
            .get::<_, Option<String>>(9)
            .map_err(|_| "base url".to_string())?;
        let ended_at = row
            .get::<_, Option<f64>>(10)
            .map_err(|_| "ended".to_string())?;
        let usage = GatewayUsage {
            timestamp,
            model,
            go: uses_go(provider.as_deref(), base_url.as_deref()),
            tokens: TokenBreakdown {
                input,
                output,
                cache_read,
                cache_write_5m,
                cache_write_1h: 0,
                is_fast: false,
            },
            recorded_cost,
            in_progress: ended_at.unwrap_or(0.0) <= 0.0,
        };
        if is_cancelled() {
            cancelled = true;
            return Err("cancelled".into());
        }
        visit(usage);
        Ok(())
    });
    if cancelled || is_cancelled() {
        return Err(GatewayError::Cancelled);
    }
    result.map_err(|_| GatewayError::Unreadable)
}

fn uses_go(provider: Option<&str>, url: Option<&str>) -> bool {
    match provider
        .map(str::trim)
        .map(str::to_ascii_lowercase)
        .as_deref()
    {
        Some("opencode-go") => true,
        Some("opencode") => false,
        _ => {
            let Some(url) = url.map(str::trim).filter(|url| !url.is_empty()) else {
                return false;
            };
            let url = if url.contains("://") {
                url.to_string()
            } else {
                format!("https://{url}")
            };
            reqwest::Url::parse(&url).is_ok_and(|url| {
                url.host_str() == Some("opencode.ai")
                    && url
                        .path()
                        .trim_matches('/')
                        .eq_ignore_ascii_case("zen/go/v1")
            })
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;
    use std::path::PathBuf;

    fn fixture(dir: &std::path::Path, name: &str, sql_rows: &str) -> PathBuf {
        let path = dir.join(format!("{name}.db"));
        crate::sqlite::execute(
            &path,
            "CREATE TABLE sessions (started_at REAL, input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER, cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL, model TEXT, billing_provider TEXT, billing_base_url TEXT, ended_at REAL);",
        )
        .unwrap();
        if !sql_rows.is_empty() {
            crate::sqlite::execute(&path, sql_rows).unwrap();
        }
        path
    }

    fn insert(
        started: f64,
        input: f64,
        output: f64,
        reasoning: f64,
        cost: &str,
        provider: &str,
        url: &str,
        ended: &str,
    ) -> String {
        format!(
            "INSERT INTO sessions VALUES ({started}, {input}, {output}, 0, 0, {reasoning}, {cost}, 'synthetic-model', {provider}, {url}, {ended});"
        )
    }

    #[test]
    fn normalizes_classification_reasoning_cost_and_window() {
        let temp = tempfile::tempdir().unwrap();
        let rows = [
            insert(
                100.0,
                0.0,
                37.0,
                30.0,
                "0.25",
                "NULL",
                "'https://opencode.ai/zen/v1'",
                "NULL",
            ),
            insert(
                101.0,
                2.0,
                3.0,
                4.0,
                "0",
                "'  opencode-go  '",
                "NULL",
                "110.0",
            ),
            insert(
                102.0,
                1.0,
                0.0,
                0.0,
                "NULL",
                "'opencode'",
                "'https://opencode.ai/zen/go/v1'",
                "NULL",
            ),
            insert(
                103.0,
                1.0,
                0.0,
                0.0,
                "NULL",
                "NULL",
                "'https://opencode.ai/zen/go/v1'",
                "NULL",
            ),
            insert(
                104.0,
                1.0,
                0.0,
                0.0,
                "NULL",
                "NULL",
                "'https://example.net/opencode/zen/go/v1'",
                "NULL",
            ),
            insert(105.0, 1.0, 0.0, 0.0, "NULL", "'other'", "NULL", "NULL"),
            insert(500.0, 1.0, 0.0, 0.0, "NULL", "'opencode'", "NULL", "NULL"),
        ]
        .join("\n");
        let path = fixture(temp.path(), "rows", &rows);
        let mut rows = Vec::new();
        visit_gateway_usage(
            &path,
            0.0,
            200.0,
            Duration::from_secs(5),
            || false,
            |row| rows.push(row),
        )
        .unwrap();
        rows.sort_by(|a, b| a.timestamp.total_cmp(&b.timestamp));
        assert_eq!(rows.len(), 5);
        assert!(!rows[0].go);
        assert_eq!(rows[0].tokens.output, 37);
        assert_eq!(rows[0].recorded_cost, Some(0.25));
        assert!(rows[0].in_progress);
        assert!(rows[1].go);
        assert_eq!(rows[1].tokens.output, 3);
        assert!(!rows[1].in_progress);
        assert!(!rows[2].go);
        assert!(rows[3].go);
        assert!(!rows[4].go);
    }

    #[test]
    fn rejects_invalid_counts_and_cancellation_without_publishing() {
        let temp = tempfile::tempdir().unwrap();
        let path = fixture(
            temp.path(),
            "negative",
            &insert(100.0, -1.0, 0.0, 0.0, "NULL", "'opencode'", "NULL", "NULL"),
        );
        let mut visited = false;
        assert_eq!(
            visit_gateway_usage(
                &path,
                0.0,
                200.0,
                Duration::from_secs(5),
                || false,
                |_| visited = true
            ),
            Err(GatewayError::Unreadable)
        );
        assert!(!visited);

        let path = fixture(
            temp.path(),
            "cancel",
            &[
                insert(100.0, 1.0, 0.0, 0.0, "NULL", "'opencode'", "NULL", "NULL"),
                insert(101.0, 1.0, 0.0, 0.0, "NULL", "'opencode'", "NULL", "NULL"),
            ]
            .join("\n"),
        );
        let mut immediate_visits = 0;
        assert_eq!(
            visit_gateway_usage(
                &path,
                0.0,
                200.0,
                Duration::from_secs(5),
                || true,
                |_| immediate_visits += 1
            ),
            Err(GatewayError::Cancelled)
        );
        assert_eq!(immediate_visits, 0);
        let calls = Cell::new(0);
        let mut visited = 0;
        assert_eq!(
            visit_gateway_usage(
                &path,
                0.0,
                200.0,
                Duration::from_secs(5),
                || {
                    calls.set(calls.get() + 1);
                    calls.get() > 2
                },
                |_| visited += 1
            ),
            Err(GatewayError::Cancelled)
        );
        assert!(visited <= 1);
    }
}
