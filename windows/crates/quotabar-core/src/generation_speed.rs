//! The desktop speed report uses the same read-only timing scanner as the macOS app.

use quotabar_engine::{
    context::CancelToken,
    generation_speed::{ScanRequest, scan_report},
};
use serde_json::{Value, json};

pub fn read_local_report(
    app_data_dir: &std::path::Path,
    now_ms: i64,
    today_ms: i64,
    yesterday_ms: i64,
    week_ms: i64,
) -> Result<Value, String> {
    let accounts = crate::provider_accounts::load_store(app_data_dir)
        .map_err(|error| format!("Read registered Codex accounts: {error}"))?;
    let codex_homes: Vec<_> = accounts
        .accounts
        .into_values()
        .filter(|account| account.base_provider_id == "codex")
        .filter_map(|account| account.codex_home)
        .collect();
    let zcode_path = dirs::home_dir()
        .map(|home| home.join(".zcode").join("cli").join("db").join("db.sqlite"))
        .ok_or_else(|| "Couldn’t find the local home directory.".to_string())?;
    let request: ScanRequest = serde_json::from_value(json!({
        "zcodePath": zcode_path,
        "codexHomes": codex_homes,
        "window": {
            "nowMs": now_ms,
            "todayMs": today_ms,
            "yesterdayMs": yesterday_ms,
            "weekMs": week_ms,
        }
    }))
    .map_err(|error| error.to_string())?;
    let report = scan_report(&request, &CancelToken::new())
        .map_err(|_| "The local timing scan was cancelled.".to_string())?;
    serde_json::to_value(report).map_err(|error| error.to_string())
}
