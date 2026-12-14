//! Cursor token-level usage from the dashboard CSV export (same source as cstats).

use anyhow::{bail, Context, Result};
use base64::Engine;
use chrono::{DateTime, Datelike, Local, NaiveDate, Utc};
use rusqlite::{Connection, OpenFlags};
use serde::Deserialize;
use serde::Serialize;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::fs::OpenOptions;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use crate::log_usage_types::{local_day_start, TokenBreakdown};
use crate::model_pricing::default_pricing;
use crate::provider_accounts::{
    self, ProviderAccount, ProviderAccountContext, ProviderCredential,
};

const REFRESH_URL: &str = "https://api2.cursor.sh/oauth/token";
const CLIENT_ID: &str = "KbZUR41cY7W6zRSdpSUJ7I7mLYBKOCmB";
const EXPORT_URL: &str = "https://cursor.com/api/dashboard/export-usage-events-csv";
const USAGE_EVENTS_URL: &str = "https://cursor.com/api/dashboard/get-filtered-usage-events";
const USAGE_EVENTS_PAGE_SIZE: usize = 1000;
const SPEND_HISTORY_BUDGET: Duration = Duration::from_secs(20);
const ACCESS_KEY: &str = "cursorAuth/accessToken";
const REFRESH_KEY: &str = "cursorAuth/refreshToken";
const REFRESH_BUFFER_MS: i64 = 5 * 60 * 1000;

/// Multi-account credential override for Cursor billing export.
/// When supplied, billing queries authenticate strictly as this account instead of
/// reading the desktop `state.vscdb` / CLI `auth.json`.
#[derive(Debug, Clone)]
pub struct CursorExportAccount {
    pub instance_id: String,
    pub credential: ProviderCredential,
    pub store_path: Option<PathBuf>,
}

impl CursorExportAccount {
    fn non_empty(value: Option<&str>) -> Option<String> {
        value
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
    }

    pub fn from_credential(
        instance_id: impl Into<String>,
        credential: &ProviderCredential,
        store_path: Option<PathBuf>,
    ) -> Option<Self> {
        let access_token = Self::non_empty(credential.access_token.as_deref())
            .or_else(|| Self::non_empty(credential.session_key.as_deref()));
        let refresh_token = Self::non_empty(credential.refresh_token.as_deref());
        if access_token.is_none() && refresh_token.is_none() {
            return None;
        }
        Some(Self {
            instance_id: instance_id.into(),
            credential: credential.clone(),
            store_path,
        })
    }

    pub fn from_stored_account(account: &ProviderAccount, store_path: Option<PathBuf>) -> Option<Self> {
        Self::from_credential(
            account.instance_id.clone(),
            &account.credential,
            store_path.clone(),
        )
        .or_else(|| {
                // Non-default multi-account instances must stay isolated and never fall back to
                // the desktop default account's state.vscdb / CLI auth.json.
                (account.instance_id != account.base_provider_id).then(|| Self {
                    instance_id: account.instance_id.clone(),
                    credential: account.credential.clone(),
                    store_path,
                })
            },
        )
    }

    pub fn from_provider_account(account: &ProviderAccountContext) -> Option<Self> {
        // Re-read the store when available so a token refreshed earlier in the same probe is picked up.
        if let Some(ref path) = account.store_path {
            if let Ok(store) = provider_accounts::load_store_path(path) {
                if let Some(stored) = store.accounts.get(&account.instance_id) {
                    if let Some(resolved) = Self::from_stored_account(stored, Some(path.clone())) {
                        return Some(resolved);
                    }
                }
            }
        }
        if let Some(credential) = account.credential.as_ref() {
            if let Some(resolved) = Self::from_credential(
                account.instance_id.clone(),
                credential,
                account.store_path.clone(),
            ) {
                return Some(resolved);
            }
        }
        (account.instance_id != account.base_provider_id).then(|| Self {
            instance_id: account.instance_id.clone(),
            credential: ProviderCredential::default(),
            store_path: account.store_path.clone(),
        })
    }
}

#[derive(Debug, Clone, Default)]
pub struct RowAgg {
    pub input_no_cache: u64,
    pub input_cache_write: u64,
    pub cache_read: u64,
    pub output: u64,
    pub total_tokens: u64,
    pub cost_usd: f64,
}

impl RowAgg {
    fn combined_input_tokens(&self) -> u64 {
        self.input_no_cache + self.input_cache_write + self.cache_read
    }
}

#[derive(Debug, Clone)]
pub struct CsvUsageRow {
    /// Local calendar day `YYYY-MM-DD`.
    day_key: String,
    model: String,
    input_cache_write: u64,
    input_no_cache: u64,
    cache_read: u64,
    output_tokens: u64,
    total_tokens: u64,
    cost_usd: f64,
}

fn parse_int_cell(s: &str) -> Result<u64> {
    let t = s.trim();
    if t.is_empty() {
        return Ok(0);
    }
    let owned;
    let digits = if t.contains(',') {
        let mut groups = t.split(',');
        let first = groups.next().unwrap_or_default();
        if first.is_empty() || first.len() > 3 || groups.any(|group| group.len() != 3) {
            bail!("Invalid grouping in a Cursor CSV token count");
        }
        owned = t.replace(',', "");
        owned.as_str()
    } else {
        t
    };
    if !digits.bytes().all(|byte| byte.is_ascii_digit()) {
        bail!("Invalid Cursor CSV token count");
    }
    let tokens = digits.parse::<u64>().context("Invalid Cursor CSV token count")?;
    if tokens > 1_000_000_000_000_000 {
        bail!("Cursor CSV token count exceeds the supported maximum");
    }
    Ok(tokens)
}

fn parse_cost_cell(s: &str) -> Result<f64> {
    let t = s.trim().trim_start_matches('$').replace(',', "");
    if t.is_empty() { return Ok(0.0); }
    let cost = t.parse::<f64>().context("Invalid Cursor CSV cost")?;
    if !cost.is_finite() { bail!("Invalid Cursor CSV cost"); }
    Ok(cost)
}

fn csv_date_to_yyyymmdd(raw: &str) -> Result<String> {
    let raw = raw.trim();
    if let Ok(dt) = DateTime::parse_from_rfc3339(raw) {
        let local = dt.with_timezone(&Local);
        return Ok(format!(
            "{:04}{:02}{:02}",
            local.year(),
            local.month(),
            local.day()
        ));
    }
    if let Ok(nd) = NaiveDate::parse_from_str(
        raw.split('T').next().unwrap_or(raw),
        "%Y-%m-%d",
    ) {
        return Ok(format!(
            "{:04}{:02}{:02}",
            nd.year(),
            nd.month(),
            nd.day()
        ));
    }
    if let Some(prefix) = raw.get(..10) {
        if let Ok(nd) = NaiveDate::parse_from_str(prefix, "%Y-%m-%d") {
            return Ok(format!(
                "{:04}{:02}{:02}",
                nd.year(),
                nd.month(),
                nd.day()
            ));
        }
    }
    bail!("Unrecognized CSV date: {raw:?}")
}

fn row_in_range(date_yyyymmdd: &str, since: &str, until: &str) -> bool {
    date_yyyymmdd >= since && date_yyyymmdd <= until
}

pub fn parse_usage_csv(text: &str, since: &str, until: &str) -> Result<Vec<CsvUsageRow>> {
    let mut rdr = csv::ReaderBuilder::new()
        .has_headers(true)
        .from_reader(text.as_bytes());

    let headers = rdr.headers()?.clone();
    let col = |name: &str| -> Result<usize> {
        headers
            .iter()
            .position(|h| h == name)
            .with_context(|| format!("missing column {name}"))
    };
    let i_date = col("Date")?;
    let i_model = col("Model")?;
    let i_cache_write = col("Input (w/ Cache Write)")?;
    let i_input = col("Input (w/o Cache Write)")?;
    let i_cache_read = col("Cache Read")?;
    let i_output = col("Output Tokens")?;
    let i_total = col("Total Tokens")?;
    let i_cost = col("Cost")?;

    let mut out = Vec::new();
    let mut rec = csv::StringRecord::new();
    while rdr.read_record(&mut rec)? {
        let date_raw = rec.get(i_date).unwrap_or("");
        let date_yyyymmdd = csv_date_to_yyyymmdd(date_raw)?;
        if !row_in_range(&date_yyyymmdd, since, until) {
            continue;
        }
        let get = |index| rec.get(index).unwrap_or("");
        let model = rec.get(i_model).unwrap_or("").trim().to_string();
        if model.is_empty() {
            continue;
        }
        let input_cache_write = parse_int_cell(get(i_cache_write))?;
        let input_no_cache = parse_int_cell(get(i_input))?;
        let cache_read = parse_int_cell(get(i_cache_read))?;
        let output_tokens = parse_int_cell(get(i_output))?;
        let total_tokens = parse_int_cell(get(i_total))?;
        let cost_usd = parse_cost_cell(get(i_cost))?;

        let sum_tokens = input_cache_write + input_no_cache + cache_read + output_tokens;
        if input_no_cache == 0
            && output_tokens == 0
            && input_cache_write == 0
            && cache_read == 0
            && total_tokens == 0
            && cost_usd == 0.0
        {
            continue;
        }

        let day_key = format!(
            "{}-{}-{}",
            &date_yyyymmdd[0..4],
            &date_yyyymmdd[4..6],
            &date_yyyymmdd[6..8]
        );
        out.push(CsvUsageRow {
            day_key,
            model,
            input_cache_write,
            input_no_cache,
            cache_read,
            output_tokens,
            total_tokens: if total_tokens > 0 {
                total_tokens
            } else {
                sum_tokens
            },
            cost_usd,
        });
    }
    Ok(out)
}

