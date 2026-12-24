//! Redacted diagnostics for GitHub issues (no provider tokens or secrets).

use std::collections::HashSet;
use std::path::Path;

use log::warn;
use serde_json::{Value, json};
use tauri::AppHandle;
use tauri_plugin_store::StoreExt;

mod privacy;
use privacy::{
    AccountAliases, OUT_MAX_CHARS, OUT_MAX_LINES, RAW_TAIL_MAX_LINES, enabled_instance_ids,
    provider_instance_key_count, read_log_tail_redacted,
};

const PLUGIN_SETTINGS_KEY: &str = "plugins";
const LOG_LEVEL_STORE_KEY: &str = "logLevel";

/// Build JSON suitable for pasting into a GitHub issue.
pub fn build_support_bundle(app: &AppHandle) -> Result<Value, String> {
    let version = app.package_info().version.to_string();
    let os = std::env::consts::OS.to_string();
    let arch = std::env::consts::ARCH.to_string();

    let (enabled, account_slots, log_level, mut aliases) = match app.store("settings.json") {
        Ok(store) => {
            let plugins_val = store.get(PLUGIN_SETTINGS_KEY);
            let enabled = enabled_instance_ids(plugins_val.as_ref());
            let account_slots = provider_instance_key_count(plugins_val.as_ref());
            let log_level = store
                .get(LOG_LEVEL_STORE_KEY)
                .and_then(|v| v.as_str().map(String::from))
                .unwrap_or_else(|| "default".into());
            let aliases = AccountAliases::from_settings(plugins_val.as_ref(), &enabled);
            (enabled, account_slots, log_level, aliases)
        }
        Err(e) => {
            warn!("support bundle: could not open settings store: {}", e);
            (
                vec![],
                0usize,
                "default".to_string(),
                AccountAliases::default(),
            )
        }
    };

    let enabled_set: HashSet<String> = enabled.iter().cloned().collect();

    let log_path = crate::resolve_log_file_path(app)?;
    let log_tail = Path::new(&log_path)
        .exists()
        .then(|| read_log_tail_redacted(Path::new(&log_path), Some(&enabled_set), &mut aliases))
        .flatten();

    let enabled: Vec<String> = enabled.iter().map(|id| aliases.alias(id)).collect();
    let identifier = app.config().identifier.clone();
    let osd = crate::os_diagnostics::collect();

    Ok(json!({
        "app": "QuotaBar",
        "appVersion": version,
        "os": os,
        "arch": arch,
        "enabledProviderInstanceIds": enabled,
        "providerInstanceSlotCount": account_slots,
        "logLevel": log_level,
        "logPath": "[LOCAL PATH OMITTED]",
        "logTailRedacted": log_tail,
        "logTailProcessing": format!(
            "last {} raw file lines scanned; startup chatter + proxy/clipboard debug + aptabase/updater noise dropped; lines tagged [plugin:ID] for disabled accounts dropped when that list is non-empty; consecutive identical lines collapsed; newest {} lines kept; max ~{} chars",
            RAW_TAIL_MAX_LINES, OUT_MAX_LINES, OUT_MAX_CHARS
        ),
        "runtime": {
            "tauriLibrary": tauri::VERSION,
            "identifier": identifier,
            "family": osd.family,
            "distro": osd.distro,
            "kernel": osd.kernel,
        },
        "note": "get_support_bundle_json returns full JSON for advanced use; Settings → Copy log tail builds a short header plus logTailRedacted. logTailRedacted omits lines for disabled provider accounts when enabledProviderInstanceIds is non-empty (on-disk log file is unchanged). Account IDs are anonymized within the bundle; the local path is omitted. Redaction is best-effort; review the report before sharing.",
    }))
}
