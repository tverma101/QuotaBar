//! Token Speed: the shared engine's local timing scan, pointed at this PC's tools.
use crate::freebuff_model_catalog::FreebuffModelCatalog;
use crate::log_usage_types::expand_tilde;
use crate::provider_accounts::{self, ProviderAccountsStore};
use quotabar_engine::context::CancelToken;
use quotabar_engine::generation_speed::{ScanRequest, scan_report};
pub use quotabar_engine::generation_speed::{custom_usage, GenerationSpeedReport, ScanWindow};
use std::io;
use std::path::Path;

/// Reads every timed response in `window` for `sources` (engine keys such as `claude`). Local files
/// only: no request is made and nothing is written to a tool's own folders.
pub fn scan(app_data_dir: &Path, window: ScanWindow, sources: Vec<String>) -> io::Result<GenerationSpeedReport> {
    let accounts = provider_accounts::load_store(app_data_dir)?;
    let request = request(codex_homes(&accounts), window, sources);
    let mut report = scan_report(&request, &CancelToken::new()).map_err(io::Error::other)?;
    apply_saved_catalog(app_data_dir, &mut report);
    Ok(report)
}

fn apply_saved_catalog(app_data_dir: &Path, report: &mut GenerationSpeedReport) {
    let catalog = FreebuffModelCatalog::load(app_data_dir);
    if !catalog.is_empty() {
        report.apply_freebuff_display_names(|model| catalog.resolve(model));
    }
}

fn request(codex_homes: Vec<String>, window: ScanWindow, sources: Vec<String>) -> ScanRequest {
    ScanRequest {
        zcode_path: expand_tilde("~/.zcode/cli/db/db.sqlite").to_string_lossy().into_owned(),
        home: None,
        codex_homes,
        window,
        request_id: None,
        include_points: true,
        packed_points: false,
        enabled_sources: Some(sources),
        capy_calls: Vec::new(),
        background: false,
    }
}

/// Homes of the Codex accounts registered in Settings, beside the default one the engine reads.
fn codex_homes(store: &ProviderAccountsStore) -> Vec<String> {
    store.accounts.values().filter_map(|account| account.codex_home.as_ref()).map(|home| home.plugin_path()).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::codex_accounts::CodexHome;
    use crate::provider_accounts::{ProviderAccount, ProviderCredential};

    #[test]
    fn reads_timing_from_registered_codex_homes() {
        let home = tempfile::tempdir().unwrap();
        let mut store = ProviderAccountsStore::default();
        assert!(codex_homes(&store).is_empty());
        let account = ProviderAccount {
            instance_id: "codex:work".into(),
            base_provider_id: "codex".into(),
            label: "Work".into(),
            credential: ProviderCredential::default(),
            codex_home: Some(CodexHome { path: home.path().to_path_buf(), account_id: "account-1".into() }),
        };
        store.accounts.insert(account.instance_id.clone(), account);
        assert_eq!(codex_homes(&store), [home.path().to_string_lossy()]);
    }

    #[test]
    fn report_keeps_the_shape_the_speed_screen_reads() {
        let home = tempfile::tempdir().unwrap();
        let window = serde_json::from_value(serde_json::json!({
            "nowMs": 4_000, "todayMs": 3_000, "yesterdayMs": 2_000, "weekMs": 1_000, "historyMs": 0
        })).unwrap();
        let request = ScanRequest {
            home: Some(home.path().to_string_lossy().into_owned()),
            ..request(Vec::new(), window, Vec::new())
        };
        let report = serde_json::to_value(scan_report(&request, &CancelToken::new()).unwrap()).unwrap();
        for source in [
            "claude",
            "codex",
            "cursor",
            "antigravity",
            "freebuff",
            "devin",
            "factory",
            "muse",
            "opencode",
            "pi",
            "zcode",
        ] {
            assert_eq!(report[source]["points"], serde_json::json!([]), "{source}");
            assert_eq!(report[source]["pointModels"], serde_json::json!([]), "{source}");
            assert!(report[source]["issue"].is_null(), "{source}");
        }
    }

    #[test]
    fn freebuff_custom_receipts_resolve_legacy_ids_without_renaming_other_bundles() {
        let home = tempfile::tempdir().unwrap();
        let app_data = tempfile::tempdir().unwrap();
        let legacy = "deepseek/deepseek-v4-flash";
        std::fs::write(
            app_data.path().join("freebuff-model-identities.json"),
            serde_json::json!({
                "fetchedAt": 0,
                "entries": [{
                    "key": "m-096e75164d",
                    "displayName": "DeepSeek V4.1 Flash Fast",
                    "legacyDigests": [crate::freebuff_model_catalog::legacy_digest(legacy)],
                }]
            })
            .to_string(),
        )
        .unwrap();
        let store_dir = home.path().join(".quotabar");
        std::fs::create_dir_all(&store_dir).unwrap();
        let conn = rusqlite::Connection::open(store_dir.join("provider-usage.sqlite3")).unwrap();
        conn.execute_batch(
            "CREATE TABLE providers(id TEXT, name TEXT);
             CREATE TABLE subscriptions(provider_id TEXT, id TEXT);
             CREATE TABLE receipts(provider_id TEXT, subscription_id TEXT, response_id TEXT,
                                   model TEXT, first_output_ms INTEGER, finished_ms INTEGER, output_tokens INTEGER);
             INSERT INTO providers VALUES ('freebuff-box3', 'Freebuff Box 3'), ('other', 'Other');
             INSERT INTO subscriptions VALUES ('freebuff-box3', 'hosted'), ('other', 'hosted');
             INSERT INTO receipts VALUES
                 ('freebuff-box3', 'hosted', 'r1', 'deepseek/deepseek-v4-flash', 2000, 4000, 160),
                 ('other', 'hosted', 'r2', 'deepseek/deepseek-v4-flash', 2000, 4000, 160);",
        )
        .unwrap();
        let window = serde_json::from_value(serde_json::json!({
            "nowMs": 4_000, "todayMs": 1_000, "yesterdayMs": 0, "weekMs": 0, "historyMs": 0
        }))
        .unwrap();
        let request = ScanRequest {
            home: Some(home.path().to_string_lossy().into_owned()),
            ..request(Vec::new(), window, Vec::new())
        };
        let mut report = scan_report(&request, &CancelToken::new()).unwrap();
        apply_saved_catalog(app_data.path(), &mut report);
        let wire = serde_json::to_value(report).unwrap();
        let providers = wire["customProviders"].as_array().unwrap();
        let freebuff = providers.iter().find(|p| p["provider"]["id"] == "freebuff-box3").unwrap();
        assert_eq!(freebuff["reading"]["modelDisplayNames"][legacy], "DeepSeek V4.1 Flash");
        assert_eq!(
            freebuff["subscriptionReadings"]["hosted"]["modelDisplayNames"][legacy],
            "DeepSeek V4.1 Flash"
        );
        assert_eq!(freebuff["reading"]["pointModels"], serde_json::json!([legacy]));
        let other = providers.iter().find(|p| p["provider"]["id"] == "other").unwrap();
        assert!(other["reading"].get("modelDisplayNames").is_none());
    }
}
