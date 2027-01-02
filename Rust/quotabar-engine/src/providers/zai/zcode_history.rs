//! ZCode history queries, separate from cache admission and entitlement sources.

use super::{SqlitePart, UNREADABLE_HISTORY_WARNING};
use crate::accounting::{DailyUsageAccumulator, LogUsageScan, RowOptions};
use crate::pricing::{ModelPricing, TokenBreakdown};
use crate::sqlite::{query_value, SqliteError};
use serde_json::Value;
use std::path::Path;

const VALID_COUNTS: &str = "typeof(input_tokens) = 'integer' AND typeof(output_tokens) = 'integer' AND input_tokens >= 0 AND output_tokens >= 0";
/// Numeric epoch-ms timestamps SQLite `date()` can represent (through 9999-12-31T23:59:59Z).
const VALID_START: &str = "typeof(started_at) IN ('integer','real') AND started_at >= 0 AND started_at <= 253402300799999";

pub(super) fn read_sqlite_part(path: &Path, pricing: &ModelPricing) -> SqlitePart {
    let mut part = SqlitePart {
        total_tokens: None,
        plan_name: None,
        log_scan: None,
        damaged_rows: 0,
        sqlite_error: None,
    };

    {
        let columns = query_value(
            path,
            "SELECT group_concat(name) FROM pragma_table_info('model_usage')",
        )
        .ok()
        .flatten()
        .unwrap_or_default();
        let has_column = |name: &str| columns.split(',').any(|column| column == name);
        let plan_expr = if has_column("provider_id") {
            format!(
                "COALESCE((SELECT provider_id FROM model_usage \
                 WHERE provider_id LIKE 'account:zai%' AND {VALID_START} \
                 ORDER BY started_at DESC LIMIT 1), '')"
            )
        } else {
            "''".to_string()
        };
        let totals_sql = format!(
            "SELECT (SELECT CAST(COALESCE(SUM(CASE WHEN {VALID_COUNTS} AND {VALID_START} \
                    THEN CAST(input_tokens AS REAL) + CAST(output_tokens AS REAL) ELSE 0 END), 0) AS TEXT) \
                FROM model_usage) || '|' || \
                CAST((SELECT COUNT(*) FROM model_usage WHERE NOT ({VALID_COUNTS} AND {VALID_START})) AS TEXT) \
                || '|' || {plan_expr};"
        );
        match query_value(path, &totals_sql) {
            Ok(Some(raw)) => {
                let parts: Vec<&str> = raw.split('|').collect();
                if parts.len() < 2 {
                    part.sqlite_error = Some(UNREADABLE_HISTORY_WARNING.into());
                } else if let Ok(total) = parts[0].parse::<f64>() {
                    if total.is_finite() && total >= 0.0 {
                        part.total_tokens = (total > 0.0).then_some(total);
                        part.damaged_rows = parts[1].parse::<usize>().unwrap_or(0);
                        if parts.len() > 2 {
                            let pid = parts[2..].join("|");
                            let pid = pid.trim();
                            if pid.contains("start-plan") {
                                part.plan_name = Some("Start Plan".into());
                            } else if pid.contains("coding-plan") {
                                part.plan_name = Some("Coding Plan".into());
                            }
                        }
                        match read_daily_series(path, pricing, &columns) {
                            Ok(scan) => part.log_scan = scan,
                            Err(error) => part.sqlite_error = Some(error.to_string()),
                        }
                    } else {
                        part.sqlite_error = Some(UNREADABLE_HISTORY_WARNING.into());
                    }
                } else if !parts[0].is_empty() {
                    part.sqlite_error = Some(UNREADABLE_HISTORY_WARNING.into());
                } else {
                    match read_daily_series(path, pricing, &columns) {
                        Ok(scan) => part.log_scan = scan,
                        Err(error) => part.sqlite_error = Some(error.to_string()),
                    }
                }
            }
            Ok(None) => match read_daily_series(path, pricing, &columns) {
                Ok(scan) => part.log_scan = scan,
                Err(error) => part.sqlite_error = Some(error.to_string()),
            },
            Err(err) => {
                part.sqlite_error = Some(err.to_string());
            }
        }
    }

    if part.sqlite_error.is_some() {
        crate::qlog!(
            Warn,
            "auth.zai",
            "Couldn't read ZCode token usage; retrying next refresh."
        );
    }
    part
}

