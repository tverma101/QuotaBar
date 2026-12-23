//! RFC-4180 CSV parser and Cursor usage CSV normalization (`CursorCSVParser.swift`, `CursorUsageCSV.swift`).

use crate::context::CancelToken;
use crate::pricing::{ModelPricing, TokenBreakdown};
use crate::time::parse_iso8601;
use chrono::{Local, LocalResult, NaiveDateTime, TimeZone};
use std::collections::{HashMap, HashSet};

pub const FUTURE_TOLERANCE_SECONDS: f64 = 5.0 * 60.0;

#[derive(Clone, Debug, PartialEq)]
pub struct CSVScanSummary {
    pub is_structurally_complete: bool,
    pub was_cancelled: bool,
    pub rejected_record_count: usize,
}

#[derive(Clone, Debug, PartialEq)]
pub struct CursorUsageCSVRow {
    pub date: f64,
    pub model: String,
    pub tokens: TokenBreakdown,
    pub imputed_cost_dollars: Option<f64>,
    pub reported_cost_dollars: Option<f64>,
    pub cost_is_opaque_grok_bot: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct CursorUsageCSVParseResult {
    pub rows: Vec<CursorUsageCSVRow>,
    pub rejected_row_count: usize,
    pub unpriced_grok_bot_row_count: usize,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CursorUsageCSVError {
    MalformedCSV,
    MissingColumns(Vec<String>),
    FutureTimestamp,
}

const REQUIRED_COLUMNS: [&str; 6] = [
    "Date",
    "Model",
    "Input (w/ Cache Write)",
    "Input (w/o Cache Write)",
    "Cache Read",
    "Output Tokens",
];

pub fn is_opaque_grok_bot_product_label(raw_model: &str) -> bool {
    let slug = raw_model
        .trim()
        .to_ascii_lowercase()
        .replace(['_', ' '], "-");
    slug == "grok-bot"
        || slug.starts_with("grok-bot-")
        || slug == "grokbot"
        || slug.starts_with("grokbot-")
        || slug == "sand"
        || slug.starts_with("sand-")
}

/// Stream RFC-4180 CSV records with UTF-8 BOM stripping, quoted newlines/commas, `""` unescaping,
/// duplicate-header rejection, width matching, and cooperative cancellation.
pub fn for_each_record(
    csv: &str,
    cancel: &CancelToken,
    mut on_record: impl FnMut(&[(&str, String)], &[String]),
) -> Result<CSVScanSummary, CursorUsageCSVError> {
    stream_rows(
        csv,
        cancel,
        |headers| Ok(headers.to_vec()),
        |headers_owned, row| {
            let pairs: Vec<(&str, String)> = headers_owned
                .iter()
                .zip(row.iter())
                .map(|(k, v)| (k.as_str(), v.clone()))
                .collect();
            on_record(&pairs, headers_owned);
        },
    )
}

/// Stream RFC-4180 rows one at a time reusing a single row buffer so parsing a large usage export
/// does not materialize a `Vec<Vec<String>>` or allocate a `HashMap` per row.
fn stream_rows<H>(
    csv: &str,
    cancel: &CancelToken,
    on_header: impl FnOnce(&[String]) -> Result<H, CursorUsageCSVError>,
    mut on_row: impl FnMut(&H, &[String]),
) -> Result<CSVScanSummary, CursorUsageCSVError> {
    if cancel.is_cancelled() {
        return Ok(CSVScanSummary {
            is_structurally_complete: false,
            was_cancelled: true,
            rejected_record_count: 0,
        });
    }
    let bytes = csv.as_bytes();
    let mut headers: Vec<String> = Vec::new();
    let mut header_state: Option<H> = None;
    let mut row_idx = 0usize;
    let mut rejected_record_count = 0usize;
    let mut row_buf: Vec<String> = Vec::new();
    let mut field: Vec<u8> = Vec::with_capacity(64);
    let mut in_quotes = false;
    let mut at_field_start = true;
    let mut just_closed_quote = false;
    let mut idx = 0usize;
    let mut steps = 0usize;
    let mut on_header = Some(on_header);
    let mut cell_count = 0usize;

    let finish_cell = |row_buf: &mut Vec<String>, cell_count: &mut usize, field: &mut Vec<u8>| {
        if *cell_count < row_buf.len() {
            let slot = &mut row_buf[*cell_count];
            slot.clear();
            slot.push_str(&String::from_utf8_lossy(field));
        } else {
            row_buf.push(String::from_utf8_lossy(field).into_owned());
        }
        *cell_count += 1;
        field.clear();
    };

    let mut dispatch_row =
        |row_buf: &mut Vec<String>, cell_count: &mut usize| -> Result<bool, CursorUsageCSVError> {
            let len = *cell_count;
            *cell_count = 0;
            if header_state.is_none() {
                headers.clear();
                headers.reserve(len);
                for (i, raw) in row_buf[..len].iter().enumerate() {
                    let s = if i == 0 {
                        raw.strip_prefix('\u{FEFF}').unwrap_or(raw.as_str())
                    } else {
                        raw.as_str()
                    };
                    headers.push(s.trim().to_string());
                }
                let mut seen = HashSet::with_capacity(headers.len());
                for h in &headers {
                    if !seen.insert(h.as_str()) {
                        return Err(CursorUsageCSVError::MalformedCSV);
                    }
                }
                if let Some(cb) = on_header.take() {
                    header_state = Some(cb(&headers)?);
                }
                return Ok(true);
            }
            if row_idx.is_multiple_of(256) && cancel.is_cancelled() {
                return Ok(false);
            }
            row_idx += 1;
            if len == 1 && row_buf[0].is_empty() && headers.len() > 1 {
                return Ok(true);
            }
            if len != headers.len() {
                rejected_record_count += 1;
                return Ok(true);
            }
            if let Some(ref state) = header_state {
                on_row(state, &row_buf[..len]);
            }
            Ok(true)
        };

    while idx < bytes.len() {
        steps += 1;
        if steps.is_multiple_of(8192) && cancel.is_cancelled() {
            return Ok(CSVScanSummary {
                is_structurally_complete: false,
                was_cancelled: true,
                rejected_record_count,
            });
        }
        let b = bytes[idx];
        if in_quotes {
            if b == b'"' {
                if idx + 1 < bytes.len() && bytes[idx + 1] == b'"' {
                    field.push(b'"');
                    idx += 2;
                } else {
                    in_quotes = false;
                    just_closed_quote = true;
                    idx += 1;
                }
            } else if let Some(rel) = memchr::memchr(b'"', &bytes[idx..]) {
                field.extend_from_slice(&bytes[idx..idx + rel]);
                idx += rel;
            } else {
                field.extend_from_slice(&bytes[idx..]);
                idx = bytes.len();
            }
            continue;
        }

        if just_closed_quote {
            match b {
                b',' => {
                    finish_cell(&mut row_buf, &mut cell_count, &mut field);
                    at_field_start = true;
                    just_closed_quote = false;
                    idx += 1;
                    continue;
                }
                b'\r' => {
                    finish_cell(&mut row_buf, &mut cell_count, &mut field);
                    if !dispatch_row(&mut row_buf, &mut cell_count)? {
                        return Ok(CSVScanSummary {
                            is_structurally_complete: false,
                            was_cancelled: true,
                            rejected_record_count,
                        });
                    }
                    at_field_start = true;
                    just_closed_quote = false;
                    idx += if idx + 1 < bytes.len() && bytes[idx + 1] == b'\n' {
                        2
                    } else {
                        1
                    };
                    continue;
                }
                b'\n' => {
                    finish_cell(&mut row_buf, &mut cell_count, &mut field);
                    if !dispatch_row(&mut row_buf, &mut cell_count)? {
                        return Ok(CSVScanSummary {
                            is_structurally_complete: false,
                            was_cancelled: true,
                            rejected_record_count,
                        });
                    }
                    at_field_start = true;
                    just_closed_quote = false;
                    idx += 1;
                    continue;
                }
                _ => return Err(CursorUsageCSVError::MalformedCSV),
            }
        }

        match b {
            b'"' => {
                if !at_field_start {
                    return Err(CursorUsageCSVError::MalformedCSV);
                }
                in_quotes = true;
                at_field_start = false;
                idx += 1;
            }
            b',' => {
                finish_cell(&mut row_buf, &mut cell_count, &mut field);
                at_field_start = true;
                idx += 1;
            }
            b'\r' => {
                finish_cell(&mut row_buf, &mut cell_count, &mut field);
                if !dispatch_row(&mut row_buf, &mut cell_count)? {
                    return Ok(CSVScanSummary {
                        is_structurally_complete: false,
                        was_cancelled: true,
                        rejected_record_count,
                    });
                }
                at_field_start = true;
                idx += if idx + 1 < bytes.len() && bytes[idx + 1] == b'\n' {
                    2
                } else {
                    1
                };
            }
            b'\n' => {
                finish_cell(&mut row_buf, &mut cell_count, &mut field);
                if !dispatch_row(&mut row_buf, &mut cell_count)? {
                    return Ok(CSVScanSummary {
                        is_structurally_complete: false,
                        was_cancelled: true,
                        rejected_record_count,
                    });
                }
                at_field_start = true;
                idx += 1;
            }
            _ => {
                at_field_start = false;
                let mut end = idx + 1;
                while end < bytes.len() {
                    let ch = bytes[end];
                    if ch == b',' || ch == b'\n' || ch == b'\r' || ch == b'"' {
                        break;
                    }
                    end += 1;
                }
                field.extend_from_slice(&bytes[idx..end]);
                idx = end;
            }
        }
    }

    if in_quotes {
        return Err(CursorUsageCSVError::MalformedCSV);
    }
    if !field.is_empty() || cell_count > 0 {
        finish_cell(&mut row_buf, &mut cell_count, &mut field);
        if !dispatch_row(&mut row_buf, &mut cell_count)? {
            return Ok(CSVScanSummary {
                is_structurally_complete: false,
                was_cancelled: true,
                rejected_record_count,
            });
        }
    }

    Ok(CSVScanSummary {
        is_structurally_complete: true,
        was_cancelled: false,
        rejected_record_count,
    })
}

#[derive(Clone, Copy, Default)]
struct ColumnIndices {
    date: usize,
    model: usize,
    cache_write: usize,
    input: usize,
    cache_read: usize,
    output: usize,
    cost: Option<usize>,
}

pub fn parse_usage_csv(
    csv: &str,
    pricing: &ModelPricing,
    maximum_timestamp: f64,
    cancel: &CancelToken,
) -> Result<CursorUsageCSVParseResult, CursorUsageCSVError> {
    let mut rows = Vec::new();
    let mut rejected_row_count = 0usize;
    let mut has_future_timestamp = false;
    let mut unpriced_grok_bot_row_count = 0usize;
    let mut header_seen = false;
    let summary = stream_rows(
        csv,
        cancel,
        |headers| {
            header_seen = true;
            let positions: HashMap<&str, usize> = headers
                .iter()
                .enumerate()
                .map(|(i, h)| (h.as_str(), i))
                .collect();
            let missing: Vec<String> = REQUIRED_COLUMNS
                .iter()
                .filter(|col| !positions.contains_key(**col))
                .map(|s| (*s).to_string())
                .collect();
            if !missing.is_empty() {
                return Err(CursorUsageCSVError::MissingColumns(missing));
            }
            Ok(ColumnIndices {
                date: positions["Date"],
                model: positions["Model"],
                cache_write: positions["Input (w/ Cache Write)"],
                input: positions["Input (w/o Cache Write)"],
                cache_read: positions["Cache Read"],
                output: positions["Output Tokens"],
                cost: positions.get("Cost").copied(),
            })
        },
        |cols, cells| {
            let date_str = cells[cols.date].trim();
            if date_str.is_empty() {
                rejected_row_count += 1;
                return;
            }
            let Some(date) = parse_csv_date(date_str) else {
                rejected_row_count += 1;
                return;
            };
            let model_trimmed = cells[cols.model].trim();
            if model_trimmed.is_empty() {
                rejected_row_count += 1;
                return;
            }

            let Some(cache_write) = parse_grouped_token_int(&cells[cols.cache_write]) else {
                rejected_row_count += 1;
                return;
            };
            let Some(input) = parse_grouped_token_int(&cells[cols.input]) else {
                rejected_row_count += 1;
                return;
            };
            let Some(cache_read) = parse_grouped_token_int(&cells[cols.cache_read]) else {
                rejected_row_count += 1;
                return;
            };
            let Some(output) = parse_grouped_token_int(&cells[cols.output]) else {
                rejected_row_count += 1;
                return;
            };

            let Some(row_token_count) = cache_write
                .checked_add(input)
                .and_then(|v| v.checked_add(cache_read))
                .and_then(|v| v.checked_add(output))
            else {
                rejected_row_count += 1;
                return;
            };

            let reported_cost_dollars = cols.cost.and_then(|i| parse_cost_dollars(&cells[i]));
            if row_token_count == 0 && reported_cost_dollars.unwrap_or(0.0) <= 0.0 {
                return;
            }
            if date > maximum_timestamp {
                has_future_timestamp = true;
                return;
            }

            let model = model_trimmed.to_string();
            let tokens = TokenBreakdown {
                input,
                cache_write_5m: cache_write,
                cache_write_1h: 0,
                cache_read,
                output,
                is_fast: false,
            };
            let opaque = is_opaque_grok_bot_product_label(&model);
            let imputed_cost_dollars = if opaque {
                unpriced_grok_bot_row_count += 1;
                None
            } else if row_token_count == 0 {
                None
            } else {
                pricing.estimated_cursor_cost_dollars(&model, &tokens, false)
            };

            rows.push(CursorUsageCSVRow {
                date,
                model,
                tokens,
                imputed_cost_dollars,
                reported_cost_dollars,
                cost_is_opaque_grok_bot: opaque,
            });
        },
    )?;

    if !summary.is_structurally_complete {
        return Err(CursorUsageCSVError::MalformedCSV);
    }
    if !header_seen {
        // No header row at all (e.g. a zero-byte response body): every required column is
        // missing, so this is a failed download, not a complete zero-usage export.
        return Err(CursorUsageCSVError::MissingColumns(
            REQUIRED_COLUMNS.iter().map(|s| (*s).to_string()).collect(),
        ));
    }
    if has_future_timestamp {
        return Err(CursorUsageCSVError::FutureTimestamp);
    }

    Ok(CursorUsageCSVParseResult {
        rows,
        rejected_row_count: rejected_row_count + summary.rejected_record_count,
        unpriced_grok_bot_row_count,
    })
}

fn parse_csv_date(raw: &str) -> Option<f64> {
    if let Some(ts) = parse_iso8601(raw) {
        return Some(ts);
    }
    let naive = NaiveDateTime::parse_from_str(raw, "%Y-%m-%d %H:%M:%S")
        .or_else(|_| NaiveDateTime::parse_from_str(raw, "%Y-%m-%d %H:%M"))
        .ok()?;
    match Local.from_local_datetime(&naive) {
        LocalResult::Single(dt) | LocalResult::Ambiguous(dt, _) => Some(dt.timestamp() as f64),
        LocalResult::None => None,
    }
}

fn parse_grouped_token_int(raw: &str) -> Option<i64> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Some(0);
    }
    if trimmed.contains(',') {
        let mut parts = trimmed.split(',');
        let first = parts.next()?;
        if first.is_empty() || first.len() > 3 || !first.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        let mut rest_count = 0usize;
        for part in parts {
            if part.len() != 3 || !part.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            rest_count += 1;
        }
        if rest_count == 0 {
            return None;
        }
        return trimmed
            .replace(',', "")
            .parse::<i64>()
            .ok()
            .filter(|&v| v >= 0);
    }
    if !trimmed.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    trimmed.parse::<i64>().ok().filter(|&v| v >= 0)
}

fn parse_cost_dollars(raw: &str) -> Option<f64> {
    let trimmed = raw.trim();
    let numeric = trimmed.strip_prefix('$').unwrap_or(trimmed);
    if numeric.is_empty() || !numeric.bytes().all(|b| b.is_ascii_digit() || b == b'.') {
        return None;
    }
    let value = numeric.parse::<f64>().ok()?;
    (value.is_finite() && value >= 0.0).then_some(value)
}
