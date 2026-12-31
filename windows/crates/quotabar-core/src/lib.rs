//! Shared plugin engine and path helpers for QuotaBar (Tauri app + CLI).

pub mod paths;
pub mod log_redaction;
pub mod plugin_engine;
pub mod engine_bridge;
pub mod engine_host;
pub mod chromium_cookies;
pub mod freebuff_model_catalog;
pub mod generation_speed;
pub mod google_terms;
mod provider_accounts_crypto;
pub mod provider_accounts;
pub mod codex_accounts;
pub mod proxy_config;
pub mod usage_metrics;
pub mod limits_export;
pub mod cursor_paths;
pub mod local_setup;
pub mod cursor_usage_export;
pub mod cursor_usage_logs;
pub mod claude_usage_scanner;
pub mod antigravity_proto;
pub mod antigravity_db_usage_scanner;
pub mod codex_pricing;
pub mod codex_usage_scanner;
pub mod grok_usage_scanner;
pub mod pi_usage_scanner;
mod muse_usage;
pub use quotabar_engine::customization;
pub use quotabar_engine::providers::muse_history;
mod hermes_gateway;
mod zcode_usage;
mod devin_history;
pub mod cli_usage_scanners;
pub mod log_usage_types;
pub mod model_pricing;
pub mod usage_daily;
pub mod usage_history;
pub mod usage_snapshot;

pub mod provider_customization;

#[cfg(test)]
mod customization_fixture_tests {
    #[test]
    fn windows_core_matches_shared_customization_golden_fixtures() {
        let count = crate::customization::fixtures::run_all_fixtures()
            .expect("Windows quotabar-core must pass all shared customization fixtures");
        assert!(count >= 6);
    }
}