pub fn aggregate_by_day(rows: &[CsvUsageRow]) -> HashMap<String, RowAgg> {
    let mut m: HashMap<String, RowAgg> = HashMap::new();
    for row in rows {
        let e = m.entry(row.day_key.clone()).or_default();
        e.input_no_cache += row.input_no_cache;
        e.input_cache_write += row.input_cache_write;
        e.cache_read += row.cache_read;
        e.output += row.output_tokens;
        e.total_tokens += row.total_tokens;
        e.cost_usd += row.cost_usd;
    }
    m
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DailyBillingRow {
    pub date: String,
    pub total_tokens: u64,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cost_usd: f64,
}

/// Per-day rows plus where they came from, so callers can tell billed from estimated.
#[derive(Debug, Clone, Serialize)]
pub struct DailyBilling {
    pub daily: Vec<DailyBillingRow>,
    pub source: UsageSource,
}

/// Per-day totals (includes cost USD). See [`UsageSource`] for what the cost means.
pub fn query_daily_billing(
    plugin_id: &str,
    since: Option<&str>,
    until: Option<&str>,
) -> Result<DailyBilling> {
    query_daily_billing_for_account(plugin_id, None, since, until)
}

pub fn query_daily_billing_for_account(
    plugin_id: &str,
    account: Option<&CursorExportAccount>,
    since: Option<&str>,
    until: Option<&str>,
) -> Result<DailyBilling> {
    let (since, until) = if since.is_none() && until.is_none() {
        let (s, u) = month_to_date_range_local()?;
        (s, u)
    } else {
        resolve_date_range(since, until)?
    };
    let session = CursorExportSession::load(plugin_id, account)?;
    let (rows, source) = load_cursor_usage_rows_with_events_fallback(&session, &since, &until)?;
    let by_day = aggregate_by_day(&rows);
    let mut out: Vec<DailyBillingRow> = by_day
        .into_iter()
        .map(|(date, agg)| DailyBillingRow {
            date,
            total_tokens: agg.total_tokens,
            input_tokens: agg.combined_input_tokens(),
            output_tokens: agg.output,
            cost_usd: agg.cost_usd,
        })
        .collect();
    out.sort_by(|a, b| a.date.cmp(&b.date));
    Ok(DailyBilling { daily: out, source })
}

pub fn query_daily_billing_host_json(opts_json: &str) -> String {
    query_daily_billing_host_json_for_account(opts_json, None)
}

pub fn query_daily_billing_host_json_for_account(
    opts_json: &str,
    account: Option<&CursorExportAccount>,
) -> String {
    let since = serde_json::from_str::<serde_json::Value>(opts_json)
        .ok()
        .and_then(|v| v.get("since").and_then(|s| s.as_str()).map(str::to_string));
    let until = serde_json::from_str::<serde_json::Value>(opts_json)
        .ok()
        .and_then(|v| v.get("until").and_then(|s| s.as_str()).map(str::to_string));
    let plugin_id = plugin_id_from_opts_json(opts_json);
    match query_daily_billing_for_account(&plugin_id, account, since.as_deref(), until.as_deref()) {
        Ok(billing) => serde_json::json!({ "status": "ok", "data": billing }).to_string(),
        Err(e) => serde_json::json!({
            "status": "error",
            "message": e.to_string()
        })
        .to_string(),
    }
}

pub fn aggregate_by_model(rows: &[CsvUsageRow]) -> HashMap<String, RowAgg> {
    let mut m: HashMap<String, RowAgg> = HashMap::new();
    for row in rows {
        let e = m.entry(row.model.clone()).or_default();
        e.input_no_cache += row.input_no_cache;
        e.input_cache_write += row.input_cache_write;
        e.cache_read += row.cache_read;
        e.output += row.output_tokens;
        e.total_tokens += row.total_tokens;
        e.cost_usd += row.cost_usd;
    }
    m
}

fn infer_provider(model: &str) -> String {
    let s = model.to_lowercase();
    if s.contains("claude") {
        return "anthropic".into();
    }
    if s.contains("gemini") || s.contains("google") {
        return "google".into();
    }
    if s.contains("gpt") || s.contains("openai") {
        return "openai".into();
    }
    if s.contains("composer") || s.contains("cursor") || s.contains("kimi") {
        return "cursor".into();
    }
    if s.contains("deepseek") {
        return "deepseek".into();
    }
    "other".into()
}

pub fn aggregate_by_provider(rows: &[CsvUsageRow]) -> HashMap<String, RowAgg> {
    let mut m: HashMap<String, RowAgg> = HashMap::new();
    for row in rows {
        let p = infer_provider(&row.model);
        let e = m.entry(p).or_default();
        e.input_no_cache += row.input_no_cache;
        e.input_cache_write += row.input_cache_write;
        e.cache_read += row.cache_read;
        e.output += row.output_tokens;
        e.total_tokens += row.total_tokens;
        e.cost_usd += row.cost_usd;
    }
    m
}

fn fmt_num(n: u64) -> String {
    let s = n.to_string();
    let mut out = String::new();
    for (i, c) in s.chars().rev().enumerate() {
        if i > 0 && i % 3 == 0 {
            out.push(',');
        }
        out.push(c);
    }
    out.chars().rev().collect()
}

/// Comma-separated token counts (used by `list` and `usage-stats`).
pub fn format_token_count(n: u64) -> String {
    fmt_num(n)
}

fn sum_csv_rows(rows: &[CsvUsageRow]) -> RowAgg {
    let mut a = RowAgg::default();
    for r in rows {
        a.input_no_cache += r.input_no_cache;
        a.input_cache_write += r.input_cache_write;
        a.cache_read += r.cache_read;
        a.output += r.output_tokens;
        a.total_tokens += r.total_tokens;
        a.cost_usd += r.cost_usd;
    }
    a
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CursorMtdTotals {
    pub total_tokens: u64,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cost_usd: f64,
    pub since: String,
    pub until: String,
    pub source: UsageSource,
}

static MTD_CACHE: Mutex<Option<(CursorExportCacheKey, Instant, CursorMtdTotals)>> = Mutex::new(None);
static CSV_RANGE_CACHE: Mutex<Option<(CursorExportCacheKey, Instant, String)>> = Mutex::new(None);
const MTD_CACHE_TTL: Duration = Duration::from_secs(45 * 60);

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UsageStatsRowJson {
    pub key: String,
    pub input: u64,
    pub output: u64,
    pub cache_write: u64,
    pub cache_hit: u64,
    pub total_tokens: u64,
    pub cost_usd: f64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UsageStatsPayload {
    pub since: String,
    pub until: String,
    pub group: String,
    pub rows: Vec<UsageStatsRowJson>,
    pub totals: UsageStatsRowJson,
}

fn fetch_cursor_month_to_date_totals_uncached(
    session: &CursorExportSession,
    since: String,
    until: String,
) -> Option<CursorMtdTotals> {
    let (rows, source) =
        load_cursor_usage_rows_with_events_fallback(session, &since, &until).ok()?;
    Some(summarize_month(&rows, since, until, source))
}

fn summarize_month(
    rows: &[CsvUsageRow],
    since: String,
    until: String,
    source: UsageSource,
) -> CursorMtdTotals {
    let agg = sum_csv_rows(rows);
    CursorMtdTotals {
        total_tokens: agg.total_tokens,
        input_tokens: agg.combined_input_tokens(),
        output_tokens: agg.output,
        cost_usd: agg.cost_usd,
        since,
        until,
        source,
    }
}

/// Month-to-date totals from Cursor's dashboard CSV (cached ~45m per month).
pub fn fetch_cursor_month_to_date_totals_for_plugin(plugin_id: &str) -> Option<CursorMtdTotals> {
    fetch_cursor_month_to_date_totals_for_account(plugin_id, None)
}

pub fn fetch_cursor_month_to_date_totals_for_account(
    plugin_id: &str,
    account: Option<&CursorExportAccount>,
) -> Option<CursorMtdTotals> {
    let (since, until) = month_to_date_range_local().ok()?;
    let session = CursorExportSession::load(plugin_id, account).ok()?;
    let cache_key = session.cache_key(&since, &until);
    if let Ok(guard) = MTD_CACHE.lock() {
        if let Some((key, at, totals)) = guard.as_ref() {
            if key == &cache_key && at.elapsed() < MTD_CACHE_TTL {
                return Some(totals.clone());
            }
        }
    }
    let totals = fetch_cursor_month_to_date_totals_uncached(&session, since, until)?;
    if let Ok(mut guard) = MTD_CACHE.lock() {
        *guard = Some((cache_key, Instant::now(), totals.clone()));
    }
    Some(totals)
}

/// JSON for plugin host API (`cursorUsageExport.queryMtd`).
pub fn query_mtd_host_json(opts_json: &str) -> String {
    query_mtd_host_json_for_account(opts_json, None)
}

pub fn query_mtd_host_json_for_account(
    opts_json: &str,
    account: Option<&CursorExportAccount>,
) -> String {
    let plugin_id = plugin_id_from_opts_json(opts_json);
    match fetch_cursor_month_to_date_totals_for_account(&plugin_id, account) {
        Some(data) => serde_json::json!({ "status": "ok", "data": data }).to_string(),
        None => serde_json::json!({
            "status": "error",
            "message": "Cursor MTD export unavailable (sign in via Cursor or try again later)"
        })
        .to_string(),
    }
}

pub fn month_to_date_range_local() -> Result<(String, String)> {
    let now = Local::now().date_naive();
    let first = NaiveDate::from_ymd_opt(now.year(), now.month(), 1).context("invalid month start")?;
    let since = first.format("%Y%m%d").to_string();
    let until = now.format("%Y%m%d").to_string();
    Ok((since, until))
}

pub fn resolve_date_range(since: Option<&str>, until: Option<&str>) -> Result<(String, String)> {
    let default_until = Local::now().date_naive();
    let default_since = default_until - chrono::Duration::days(30);
    let def_since = default_since.format("%Y%m%d").to_string();
    let def_until = default_until.format("%Y%m%d").to_string();

    let since = since.map(|s| s.to_string()).unwrap_or(def_since);
    let until = until.map(|s| s.to_string()).unwrap_or(def_until);
    parse_yyyymmdd(&since)?;
    parse_yyyymmdd(&until)?;
    if since > until {
        bail!("--since must be on or before --until");
    }
    Ok((since, until))
}

fn parse_yyyymmdd(s: &str) -> Result<NaiveDate> {
    if s.len() != 8 || !s.chars().all(|c| c.is_ascii_digit()) {
        bail!("Invalid date {s:?}: expected YYYYMMDD");
    }
    NaiveDate::parse_from_str(s, "%Y%m%d").with_context(|| format!("invalid calendar date {s}"))
}

pub fn to_epoch_range_ms(since: &str, until: &str) -> Result<(i64, i64)> {
    let first = parse_yyyymmdd(since)?;
    let next = parse_yyyymmdd(until)?.succ_opt().context("invalid end date")?;
    let start = local_day_start(first).timestamp_millis();
    let end = local_day_start(next).timestamp_millis() - 1;
    if end < start {
        bail!("The requested range contains no local time.");
    }
    Ok((start, end))
}

fn plugin_id_from_opts_json(opts_json: &str) -> String {
    serde_json::from_str::<serde_json::Value>(opts_json)
        .ok()
        .and_then(|v| {
            v.get("pluginId")
                .or_else(|| v.get("baseProviderId"))
                .and_then(|s| s.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
        })
        .unwrap_or_else(|| "cursor".into())
}

fn resolve_state_db_for_plugin(plugin_id: &str) -> Option<PathBuf> {
    crate::cursor_paths::resolve_cursor_state_db_for_plugin_id(plugin_id)
}

#[derive(Default)]
struct DesktopAuth {
    access: Option<String>,
    refresh: Option<String>,
}

fn read_desktop_auth(db_path: &Path) -> Result<DesktopAuth> {
    let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let mut stmt = conn.prepare("SELECT key, CAST(value AS TEXT) FROM ItemTable WHERE key IN (?1, ?2)")?;
    let mut rows = stmt.query([ACCESS_KEY, REFRESH_KEY])?;
    let mut auth = DesktopAuth::default();
    while let Some(row) = rows.next()? {
        match row.get::<_, String>(0)?.as_str() {
            ACCESS_KEY => auth.access = row.get(1)?,
            REFRESH_KEY => auth.refresh = row.get(1)?,
            _ => {}
        }
    }
    Ok(auth)
}

fn persist_desktop_access(db_path: &Path, previous: &DesktopAuth, access: &str) -> Result<bool> {
    let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_WRITE)?;
    let changed = conn.execute(
        "INSERT OR REPLACE INTO ItemTable (key, value) SELECT ?1, ?2
         WHERE (SELECT CAST(value AS TEXT) FROM ItemTable WHERE key = ?1) IS ?3
           AND (SELECT CAST(value AS TEXT) FROM ItemTable WHERE key = ?4) IS ?5",
        rusqlite::params![ACCESS_KEY, access, previous.access, REFRESH_KEY, previous.refresh],
    )?;
    Ok(changed != 0)
}

#[derive(Deserialize)]
struct JwtPayload {
    sub: Option<String>,
    exp: Option<i64>,
}

fn decode_jwt_payload(token: &str) -> Option<JwtPayload> {
    let parts: Vec<&str> = token.split('.').collect();
    if parts.len() < 2 {
        return None;
    }
    let mut b64 = parts[1].replace('-', "+").replace('_', "/");
    let pad = (4 - b64.len() % 4) % 4;
    b64.extend(std::iter::repeat('=').take(pad));
    let bytes = base64::engine::general_purpose::STANDARD.decode(&b64).ok()?;
    serde_json::from_slice(&bytes).ok()
}

fn user_id_from_sub(sub: &str) -> String {
    let parts: Vec<&str> = sub.split('|').collect();
    if parts.len() >= 2 {
        parts[parts.len() - 1].trim().to_string()
    } else {
        parts[0].trim().to_string()
    }
}

#[derive(PartialEq, Eq)]
struct CursorExportCacheKey {
    scope: String,
    subject: String,
    since: String,
    until: String,
}

struct CursorExportSession {
    scope: String,
    subject: String,
    user_id: String,
    cookie: String,
}

impl CursorExportSession {
    fn load(plugin_id: &str, account: Option<&CursorExportAccount>) -> Result<Self> {
        let db_path = account.is_none().then(|| resolve_state_db_for_plugin(plugin_id)).flatten();
        let access = resolve_cursor_access_token(plugin_id, db_path.as_ref(), account)?;
        let payload = decode_jwt_payload(&access).context("invalid JWT access token")?;
        let subject = payload.sub.context("JWT missing sub")?;
        let user_id = user_id_from_sub(&subject);
        if user_id.is_empty() { bail!("JWT has an empty user ID"); }
        let cookie = format!("WorkosCursorSessionToken={user_id}%3A%3A{access}");
        Ok(Self {
            scope: account.map(|a| a.instance_id.as_str()).unwrap_or(plugin_id).to_owned(),
            subject,
            user_id,
            cookie,
        })
    }

    fn cache_key(&self, since: &str, until: &str) -> CursorExportCacheKey {
        CursorExportCacheKey {
            scope: self.scope.clone(),
            subject: self.subject.clone(),
            since: since.to_owned(),
            until: until.to_owned(),
        }
    }
}

fn needs_refresh(access_token: Option<&str>) -> bool {
    let Some(t) = access_token else {
        return true;
    };
    let Some(p) = decode_jwt_payload(t) else {
        return true;
    };
    let Some(exp) = p.exp else {
        return true;
    };
    let now_ms = Utc::now().timestamp_millis();
    exp * 1000 <= now_ms + REFRESH_BUFFER_MS
}

#[derive(Deserialize)]
struct RefreshBody {
    access_token: Option<String>,
    should_logout: Option<bool>,
}

fn refresh_access_token(refresh_token: &str) -> Result<Option<String>> {
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(30))
        .build()?;
    let resp = client
        .post(REFRESH_URL)
        .header("Content-Type", "application/json")
        .json(&json!({
            "grant_type": "refresh_token",
            "client_id": CLIENT_ID,
            "refresh_token": refresh_token,
        }))
        .send()?;

    let status = resp.status();
    let body_text = resp.text()?;
    if status == 400 || status == 401 {
        let j: serde_json::Value = serde_json::from_str(&body_text).unwrap_or(json!({}));
        if j.get("shouldLogout").and_then(|v| v.as_bool()) == Some(true) {
            bail!("Cursor session expired. Open Cursor and sign in again.");
        }
        bail!("Token refresh failed ({status}). Open Cursor and sign in again.");
    }
    if !status.is_success() {
        return Ok(None);
    }
    let body: RefreshBody = serde_json::from_str(&body_text).unwrap_or(RefreshBody {
        access_token: None,
        should_logout: None,
    });
    if body.should_logout == Some(true) {
        bail!("Cursor session expired. Open Cursor and sign in again.");
    }
    Ok(body.access_token.filter(|s| !s.trim().is_empty()))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum AuthSource {
    /// The desktop app's `state.vscdb`.
    StateDb,
    /// The plaintext `auth.json` written by `agent login` (Cursor CLI).
    CliFile,
}

#[derive(Debug, PartialEq, Eq)]
struct AuthTokens {
    access: Option<String>,
    refresh: Option<String>,
    source: AuthSource,
}

/// Tokens from the Cursor CLI's `auth.json`.
#[derive(Debug, PartialEq, Eq)]
struct CliAuth {
    access: Option<String>,
    refresh: Option<String>,
}

fn parse_cli_auth(text: &str) -> Option<CliAuth> {
    let v: serde_json::Value = serde_json::from_str(text.trim_start_matches('\u{feff}')).ok()?;
    let pick = |key: &str| {
        v.get(key)
            .and_then(|s| s.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
    };
    let (access, refresh) = (pick("accessToken"), pick("refreshToken"));
    if access.is_none() && refresh.is_none() {
        return None;
    }
    Some(CliAuth { access, refresh })
}

fn read_cli_auth_file() -> Option<CliAuth> {
    let path = crate::cursor_paths::resolve_cursor_cli_auth_file()?;
    parse_cli_auth(&std::fs::read_to_string(path).ok()?)
}

/// Pick which tokens to use. The desktop app's own tokens win when they are readable.
/// Cursor 3.2x+ keeps them encrypted in `state.vscdb`; ciphertext is not a token, so it
/// is ignored and the CLI file is used instead.
fn choose_auth_tokens(
    db_access: Option<String>,
    db_refresh: Option<String>,
    cli: Option<CliAuth>,
) -> Option<AuthTokens> {
    let readable = |v: Option<String>| {
        CursorExportAccount::non_empty(v.as_deref())
            .filter(|s| !crate::cursor_paths::is_encrypted_auth_value(s))
    };
    let (access, refresh) = (readable(db_access), readable(db_refresh));
    if access.is_some() || refresh.is_some() {
        return Some(AuthTokens { access, refresh, source: AuthSource::StateDb });
    }
    cli.map(|c| AuthTokens { access: c.access, refresh: c.refresh, source: AuthSource::CliFile })
}

const ENCRYPTED_AUTH_MESSAGE: &str = "Cursor keeps its sign-in encrypted, which QuotaBar cannot read. Run `agent login` (Cursor CLI), then try again.";

fn resolve_cursor_access_token(
    plugin_id: &str,
    db_path: Option<&PathBuf>,
    account: Option<&CursorExportAccount>,
) -> Result<String> {
    if let Some(acc) = account {
        let mut access = CursorExportAccount::non_empty(acc.credential.access_token.as_deref())
            .or_else(|| CursorExportAccount::non_empty(acc.credential.session_key.as_deref()));
        if needs_refresh(access.as_deref()) {
            if let Some(rt) = CursorExportAccount::non_empty(acc.credential.refresh_token.as_deref()) {
                if let Some(new_a) = refresh_access_token(&rt)? {
                    if let Some(ref store_path) = acc.store_path {
                        let updated = provider_accounts::update_credential_at_path(
                            store_path,
                            &acc.instance_id,
                            &acc.credential,
                            ProviderCredential {
                                access_token: Some(new_a.clone()),
                                ..Default::default()
                            },
                        )?;
                        if updated.is_none() {
                            bail!("Cursor credentials changed during refresh. Try again.");
                        }
                    }
                    access = Some(new_a);
                }
            }
        }
        return access.context(
            "No usable Cursor access token for this account. Re-authenticate the account in Settings.",
        );
    }

    let desktop = match db_path {
        Some(path) => read_desktop_auth(path)?,
        None => DesktopAuth::default(),
    };
    let db_has_ciphertext = [&desktop.access, &desktop.refresh]
        .iter()
        .any(|v| v.as_deref().is_some_and(crate::cursor_paths::is_encrypted_auth_value));
    // The CLI login is the stable app's; Nightly keeps using its own state DB only.
    let cli = (crate::cursor_paths::CursorInstall::from_plugin_id(plugin_id)
        == Some(crate::cursor_paths::CursorInstall::Stable))
    .then(read_cli_auth_file)
    .flatten();

    let Some(auth) = choose_auth_tokens(desktop.access.clone(), desktop.refresh.clone(), cli) else {
        if db_has_ciphertext {
            bail!("{ENCRYPTED_AUTH_MESSAGE}");
        }
        if let Some(p) = db_path {
            bail!(
                "No Cursor auth in {}. Sign in via the Cursor app (tokens stored in state.vscdb).",
                p.display()
            );
        }
        bail!(
            "Cursor state.vscdb not found for {plugin_id}. Install Cursor or Cursor Nightly and sign in."
        );
    };
    let AuthTokens { mut access, refresh, source } = auth;

    if needs_refresh(access.as_deref()) {
        if let Some(ref rt) = refresh {
            // Only write a refreshed token back into the DB it came from; never into
            // Cursor's encrypted store, and never over the CLI's own file.
            if let Some(new_a) = refresh_access_token(rt)? {
                if source == AuthSource::StateDb && !db_has_ciphertext {
                    if let Some(path) = db_path {
                        match persist_desktop_access(path, &desktop, &new_a) {
                            Ok(true) => {}
                            Ok(false) => bail!("Cursor credentials changed during refresh. Try again."),
                            Err(error) => log::warn!("Could not save the refreshed desktop sign-in: {error}"),
                        }
                    }
                }
                access = Some(new_a);
            }
        }
    }

    access.context("No usable Cursor access token. Open Cursor and sign in again.")
}

#[cfg(test)]
mod auth_selection_tests {
    use super::*;

    const CIPHERTEXT: &str = "cursor-safe-storage:v1:AAAA";

    fn s(v: &str) -> Option<String> {
        Some(v.to_string())
    }

    fn cli(access: &str, refresh: &str) -> Option<CliAuth> {
        Some(CliAuth { access: s(access), refresh: s(refresh) })
    }

    #[test]
    fn readable_state_db_tokens_win_over_cli_file() {
        let got = choose_auth_tokens(s("db-access"), s("db-refresh"), cli("cli-a", "cli-r")).unwrap();
        assert_eq!(got.source, AuthSource::StateDb);
        assert_eq!(got.access.as_deref(), Some("db-access"));
    }

    #[test]
    fn encrypted_state_db_tokens_are_ignored_in_favor_of_cli_file() {
        let got = choose_auth_tokens(s(CIPHERTEXT), s(CIPHERTEXT), cli("cli-a", "cli-r")).unwrap();
        assert_eq!(got.source, AuthSource::CliFile);
        assert_eq!(got.access.as_deref(), Some("cli-a"));
        assert_eq!(got.refresh.as_deref(), Some("cli-r"));
    }

    #[test]
    fn ciphertext_is_never_returned_as_a_token() {
        // Nothing readable anywhere: no tokens at all, rather than ciphertext sent as a token.
        assert_eq!(choose_auth_tokens(s(CIPHERTEXT), s(CIPHERTEXT), None), None);
        // A readable refresh token survives next to an encrypted access token.
        let got = choose_auth_tokens(s(CIPHERTEXT), s("db-refresh"), None).unwrap();
        assert_eq!((got.access, got.refresh.as_deref()), (None, Some("db-refresh")));
    }

    #[test]
    fn no_state_db_tokens_falls_back_to_cli_file() {
        let got = choose_auth_tokens(None, None, cli("cli-a", "cli-r")).unwrap();
        assert_eq!(got.source, AuthSource::CliFile);
        assert_eq!(choose_auth_tokens(None, None, None), None);
    }

    #[test]
    fn parses_cli_auth_file() {
        let ok = parse_cli_auth(r#"{"accessToken":" a ","refreshToken":"r"}"#).unwrap();
        assert_eq!((ok.access.as_deref(), ok.refresh.as_deref()), (Some("a"), Some("r")));
        // A BOM from some editors must not break parsing.
        assert!(parse_cli_auth("\u{feff}{\"accessToken\":\"a\"}").is_some());
        assert!(parse_cli_auth(r#"{"accessToken":"","refreshToken":"  "}"#).is_none());
        assert!(parse_cli_auth(r#"{"other":1}"#).is_none());
        assert!(parse_cli_auth("not json").is_none());
    }

    #[test]
    fn multi_account_override_uses_account_jwt_without_touching_state_db() {
        // Non-expiring JWT payload: {"sub":"auth0|user_work","exp":9999999999}
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhdXRoMHx1c2VyX3dvcmsiLCJleHAiOjk5OTk5OTk5OTl9.sig";
        let account = CursorExportAccount {
            instance_id: "cursor:work".to_string(),
            credential: ProviderCredential { access_token: Some(jwt.to_string()), ..Default::default() },
            store_path: None,
        };
        let resolved = resolve_cursor_access_token("cursor", None, Some(&account))
            .expect("multi-account access token");
        assert_eq!(resolved, jwt);
    }

    #[test]
    fn multi_account_without_tokens_does_not_leak_default_auth() {
        let empty = CursorExportAccount {
            instance_id: "cursor:empty".to_string(),
            credential: ProviderCredential::default(),
            store_path: None,
        };
        let err = resolve_cursor_access_token("cursor", None, Some(&empty)).unwrap_err();
        assert!(err.to_string().contains("Re-authenticate"));
    }

    #[test]
    fn native_spend_export_reads_desktop_access_token_stored_as_blob() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("state.vscdb");
        let db = Connection::open(&path).unwrap();
        db.execute_batch("CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value BLOB)").unwrap();
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhdXRoMHx1c2VyX3dvcmsiLCJleHAiOjk5OTk5OTk5OTl9.sig";
        db.execute("INSERT INTO ItemTable VALUES (?1, ?2)", rusqlite::params![ACCESS_KEY, jwt.as_bytes()]).unwrap();

        let access = resolve_cursor_access_token("cursor-nightly", Some(&path), None).unwrap();
        assert_eq!(access, jwt);
    }

    #[test]
    fn native_export_cannot_persist_a_refresh_for_a_superseded_login() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("state.vscdb");
        let db = Connection::open(&path).unwrap();
        db.execute_batch("CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value BLOB)").unwrap();
        let save_login = |access: &str, refresh: &str| {
            db.execute("INSERT OR REPLACE INTO ItemTable VALUES (?1, ?2), (?3, ?4)",
                rusqlite::params![ACCESS_KEY, access.as_bytes(), REFRESH_KEY, refresh.as_bytes()]).unwrap();
        };
        save_login("old-access", "old-refresh");
        let previous = read_desktop_auth(&path).unwrap();
        save_login("new-access", "new-refresh");

        assert!(!persist_desktop_access(&path, &previous, "old-rotated").unwrap());
        let current = read_desktop_auth(&path).unwrap();
        assert_eq!(current.access.as_deref(), Some("new-access"));
        assert!(persist_desktop_access(&path, &current, "new-rotated").unwrap());
        assert_eq!(read_desktop_auth(&path).unwrap().access.as_deref(), Some("new-rotated"));
    }

    #[test]
    fn month_to_date_cannot_use_old_cached_account_after_sign_out() {
        let (since, until) = month_to_date_range_local().unwrap();
        let account = CursorExportAccount {
            instance_id: "cursor:switched-session-fixture".into(),
            credential: ProviderCredential::default(),
            store_path: None,
        };
        let key = CursorExportCacheKey {
            scope: account.instance_id.clone(),
            subject: "auth0|previous-user".into(),
            since: since.clone(),
            until: until.clone(),
        };
        *MTD_CACHE.lock().unwrap() = Some((key, Instant::now(), CursorMtdTotals {
            total_tokens: 800,
            input_tokens: 700,
            output_tokens: 100,
            cost_usd: 2.0,
            since,
            until,
            source: UsageSource::Csv,
        }));
        let result = fetch_cursor_month_to_date_totals_for_account("cursor", Some(&account));
        MTD_CACHE.lock().unwrap().take();

        assert!(result.is_none(), "the signed-out instance still received the prior account's totals");
    }

    #[test]
    fn usage_export_cache_changes_identity_when_the_same_card_changes_accounts() {
        let key = |subject: &str, expiry| {
            let payload = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(
                json!({ "sub": subject, "exp": expiry }).to_string()
            );
            let mut account = CursorExportAccount {
                instance_id: "cursor:stable-card".into(),
                credential: ProviderCredential::default(),
                store_path: None,
            };
            account.credential.access_token = Some(format!("header.{payload}.signature"));
            CursorExportSession::load("cursor", Some(&account)).unwrap().cache_key("20260601", "20260615")
        };
        let original = key("auth0|user_a", 9_999_999_999_i64);
        assert!(original == key("auth0|user_a", 9_999_999_998_i64));
        assert!(original != key("auth0|user_b", 9_999_999_999_i64));
    }
}

pub fn download_cursor_usage_csv(start_ms: i64, end_ms: i64) -> Result<String> {
    download_cursor_usage_csv_for_plugin("cursor", start_ms, end_ms)
}

pub fn download_cursor_usage_csv_for_plugin(
    plugin_id: &str,
    start_ms: i64,
    end_ms: i64,
) -> Result<String> {
    download_cursor_usage_csv_for_plugin_with_account(plugin_id, None, start_ms, end_ms)
}

pub fn download_cursor_usage_csv_for_plugin_with_account(
    plugin_id: &str,
    account: Option<&CursorExportAccount>,
    start_ms: i64,
    end_ms: i64,
) -> Result<String> {
    let session = CursorExportSession::load(plugin_id, account)?;
    download_csv(&session, start_ms, end_ms)
}

fn download_csv(session: &CursorExportSession, start_ms: i64, end_ms: i64) -> Result<String> {
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(20))
        .build()?;

    let url = format!(
        "{EXPORT_URL}?startDate={}&endDate={}&strategy=tokens",
        start_ms, end_ms
    );
    let resp = client
        .get(&url)
        .header("Cookie", &session.cookie)
        .header("Accept", "text/csv")
        .header(
            "User-Agent",
            "Mozilla/5.0 (compatible; quotabar-cli usage-stats)",
        )
        .send()?;

    if resp.status() == 401 || resp.status() == 403 {
        bail!("Cursor export returned {} — auth may have expired. Open Cursor and retry.", resp.status());
    }
    if !resp.status().is_success() {
        bail!("Cursor export failed: HTTP {}", resp.status());
    }
    Ok(resp.text()?)
}

fn fetch_csv_cached(
    session: &CursorExportSession,
    since: &str,
    until: &str,
) -> Result<String> {
    let cache_key = session.cache_key(since, until);
    if let Ok(guard) = CSV_RANGE_CACHE.lock() {
        if let Some((key, at, text)) = guard.as_ref() {
            if key == &cache_key && at.elapsed() < MTD_CACHE_TTL {
                return Ok(text.clone());
            }
        }
    }
    let (start_ms, end_ms) = to_epoch_range_ms(since, until)?;
    let text = download_csv(session, start_ms, end_ms)?;
    if let Ok(mut guard) = CSV_RANGE_CACHE.lock() {
        *guard = Some((cache_key, Instant::now(), text.clone()));
    }
    Ok(text)
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
struct CursorHistoryTokens {
    #[serde(default)]
    input: u64,
    #[serde(default)]
    cache_write: u64,
    #[serde(default)]
    cache_read: u64,
    #[serde(default)]
    output: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CursorHistoryDay {
    models: HashMap<String, CursorHistoryTokens>,
    #[serde(default)]
    is_complete: bool,
}

impl CursorHistoryDay {
    fn add(&mut self, model: String, t: CursorHistoryTokens) {
        let entry = self.models.entry(model).or_default();
        entry.input += t.input;
        entry.cache_write += t.cache_write;
        entry.cache_read += t.cache_read;
        entry.output += t.output;
    }
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CursorHistoryStoreFile {
    schema_version: u32,
    user_id: String,
    days: HashMap<String, CursorHistoryDay>,
}

const HISTORY_STORE_SCHEMA_VERSION: u32 = 3;

fn cursor_history_store_path(user_id: &str) -> Option<PathBuf> {
    let base = dirs::data_local_dir().or_else(|| dirs::home_dir().map(|h| h.join(".local/share")))?;
    let safe_id: String = user_id
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '_' })
        .collect();
    Some(
        base.join("com.tverma101.quotabar")
            .join("cursor-usage-history")
            .join(format!("{safe_id}.json")),
    )
}

fn load_cursor_history_store(user_id: &str) -> HashMap<String, CursorHistoryDay> {
    let Some(path) = cursor_history_store_path(user_id) else {
        return HashMap::new();
    };
    load_cursor_history_file(&path, user_id)
}

fn load_cursor_history_file(path: &Path, user_id: &str) -> HashMap<String, CursorHistoryDay> {
    match read_cursor_history_file(path, user_id) {
        Ok(days) => days,
        Err(error) => {
            log::warn!("Could not read Grok Build's saved usage history: {error}");
            HashMap::new()
        }
    }
}

fn read_cursor_history_file(path: &Path, user_id: &str) -> Result<HashMap<String, CursorHistoryDay>> {
    let bytes = match std::fs::read(path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(HashMap::new()),
        Err(error) => return Err(error.into()),
    };
    let mut file = serde_json::from_slice::<CursorHistoryStoreFile>(&bytes)?;
    if file.user_id != user_id || !(2..=HISTORY_STORE_SCHEMA_VERSION).contains(&file.schema_version) {
        bail!("Grok Build's saved usage history uses an unsupported schema or belongs to a different account");
    }
    // Older files could mark days complete after dropping malformed events. Keep their cached
    // observations while requiring a complete export before treating those days as authoritative.
    if file.schema_version == 2 {
        for day in file.days.values_mut() { day.is_complete = false; }
    }
    Ok(file.days)
}

fn save_cursor_history_store(user_id: &str, days: HashMap<String, CursorHistoryDay>) -> Result<()> {
    let Some(path) = cursor_history_store_path(user_id) else {
        bail!("Grok Build usage history directory is unavailable");
    };
    save_cursor_history_file(&path, user_id, days)
}

fn save_cursor_history_file(path: &Path, user_id: &str, days: HashMap<String, CursorHistoryDay>) -> Result<()> {
    let directory = path.parent().context("Grok Build usage history directory is unavailable")?;
    std::fs::create_dir_all(directory)?;
    let lock = OpenOptions::new().read(true).write(true).create(true).truncate(false)
        .open(path.with_extension("lock"))?;
    lock.lock()?;
    let mut saved = read_cursor_history_file(path, user_id)?;
    // Merge only days fetched by this writer. A completed day cannot be replaced by an in-progress
    // response from a writer that started before midnight.
    for (key, day) in days {
        if !day.is_complete && saved.get(&key).is_some_and(|earlier| earlier.is_complete) {
            continue;
        }
        saved.insert(key, day);
    }
    let file = CursorHistoryStoreFile {
        schema_version: HISTORY_STORE_SCHEMA_VERSION,
        user_id: user_id.to_string(),
        days: saved,
    };
    let mut output = tempfile::NamedTempFile::new_in(directory)?;
    serde_json::to_writer(&mut output, &file)?;
    output.flush()?;
    output.persist(path)?;
    Ok(())
}

#[derive(Debug, Clone)]
pub(crate) struct ParsedUsageEvent {
    pub timestamp_ms: i64,
    pub model: String,
    pub input_no_cache: u64,
    pub input_cache_write: u64,
    pub cache_read: u64,
    pub output_tokens: u64,
}

pub(crate) struct ParsedUsageEventsPage {
    pub events: Vec<ParsedUsageEvent>,
    pub total_count: usize,
    pub rejected_count: usize,
}

fn parse_non_neg_u64(v: Option<&Value>) -> Option<u64> {
    match v {
        None | Some(Value::Null) => Some(0),
        Some(Value::Number(n)) => n.as_u64(),
        _ => None,
    }
}

fn parse_timestamp_ms(v: Option<&Value>) -> Option<i64> {
    match v {
        Some(Value::String(s)) => s.trim().parse::<i64>().ok().filter(|&ms| ms >= 0),
        Some(Value::Number(n)) => n.as_i64().filter(|&ms| ms >= 0),
        _ => None,
    }
}

pub(crate) fn parse_usage_events_page(body: &[u8]) -> Result<ParsedUsageEventsPage> {
    let v: Value = serde_json::from_slice(body).context("invalid usage events JSON")?;
    let obj = v.as_object().context("usage events root not object")?;
    let total_count = obj
        .get("totalUsageEventsCount")
        .and_then(|n| n.as_u64())
        .context("missing totalUsageEventsCount")? as usize;
    let raw_events = obj
        .get("usageEventsDisplay")
        .and_then(|a| a.as_array())
        .context("missing usageEventsDisplay")?;

    let mut events = Vec::with_capacity(raw_events.len());
    let mut rejected_count = 0usize;
    for raw in raw_events {
        let Some(ev) = raw.as_object() else {
            rejected_count += 1;
            continue;
        };
        let Some(timestamp_ms) = parse_timestamp_ms(ev.get("timestamp")) else {
            rejected_count += 1;
            continue;
        };
        let Some(model) = ev.get("model").and_then(|m| m.as_str()).map(str::trim) else {
            rejected_count += 1;
            continue;
        };
        let (input_no_cache, input_cache_write, cache_read, output_tokens) = match ev.get("tokenUsage") {
            None | Some(Value::Null) => (0, 0, 0, 0),
            Some(Value::Object(tu)) => {
                let (Some(inp), Some(out), Some(cw), Some(cr)) = (
                    parse_non_neg_u64(tu.get("inputTokens")),
                    parse_non_neg_u64(tu.get("outputTokens")),
                    parse_non_neg_u64(tu.get("cacheWriteTokens")),
                    parse_non_neg_u64(tu.get("cacheReadTokens")),
                ) else {
                    rejected_count += 1;
                    continue;
                };
                (inp, cw, cr, out)
            }
            _ => {
                rejected_count += 1;
                continue;
            }
        };
        events.push(ParsedUsageEvent {
            timestamp_ms,
            model: model.to_string(),
            input_no_cache,
            input_cache_write,
            cache_read,
            output_tokens,
        });
    }
    Ok(ParsedUsageEventsPage {
        events,
        total_count,
        rejected_count,
    })
}

fn fetch_usage_events_day(
    client: &reqwest::blocking::Client,
    cookie: &str,
    day_key: &str,
    start_ms: i64,
    end_ms: i64,
    is_complete: bool,
) -> Result<CursorHistoryDay> {
    read_usage_events_day(day_key, start_ms, end_ms, is_complete, |page| {
        let resp = client
            .post(USAGE_EVENTS_URL)
            .header("Cookie", cookie)
            .header("Content-Type", "application/json")
            .header("Origin", "https://cursor.com")
            .json(&json!({
                "startDate": start_ms.to_string(),
                "endDate": end_ms.to_string(),
                "page": page,
                "pageSize": USAGE_EVENTS_PAGE_SIZE,
            }))
            .send()?;
        if !resp.status().is_success() {
            bail!("usage events HTTP {}", resp.status());
        }
        parse_usage_events_page(&resp.bytes()?)
    })
}

fn read_usage_events_day(
    day_key: &str,
    start_ms: i64,
    end_ms: i64,
    is_complete: bool,
    mut read_page: impl FnMut(usize) -> Result<ParsedUsageEventsPage>,
) -> Result<CursorHistoryDay> {
    let mut page = 1usize;
    let mut expected_total: Option<usize> = None;
    let mut received_count = 0usize;
    let mut day = CursorHistoryDay {
        models: HashMap::new(),
        is_complete,
    };

    loop {
        let parsed = read_page(page)?;
        if parsed.rejected_count > 0 {
            bail!("Incomplete Grok Build usage export: {} events could not be read", parsed.rejected_count);
        }
        if let Some(exp) = expected_total {
            if parsed.total_count != exp {
                bail!("incomplete pages: totalCount changed mid-day");
            }
        }
        expected_total = Some(parsed.total_count);
        let page_count = parsed.events.len();
        received_count += page_count;

        if parsed.total_count == 0 {
            if page_count == 0 {
                return Ok(day);
            }
            bail!("incomplete pages: non-empty page when totalCount == 0");
        }
        if page_count == 0 && received_count < parsed.total_count {
            bail!("incomplete pages: empty page before totalCount");
        }
        for ev in parsed.events {
            let Some(dt) = DateTime::<Utc>::from_timestamp_millis(ev.timestamp_ms) else {
                bail!("invalid event timestamp");
            };
            let local = dt.with_timezone(&Local);
            let ev_day = format!("{:04}-{:02}-{:02}", local.year(), local.month(), local.day());
            if ev_day != day_key || ev.timestamp_ms < start_ms || ev.timestamp_ms > end_ms {
                bail!("event outside requested day window");
            }
            if ev.model.is_empty() {
                if ev.input_no_cache == 0 && ev.input_cache_write == 0 && ev.cache_read == 0 && ev.output_tokens == 0 {
                    continue;
                }
                bail!("Incomplete Grok Build usage export: an event with tokens has no model");
            }
            day.add(
                ev.model,
                CursorHistoryTokens {
                    input: ev.input_no_cache,
                    cache_write: ev.input_cache_write,
                    cache_read: ev.cache_read,
                    output: ev.output_tokens,
                },
            );
        }
        if received_count == parsed.total_count {
            return Ok(day);
        }
        if received_count > parsed.total_count {
            bail!("incomplete pages: received > totalCount");
        }
        page += 1;
    }
}

fn cursor_history_day_ready_to_publish(
    date: NaiveDate,
    today: NaiveDate,
    day: Option<&CursorHistoryDay>,
) -> bool {
    day.is_some_and(|d| date >= today || d.is_complete)
}

fn fetch_cursor_usage_rows_via_events(
    session: &CursorExportSession,
    since: &str,
    until: &str,
) -> Result<Vec<CsvUsageRow>> {
    let start_date = parse_yyyymmdd(since)?;
    let end_date = parse_yyyymmdd(until)?;

    let now_local = Local::now();
    let today_date = now_local.date_naive();
    let yesterday_date = today_date - chrono::Duration::days(1);

    let mut cached = load_cursor_history_store(&session.user_id);
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()?;

    let mut dates = Vec::new();
    let mut cur = end_date;
    while cur >= start_date {
        dates.push(cur);
        let Some(prev) = cur.pred_opt() else { break };
        cur = prev;
    }

    let deadline = Instant::now() + SPEND_HISTORY_BUDGET;
    let mut updated = HashMap::new();

    for date in &dates {
        let day_key = date.format("%Y-%m-%d").to_string();
        let force_refresh = *date >= yesterday_date;
        let needs_fetch = force_refresh
            || cached
                .get(&day_key)
                .map(|d| !d.is_complete)
                .unwrap_or(true);
        if !needs_fetch {
            continue;
        }
        if Instant::now() >= deadline {
            break;
        }
        let next_date = date.succ_opt().context("invalid next date")?;
        let start_ms = local_day_start(*date).timestamp_millis();
        let next_ms = local_day_start(next_date).timestamp_millis();
        let now_ms = now_local.timestamp_millis();
        let is_complete = next_ms <= now_ms;
        let end_ms = next_ms.min(now_ms) - 1;
        if end_ms < start_ms {
            cached.insert(
                day_key,
                CursorHistoryDay {
                    models: HashMap::new(),
                    is_complete,
                },
            );
            continue;
        }
        if let Ok(day_data) =
            fetch_usage_events_day(&client, &session.cookie, &day_key, start_ms, end_ms, is_complete)
        {
            cached.insert(day_key.clone(), day_data.clone());
            updated.insert(day_key, day_data);
        }
    }

    if !updated.is_empty() {
        if let Err(error) = save_cursor_history_store(&session.user_id, updated) {
            log::warn!("Could not save Grok Build's usage history: {error}");
        }
    }

    // Upstream #1373: only publish once every requested day is present.
    // Past days must be complete so a failed yesterday refetch falls back to CSV
    // instead of keeping the in-progress snapshot from when that day was still today.
    for date in &dates {
        let day_key = date.format("%Y-%m-%d").to_string();
        if !cursor_history_day_ready_to_publish(*date, today_date, cached.get(&day_key)) {
            bail!("usage history backfill incomplete for window {since}-{until}");
        }
    }

    let pricing = default_pricing();
    let mut rows = Vec::new();
    for date in dates.into_iter().rev() {
        let day_key = date.format("%Y-%m-%d").to_string();
        let Some(day) = cached.get(&day_key) else {
            continue;
        };
        for (model, tok) in &day.models {
            let sum_tokens = tok.input + tok.cache_write + tok.cache_read + tok.output;
            if sum_tokens == 0 {
                continue;
            }
            let tb = TokenBreakdown {
                input: tok.input.min(i32::MAX as u64) as i32,
                cache_write5m: tok.cache_write.min(i32::MAX as u64) as i32,
                cache_write1h: 0,
                cache_read: tok.cache_read.min(i32::MAX as u64) as i32,
                output: tok.output.min(i32::MAX as u64) as i32,
                is_fast: false,
            };
            let cost_usd = pricing
                .resolve(model)
                .map(|r| r.cost_dollars_with_options(&tb, false))
                .unwrap_or(0.0);
            rows.push(CsvUsageRow {
                day_key: day_key.clone(),
                model: model.clone(),
                input_cache_write: tok.cache_write,
                input_no_cache: tok.input,
                cache_read: tok.cache_read,
                output_tokens: tok.output,
                total_tokens: sum_tokens,
                cost_usd,
            });
        }
    }
    Ok(rows)
}

/// Where a set of Cursor usage rows came from. Callers that show a dollar figure
/// need this: only `Csv` carries what Cursor actually billed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum UsageSource {
    /// Dashboard billing CSV: the `Cost` column is the amount Cursor charged.
    Csv,
    /// Per-event token counts priced locally from the bundled price table: a
    /// list-price estimate, which can be non-zero for usage the plan covers.
    Events,
}

/// Events win when they load; any failure falls back to the CSV.
fn pick_usage_rows(
    events: Result<Vec<CsvUsageRow>>,
    csv: impl FnOnce() -> Result<Vec<CsvUsageRow>>,
) -> Result<(Vec<CsvUsageRow>, UsageSource)> {
    if let Ok(rows) = events {
        return Ok((rows, UsageSource::Events));
    }
    csv().map(|rows| (rows, UsageSource::Csv))
}

fn load_cursor_usage_rows_with_events_fallback(
    session: &CursorExportSession,
    since: &str,
    until: &str,
) -> Result<(Vec<CsvUsageRow>, UsageSource)> {
    pick_usage_rows(
        fetch_cursor_usage_rows_via_events(session, since, until),
        || {
            let csv_text = fetch_csv_cached(session, since, until)?;
            parse_usage_csv(&csv_text, since, until)
        },
    )
}

fn row_agg_to_json(key: String, a: &RowAgg) -> UsageStatsRowJson {
    UsageStatsRowJson {
        key,
        input: a.input_no_cache,
        output: a.output,
        cache_write: a.input_cache_write,
        cache_hit: a.cache_read,
        total_tokens: a.total_tokens,
        cost_usd: a.cost_usd,
    }
}

fn sorted_stats_rows(m: &HashMap<String, RowAgg>) -> Vec<UsageStatsRowJson> {
    let mut entries: Vec<_> = m
        .iter()
        .map(|(k, a)| row_agg_to_json(k.clone(), a))
        .collect();
    entries.sort_by(|a, b| {
        b.cost_usd
            .partial_cmp(&a.cost_usd)
            .unwrap_or(std::cmp::Ordering::Equal)
    });
    entries
}

/// Usage stats for a date range (same data as CLI `usage-stats`).
pub fn query_usage_stats(
    plugin_id: &str,
    since: Option<&str>,
    until: Option<&str>,
    group: &str,
) -> Result<UsageStatsPayload> {
    query_usage_stats_for_account(plugin_id, None, since, until, group)
}

pub fn query_usage_stats_for_account(
    plugin_id: &str,
    account: Option<&CursorExportAccount>,
    since: Option<&str>,
    until: Option<&str>,
    group: &str,
) -> Result<UsageStatsPayload> {
    let (since, until) = if since.is_none() && until.is_none() {
        month_to_date_range_local()?
    } else {
        resolve_date_range(since, until)?
    };
    let group = group.to_lowercase();
    if group != "model" && group != "provider" {
        bail!("group must be 'model' or 'provider'");
    }

    let session = CursorExportSession::load(plugin_id, account)?;
    let (rows, _source) = load_cursor_usage_rows_with_events_fallback(&session, &since, &until)?;
    let map = if group == "model" {
        aggregate_by_model(&rows)
    } else {
        aggregate_by_provider(&rows)
    };
    let stats_rows = sorted_stats_rows(&map);
    let totals_agg = sum_csv_rows(&rows);
    let totals = row_agg_to_json("total".into(), &totals_agg);

    Ok(UsageStatsPayload {
        since,
        until,
        group,
        rows: stats_rows,
        totals,
    })
}

/// JSON for plugin host API (`cursorUsageExport.queryStats`).
pub fn query_usage_stats_host_json(opts_json: &str) -> String {
    query_usage_stats_host_json_for_account(opts_json, None)
}

pub fn query_usage_stats_host_json_for_account(
    opts_json: &str,
    account: Option<&CursorExportAccount>,
) -> String {
    let plugin_id = plugin_id_from_opts_json(opts_json);
    let since = serde_json::from_str::<serde_json::Value>(opts_json)
        .ok()
        .and_then(|v| v.get("since").and_then(|s| s.as_str()).map(str::to_string));
    let until = serde_json::from_str::<serde_json::Value>(opts_json)
        .ok()
        .and_then(|v| v.get("until").and_then(|s| s.as_str()).map(str::to_string));
    let group = serde_json::from_str::<serde_json::Value>(opts_json)
        .ok()
        .and_then(|v| v.get("group").and_then(|s| s.as_str()).map(str::to_string))
        .unwrap_or_else(|| "model".into());

    match query_usage_stats_for_account(
        &plugin_id,
        account,
        since.as_deref(),
        until.as_deref(),
        &group,
    ) {
        Ok(data) => serde_json::json!({ "status": "ok", "data": data }).to_string(),
        Err(e) => serde_json::json!({
            "status": "error",
            "message": e.to_string()
        })
        .to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn export_window_includes_the_last_millisecond_of_the_last_day() {
        let (_, end) = to_epoch_range_ms("20260901", "20260907").unwrap();
        let last = DateTime::<Utc>::from_timestamp_millis(end).unwrap().with_timezone(&Local);
        assert_eq!(last.format("%Y-%m-%d %H:%M:%S%.3f").to_string(), "2026-09-07 23:59:59.999");
    }

    #[test]
    fn monthly_summary_includes_cache_reads_and_writes_in_input_tokens() {
        let rows = [CsvUsageRow {
            day_key: "2026-09-01".into(),
            model: "fixture".into(),
            input_cache_write: 20,
            input_no_cache: 100,
            cache_read: 800,
            output_tokens: 30,
            total_tokens: 950,
            cost_usd: 1.0,
        }];
        let totals = summarize_month(&rows, "20260901".into(), "20260907".into(), UsageSource::Csv);
        assert_eq!((totals.input_tokens, totals.output_tokens, totals.total_tokens), (920, 30, 950));
    }

    #[test]
    fn export_window_keeps_days_where_local_midnight_is_skipped() {
        let (start, _) = to_epoch_range_ms("20260906", "20260906").unwrap();
        let date = NaiveDate::from_ymd_opt(2026, 9, 6).unwrap();
        assert_eq!(start, crate::log_usage_types::local_day_start(date).timestamp_millis());
        assert_eq!(DateTime::<Utc>::from_timestamp_millis(start).unwrap().with_timezone(&Local).date_naive(), date);
    }

    #[test]
    fn parse_tiny_csv() {
        let csv = r#"Date,Kind,Model,Max Mode,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output Tokens,Total Tokens,Cost
2026-03-01T12:00:00Z,Usage,gpt-5,No,100,200,300,400,1000,$1.50
"#;
        let rows = parse_usage_csv(csv, "20260301", "20260331").unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].model, "gpt-5");
        assert_eq!(rows[0].input_no_cache, 200);
        assert_eq!(rows[0].input_cache_write, 100);
        assert_eq!(rows[0].cache_read, 300);
        assert_eq!(rows[0].output_tokens, 400);
        assert!((rows[0].cost_usd - 1.5).abs() < 0.001);
    }

    #[test]
    fn cursor_export_rejects_invalid_accounting_without_changing_valid_grouped_counts() {
        let export = |total: &str, cost: &str| format!(
            "Date,Model,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output Tokens,Total Tokens,Cost\n\
             2026-03-01,gpt-5,0,1200,0,34,\"{total}\",{cost}\n"
        );
        let valid = parse_usage_csv(&export("1,234", "$1.20"), "20260301", "20260331").unwrap();
        assert_eq!(valid[0].total_tokens, 1_234);

        for (tokens, cost) in [("-125", "$1.20"), ("12.5", "$1.20"), ("1,23", "$1.20"), ("1234", "NaN")] {
            assert!(parse_usage_csv(&export(tokens, cost), "20260301", "20260331").is_err());
        }
    }

    #[test]
    fn cursor_event_cache_writers_keep_each_others_completed_days() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("usage.json");
        let fixture_user = "fixture-user";
        let mut one = load_cursor_history_file(&path, fixture_user);
        let mut two = load_cursor_history_file(&path, fixture_user);
        one.insert("2026-03-01".into(), CursorHistoryDay { is_complete: true, models: HashMap::new() });
        two.insert("2026-03-02".into(), CursorHistoryDay { is_complete: true, models: HashMap::new() });
        save_cursor_history_file(&path, fixture_user, one).unwrap();
        save_cursor_history_file(&path, fixture_user, two).unwrap();

        let reopened = load_cursor_history_file(&path, fixture_user);
        assert_eq!(reopened.len(), 2);
        assert!(reopened.values().all(|day| day.is_complete));
    }

    #[test]
    fn rejected_events_cannot_mark_a_grok_build_day_complete() {
        let date = Local::now().date_naive();
        let start = date.and_hms_opt(0, 0, 0).unwrap().and_local_timezone(Local).earliest().unwrap();
        let day_key = date.to_string();
        let ts = start.timestamp_millis() + 60_000;
        let valid = json!({"timestamp": ts, "model": "gpt-5", "tokenUsage": {"inputTokens": 100}});
        let invalid = json!({"timestamp": ts, "model": "gpt-5", "tokenUsage": {"inputTokens": -1}});
        let response = json!({"totalUsageEventsCount": 2, "usageEventsDisplay": [valid, invalid]});
        let result = read_usage_events_day(&day_key, start.timestamp_millis(), ts + 1, true, |_| {
            parse_usage_events_page(&response.to_string().into_bytes())
        });
        assert!(result.is_err(), "A complete day cannot omit a rejected event");
    }

    #[test]
    fn aggregate_by_day_sums_cost() {
        let csv = r#"Date,Kind,Model,Max Mode,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output Tokens,Total Tokens,Cost
2026-03-01,Usage,gpt-5,No,100,200,300,400,1000,$1.50
2026-03-01,Usage,claude-4,No,0,50,0,50,100,$0.25
2026-03-02,Usage,gpt-5,No,0,10,0,10,20,$0.10
"#;
        let rows = parse_usage_csv(csv, "20260301", "20260331").unwrap();
        let by_day = aggregate_by_day(&rows);
        assert_eq!(by_day.len(), 2);
        let mar1 = by_day.get("2026-03-01").unwrap();
        assert!((mar1.cost_usd - 1.75).abs() < 0.001);
        assert_eq!(mar1.total_tokens, 1100);
    }

    #[test]
    fn usage_stats_sorts_by_cost() {
        let csv = r#"Date,Kind,Model,Max Mode,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output Tokens,Total Tokens,Cost
2026-03-01T12:00:00Z,Usage,cheap,No,0,100,0,100,200,$0.50
2026-03-01T12:00:00Z,Usage,pricey,No,0,100,0,100,200,$2.00
"#;
        let rows = parse_usage_csv(csv, "20260301", "20260331").unwrap();
        let by_model = aggregate_by_model(&rows);
        let stats = sorted_stats_rows(&by_model);
        assert_eq!(stats[0].key, "pricey");
        assert!(stats[0].cost_usd > stats[1].cost_usd);
    }

    #[test]
    fn parses_usage_events_page_and_counts_rejected_rows() {
        let payload = serde_json::json!({
            "totalUsageEventsCount": 3,
            "usageEventsDisplay": [
                {
                    "timestamp": "1774947200000",
                    "model": "claude-opus-4-8",
                    "tokenUsage": {
                        "inputTokens": 1000,
                        "outputTokens": 200,
                        "cacheWriteTokens": 500,
                        "cacheReadTokens": 300
                    }
                },
                {
                    "timestamp": 1774947205000i64,
                    "model": "default",
                    "tokenUsage": null
                },
                {
                    "timestamp": "bad",
                    "model": "claude-opus-4-8"
                }
            ]
        });
        let page = parse_usage_events_page(&serde_json::to_vec(&payload).unwrap()).unwrap();
        assert_eq!(page.total_count, 3);
        assert_eq!(page.events.len(), 2);
        assert_eq!(page.rejected_count, 1);
        assert_eq!(page.events[0].model, "claude-opus-4-8");
        assert_eq!(page.events[0].input_no_cache, 1000);
        assert_eq!(page.events[0].input_cache_write, 500);
        assert_eq!(page.events[0].cache_read, 300);
        assert_eq!(page.events[0].output_tokens, 200);
        assert_eq!(page.events[1].model, "default");
        assert_eq!(page.events[1].input_no_cache, 0);
    }

    #[test]
    fn incomplete_yesterday_is_not_ready_to_publish() {
        let today = NaiveDate::from_ymd_opt(2026, 10, 19).unwrap();
        let yesterday = today - chrono::Duration::days(1);
        let older = today - chrono::Duration::days(2);
        let incomplete = CursorHistoryDay {
            models: HashMap::new(),
            is_complete: false,
        };
        let complete = CursorHistoryDay {
            models: HashMap::new(),
            is_complete: true,
        };
        assert!(!cursor_history_day_ready_to_publish(
            yesterday,
            today,
            Some(&incomplete)
        ));
        assert!(cursor_history_day_ready_to_publish(
            yesterday,
            today,
            Some(&complete)
        ));
        assert!(!cursor_history_day_ready_to_publish(
            older,
            today,
            Some(&incomplete)
        ));
        assert!(cursor_history_day_ready_to_publish(
            today,
            today,
            Some(&incomplete)
        ));
        assert!(!cursor_history_day_ready_to_publish(yesterday, today, None));
    }

    fn sample_row(cost_usd: f64) -> CsvUsageRow {
        CsvUsageRow {
            day_key: "2026-11-01".into(),
            model: "m".into(),
            input_cache_write: 0,
            input_no_cache: 10,
            cache_read: 0,
            output_tokens: 5,
            total_tokens: 15,
            cost_usd,
        }
    }

    #[test]
    fn events_win_and_are_tagged_as_events() {
        let mut csv_called = false;
        let (rows, source) = pick_usage_rows(Ok(vec![sample_row(1.0)]), || {
            csv_called = true;
            Ok(vec![sample_row(9.0)])
        })
        .unwrap();
        assert_eq!(source, UsageSource::Events);
        assert_eq!(rows.len(), 1);
        assert!((rows[0].cost_usd - 1.0).abs() < f64::EPSILON);
        assert!(!csv_called, "CSV must not be fetched when events loaded");
    }

    #[test]
    fn events_failure_falls_back_to_csv_and_is_tagged_as_csv() {
        let (rows, source) = pick_usage_rows(Err(anyhow::anyhow!("backfill incomplete")), || {
            Ok(vec![sample_row(9.0)])
        })
        .unwrap();
        assert_eq!(source, UsageSource::Csv);
        assert!((rows[0].cost_usd - 9.0).abs() < f64::EPSILON);
    }

    #[test]
    fn both_sources_failing_is_an_error() {
        let res = pick_usage_rows(Err(anyhow::anyhow!("events down")), || {
            Err(anyhow::anyhow!("csv down"))
        });
        assert!(res.is_err());
    }

    #[test]
    fn usage_source_serializes_lowercase_in_host_payloads() {
        assert_eq!(serde_json::to_string(&UsageSource::Csv).unwrap(), "\"csv\"");
        assert_eq!(
            serde_json::to_string(&UsageSource::Events).unwrap(),
            "\"events\""
        );

        let billing = DailyBilling {
            daily: vec![DailyBillingRow {
                date: "20261101".into(),
                total_tokens: 15,
                input_tokens: 10,
                output_tokens: 5,
                cost_usd: 1.0,
            }],
            source: UsageSource::Events,
        };
        let v = serde_json::to_value(&billing).unwrap();
        assert_eq!(v["source"], "events");
        assert_eq!(v["daily"][0]["costUsd"], 1.0);

        let mtd = CursorMtdTotals {
            total_tokens: 15,
            input_tokens: 10,
            output_tokens: 5,
            cost_usd: 1.0,
            since: "20261101".into(),
            until: "20261101".into(),
            source: UsageSource::Csv,
        };
        let v = serde_json::to_value(&mtd).unwrap();
        assert_eq!(v["source"], "csv");
        assert_eq!(v["costUsd"], 1.0);
    }
}