fn read_daily_series(
    sqlite_path: &Path,
    pricing: &ModelPricing,
    columns: &str,
) -> Result<Option<LogUsageScan>, SqliteError> {
    read_daily_series_with_columns(pricing, Some(columns), |sql| {
        crate::sqlite::query_text(sqlite_path, sql, true)
    })
}

fn read_daily_series_with_columns(
    pricing: &ModelPricing,
    columns: Option<&str>,
    query: impl Fn(&str) -> Result<Option<String>, SqliteError>,
) -> Result<Option<LogUsageScan>, SqliteError> {
    let has =
        |name: &str| columns.is_none_or(|columns| columns.split(',').any(|column| column == name));
    let model = if has("model_id") {
        "CASE WHEN typeof(model_id) = 'text' THEN model_id ELSE '' END"
    } else {
        "''"
    };
    let cache_sum = |column: &str| {
        if !has(column) {
            return "0".to_string();
        }
        format!(
            "CAST(TOTAL(CASE WHEN typeof({column}) IN ('integer','real') AND {column} > 0 \
             THEN CAST({column} AS INTEGER) ELSE 0 END) AS INTEGER)"
        )
    };
    let day = "date(started_at / 1000, 'unixepoch', 'localtime')";
    // JSON rows keep model names containing pipes or newlines intact.
    let daily_sql = format!(
        "SELECT json_array({day}, {model}, \
               CAST(TOTAL(input_tokens) AS INTEGER), CAST(TOTAL(output_tokens) AS INTEGER), {}, {}) \
        FROM model_usage \
        WHERE {VALID_COUNTS} AND {VALID_START} AND {day} IS NOT NULL \
        GROUP BY {day}, {model} \
        ORDER BY {day} DESC;",
        cache_sum("cache_read_input_tokens"),
        cache_sum("cache_creation_input_tokens")
    );
    let Some(raw) = query(&daily_sql)? else {
        return Ok(None);
    };
    let mut acc = DailyUsageAccumulator::new();
    for line in raw.lines() {
        let Ok(Value::Array(values)) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        if values.len() < 6 {
            continue;
        }
        let Some(day) = values[0].as_str() else {
            continue;
        };
        let model = values[1].as_str().unwrap_or("");
        let (Some(input), Some(output), Some(cache_read), Some(cache_creation)) = (
            values[2].as_i64(),
            values[3].as_i64(),
            values[4].as_i64(),
            values[5].as_i64(),
        ) else {
            continue;
        };
        if input < 0 || output < 0 || cache_read < 0 || cache_creation < 0 {
            continue;
        }
        let row_tokens = input.saturating_add(output);
        if row_tokens <= 0 {
            continue;
        }
        let uncached_input = input
            .saturating_sub(cache_read)
            .saturating_sub(cache_creation);
        let tokens = TokenBreakdown {
            input: uncached_input,
            cache_write_5m: cache_creation,
            cache_write_1h: 0,
            cache_read,
            output,
            is_fast: false,
        };
        let cost = pricing.estimated_cost_dollars(model, &tokens, None, true);
        let canonical = pricing
            .canonical_name(model)
            .unwrap_or_else(|| model.to_string());
        acc.add_with(
            day,
            row_tokens,
            cost,
            model,
            RowOptions {
                canonical: Some(&canonical),
                cost_is_complete: true,
                token_count_saturated: false,
            },
        );
        if cost.is_some() {
            acc.mark_estimated_cost(day);
        }
        acc.record_api_estimate(day, cost, row_tokens);
    }
    let built = acc.build();
    if built.series.daily.is_empty() {
        return Ok(None);
    }
    Ok(Some(built))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    #[test]
    fn transient_detailed_query_failure_does_not_become_cacheable_reduced_history() {
        let calls = Cell::new(0);
        let result = read_daily_series_with_columns(&ModelPricing::default(), None, |_| {
            calls.set(calls.get() + 1);
            if calls.get() == 1 {
                Err(SqliteError::Unreadable("database is locked".into()))
            } else {
                Ok(Some("[]".into()))
            }
        });
        assert!(
            result.is_err(),
            "transient failures must prevent cache admission"
        );
        assert_eq!(calls.get(), 1, "must not silently fall back");
    }
}
