//! Refreshes a provider in the shared Rust engine and returns the output its plugin would.
//!
//! A provider's `plugin.json` and icon still describe it to the app and the CLI. Only the refresh
//! moves, and one refresh uses the engine or the plugin, never both.

#[path = "engine_bridge_action.rs"]
mod engine_bridge_action;
#[path = "engine_bridge_history.rs"]
mod engine_bridge_history;
#[path = "engine_bridge_output.rs"]
mod engine_bridge_output;

use crate::engine_host::{self, EngineHost};
use crate::plugin_engine::manifest::LoadedPlugin;
use crate::plugin_engine::runtime::{PluginOutput, probe_fault_output};
use crate::provider_accounts::{ProviderAccountContext, ProviderCredential};
use engine_bridge_history::{usage_history_payloads, usage_history_payloads_for_source};
pub use engine_bridge_output::plugin_output;
pub(crate) use engine_bridge_action::run_action;
use quotabar_engine::Engine;
use quotabar_engine::context::{CancelToken, RefreshContext, Scope};
use quotabar_engine::model::{ErrorCategory, ProviderSnapshot};
use quotabar_engine::paths::{self, Paths};
use serde_json::{Map, Value, json};
use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard, Once};
use std::time::{Duration, Instant};

/// Providers whose refresh the shared engine serves on Windows. The IDs are plugin IDs;
/// `opencode-go` uses the engine's `opencode` provider.
pub const PROVIDERS: &[&str] = &[
    "antigravity",
    "claude",
    "codex",
    "copilot",
    "cursor",
    "devin",
    "grok",
    "hermes",
    "opencode-go",
    "openrouter",
    "zai",
];

/// Comma-separated provider IDs to keep in the shared engine. Unset (or empty) serves every
/// provider above. Set it to a subset to disable the other shared providers for diagnostics or an
/// emergency stop, or to `hermes` only to exercise one path. Unlisted shared providers are
/// unavailable because their legacy plugin directories are deleted. The chosen set is logged at
/// startup.
pub const PROVIDERS_ENV: &str = "QUOTABAR_ENGINE_PROVIDERS";

/// Providers that read only this PC's history or login and cannot hold a separate saved account.
const LOCAL_HISTORY_ONLY: &[&str] = &["hermes", "antigravity"];

/// Configure the shared engine pricing store for the desktop app and start its normal refresh.
/// Local-history/CLI scans use [`pricing_snapshot`] and stay offline until this is called.
pub fn configure_pricing(app_data: &Path) {
    let cache_dir = app_data.join("pricing");
    quotabar_engine::pricing::migrate_legacy_windows_caches(&cache_dir);
    let _ = quotabar_engine::pricing::shared().current(false);
}

/// Current pricing snapshot: the shared live store after [`configure_pricing`], otherwise the
/// engine-owned offline snapshot loaded from bundled and cached catalogues.
pub fn pricing_snapshot() -> Arc<quotabar_engine::pricing::ModelPricing> {
    match quotabar_engine::pricing::shared_if_initialized() {
        Some(store) => store.current(false),
        None => quotabar_engine::pricing::offline(),
    }
}

/// Gives the engine this app's log, credentials and data folder. Call before any engine use.
/// Later calls change nothing and return false.
pub fn configure_once(app_data: &Path) -> bool {
    static CONFIGURED: Once = Once::new();
    let mut first = false;
    CONFIGURED.call_once(|| {
        first = true;
        quotabar_engine::host::set_host(Arc::new(EngineHost));
        paths::configure(Paths { home: paths::home(), app_data: app_data.to_path_buf() });
        let setting = std::env::var(PROVIDERS_ENV).unwrap_or_default();
        if setting.trim().is_empty() {
            log::info!("[engine] all shared providers refresh in the engine: {}", PROVIDERS.join(", "));
        } else {
            log::warn!(
                "[engine] {PROVIDERS_ENV} limits the shared engine to: {}",
                requested(&setting).collect::<Vec<_>>().join(", ")
            );
            for id in requested(&setting) {
                if !PROVIDERS.contains(&canonical_provider_id(id)) {
                    log::warn!("[engine] {PROVIDERS_ENV} names {id}, which the shared engine doesn't serve");
                }
            }
        }
    });
    first
}

#[cfg(test)]
thread_local! {
    static TEST_PLUGIN_PATH: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// Unit tests that exercise the QuickJS plugin path for an engine provider can opt out on their
/// own thread without touching the process-wide provider setting.
#[cfg(test)]
pub(crate) struct PluginPathGuard;

#[cfg(test)]
impl Drop for PluginPathGuard {
    fn drop(&mut self) {
        TEST_PLUGIN_PATH.with(|forced| forced.set(false));
    }
}

#[cfg(test)]
pub(crate) fn use_plugin_path_for_test() -> PluginPathGuard {
    TEST_PLUGIN_PATH.with(|forced| forced.set(true));
    PluginPathGuard
}

/// Whether this provider's refresh goes to the engine instead of its plugin.
pub fn serves(provider_id: &str) -> bool {
    #[cfg(test)]
    if TEST_PLUGIN_PATH.with(|forced| forced.get()) {
        return false;
    }
    let base = canonical_provider_id(provider_id.split(':').next().unwrap_or(provider_id));
    if !PROVIDERS.contains(&base) {
        return false;
    }
    match std::env::var(PROVIDERS_ENV).ok().filter(|setting| !setting.trim().is_empty()) {
        Some(setting) => selects(&setting, provider_id),
        None => true,
    }
}

fn selects(setting: &str, provider_id: &str) -> bool {
    let base = canonical_provider_id(provider_id.split(':').next().unwrap_or(provider_id));
    PROVIDERS.contains(&base) && requested(setting).any(|id| canonical_provider_id(id) == base)
}

/// Plugin IDs that differ from the engine provider IDs. `opencode` is the engine's provider;
/// `opencode-go` is the Windows card and selection ID for the same provider family.
fn canonical_provider_id(id: &str) -> &str {
    if id == "opencode" { "opencode-go" } else { id }
}

fn engine_provider_id(provider_id: &str) -> &str {
    let base = provider_id.split(':').next().unwrap_or(provider_id);
    if base == "opencode-go" || base == "opencode" { "opencode" } else { base }
}

fn requested(setting: &str) -> impl Iterator<Item = &str> {
    setting.split(',').map(str::trim).filter(|id| !id.is_empty())
}

/// One engine refresh. `None` when the engine doesn't have the provider.
pub fn refresh(provider_id: &str, instance_id: &str, ctx: RefreshContext) -> Option<ProviderSnapshot> {
    refresh_with_identity(provider_id, instance_id, ctx).map(|(snapshot, _)| snapshot)
}

fn refresh_with_identity(
    provider_id: &str,
    instance_id: &str,
    ctx: RefreshContext,
) -> Option<(ProviderSnapshot, Option<String>)> {
    let request = InFlight::start(instance_id);
    let request_id = Some(request.id);
    Engine::global().refresh_with_identity(engine_provider_id(provider_id), ctx, request_id)
}

/// Stops the engine refresh running for this account. Returns whether there was one.
pub fn cancel(instance_id: &str) -> bool {
    let Some(id) = in_flight().get(instance_id).copied() else { return false };
    engine_host::cancel_request(id);
    Engine::global().cancel(id);
    true
}

/// The engine config for one Windows account row. Identity and provider-specific keys follow the
/// macOS card config (`cardID`, `displayName`, `expectedIdentityKey`, Codex homes); saved pasted
/// credentials travel in `credential` and in the common flat aliases documented in
/// `windows/docs/providers/multi-account-credentials.md`.
pub fn config_for_account(account: &ProviderAccountContext, display_name: &str) -> Value {
    let base = account.base_provider_id.trim();
    let instance = account.instance_id.trim();
    let extra = instance != base;
    let credential = normalized_credential(account.credential.as_ref());
    let has_saved = credential.is_some();
    let scoped = extra || has_saved || account.codex_home.is_some();

    let mut config = Map::new();
    config.insert("providerID".into(), json!(instance));
    config.insert("baseProviderID".into(), json!(base));
    config.insert("displayName".into(), json!(display_name));
    config.insert("credentialSource".into(), json!(if has_saved { "saved" } else { "local" }));
    let label = account.label.trim();
    if !label.is_empty() {
        config.insert("accountLabel".into(), json!(label));
    }
    // Claude and Codex treat a cardID as an isolated login. Keep the plain base account on its
    // existing shared local login until a saved credential or registered home scopes it.
    if scoped || !matches!(base, "claude" | "codex") {
        config.insert("cardID".into(), json!(instance));
    }

    let effective_token = credential.as_ref().and_then(|credential| {
        credential.access_token.as_deref().or(credential.session_key.as_deref())
    });
    if let Some(credential) = &credential {
        config.insert("credential".into(), serde_json::to_value(credential).unwrap_or(Value::Null));
        if let Some(value) = &credential.access_token {
            config.insert("accessToken".into(), json!(value));
        }
        if let Some(value) = &credential.refresh_token {
            config.insert("refreshToken".into(), json!(value));
        }
        if let Some(value) = &credential.session_key {
            config.insert("sessionKey".into(), json!(value));
        }
        if let Some(value) = credential.expires_at {
            config.insert("expiresAt".into(), json!(value));
        }
        if let Some(value) = effective_token {
            config.insert("effectiveAccessToken".into(), json!(value));
            if matches!(base, "openrouter" | "zai" | "copilot" | "opencode" | "opencode-go") {
                config.insert("apiKey".into(), json!(value));
            }
        }
    }

    match base {
        "claude" => {
            if extra {
                // Extra logins never claim unattributed sessions or shared Pi usage.
                config.insert("allowsUnattributedSessions".into(), json!(false));
                config.insert("allowsUnattributedPiUsage".into(), json!(false));
            }
        }
        "codex" => {
            if extra {
                config.insert("allowsUnattributedPiUsage".into(), json!(false));
            }
            if let Some(home) = &account.codex_home {
                let path = home.plugin_path();
                let account_id = home.account_id.trim();
                if !account_id.is_empty() {
                    config.insert("expectedIdentityKey".into(), json!(account_id));
                    config.insert("initialAccountIdentityKey".into(), json!(account_id));
                }
                config.insert("candidateAuthHomes".into(), json!([&path]));
                config.insert("keychainAuthHomes".into(), json!([&path]));
                config.insert("logHomes".into(), json!([&path]));
                config.insert("allowsKeychainFallback".into(), json!(false));
                let default_home = paths::home().join(".codex");
                let default_home = default_home.to_string_lossy();
                if !same_path(&path, &default_home) {
                    config.insert("additionalAuthHomes".into(), json!([default_home]));
                }
            } else if extra || has_saved {
                config.insert("allowsKeychainFallback".into(), json!(false));
            }
        }
        "opencode" | "opencode-go" => {
            if has_saved {
                config.insert("activeKeyID".into(), json!(instance));
            }
        }
        _ => {}
    }

    Value::Object(config)
}

fn normalized_credential(credential: Option<&ProviderCredential>) -> Option<ProviderCredential> {
    let credential = credential?;
    if credential.is_empty() {
        return None;
    }
    let clean = |value: &Option<String>| {
        value.as_deref().map(str::trim).filter(|value| !value.is_empty()).map(str::to_string)
    };
    Some(ProviderCredential {
        access_token: clean(&credential.access_token),
        refresh_token: clean(&credential.refresh_token),
        session_key: clean(&credential.session_key),
        expires_at: credential.expires_at,
    })
}

fn same_path(left: &str, right: &str) -> bool {
    Path::new(left).components().eq(Path::new(right).components())
}

/// Request IDs are never reused: the engine remembers a cancel that arrives after its refresh ended.
struct InFlight {
    instance_id: String,
    id: u64,
}

fn in_flight() -> MutexGuard<'static, HashMap<String, u64>> {
    static RUNNING: LazyLock<Mutex<HashMap<String, u64>>> = LazyLock::new(Mutex::default);
    RUNNING.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

impl InFlight {
    fn start(instance_id: &str) -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        in_flight().insert(instance_id.to_string(), id);
        Self { instance_id: instance_id.to_string(), id }
    }
}

impl Drop for InFlight {
    fn drop(&mut self) {
        let mut running = in_flight();
        if running.get(&self.instance_id) == Some(&self.id) {
            running.remove(&self.instance_id);
        }
    }
}

/// Engine probe result plus the deferred daily-history payloads the Tauri layer persists.
pub(crate) struct EngineProbe {
    pub output: PluginOutput,
    pub payloads: Vec<String>,
}

pub(crate) fn probe(
    plugin: &LoadedPlugin,
    app_data: &Path,
    app_version: &str,
    instance_id: &str,
    display_name: &str,
    timeout: Duration,
    account: Option<&ProviderAccountContext>,
    identity_generation: Option<u64>,
) -> EngineProbe {
    let failed = |message: String| EngineProbe {
        output: probe_fault_output(plugin, instance_id, display_name, message),
        payloads: Vec::new(),
    };
    let name = &plugin.manifest.name;
    // These providers read this PC's own history or login, so an extra account would repeat it.
    if LOCAL_HISTORY_ONLY.contains(&plugin.manifest.id.as_str()) && instance_id != plugin.manifest.id {
        return failed(format!(
            "Extra {name} accounts need a separate {name} login. QuotaBar reads only this PC's local {name} history."
        ));
    }
    let deadline = Instant::now() + timeout;
    let mut ctx = RefreshContext::new(Scope::Full);
    ctx.cancel = CancelToken::with_deadline(deadline);
    let engine_id = account
        .map(|account| account.base_provider_id.as_str())
        .filter(|base| !base.trim().is_empty())
        .unwrap_or(plugin.manifest.id.as_str());
    let opencode = engine_provider_id(engine_id) == "opencode";
    ctx.scope = engine_scope(engine_id);
    if let Some(account) = account {
        let config_name = if instance_id == account.base_provider_id
            && (account.label.trim().is_empty() || account.label.trim() == account.base_provider_id)
        {
            name.clone()
        } else {
            display_name.to_string()
        };
        let mut config = config_for_account(account, &config_name);
        if opencode {
            config["appVersion"] = json!(app_version);
        }
        ctx.config = Some(config);
    } else if opencode {
        ctx.config = Some(json!({ "appVersion": app_version }));
    }
    ctx.identity_probe = identity_generation.is_some();
    let Some((snapshot, identity)) = refresh_with_identity(engine_id, instance_id, ctx) else {
        return failed(format!("{name} isn't available in the shared engine."));
    };
    if snapshot.error_category == Some(ErrorCategory::Cancelled) && Instant::now() >= deadline {
        return failed(format!("probe timed out after {}s", timeout.as_secs()));
    }
    let ok = !snapshot.is_error();
    if ok && !snapshot.lines.is_empty()
        && let Some(generation) = identity_generation
        && let Some(key) = identity
    {
        crate::provider_accounts::finish_history_identity_probe(
            app_data, instance_id, generation, &plugin.manifest.id, &key,
        );
    }
    let payloads = if ok {
        let mut payloads = snapshot
            .usage_history
            .as_ref()
            .map(|history| usage_history_payloads(history, display_name, engine_id))
            .unwrap_or_default();
        if let Some(local) = snapshot.local_fallback_history.as_ref() {
            let source = if engine_id == "cursor" {
                "cursor_transcripts"
            } else {
                "local_logs"
            };
            payloads.extend(usage_history_payloads_for_source(local, display_name, source));
        }
        payloads
    } else {
        Vec::new()
    };
    EngineProbe {
        output: plugin_output(snapshot, instance_id, display_name, &plugin.icon_data_url),
        payloads,
    }
}

/// Public Windows builds show Antigravity history only, so do not run its live quota path.
fn engine_scope(provider_id: &str) -> Scope {
    if engine_provider_id(provider_id) == "antigravity" {
        Scope::PanelAccounting
    } else {
        Scope::Full
    }
}



#[cfg(test)]
#[path = "engine_bridge_tests.rs"]
mod tests;
#[cfg(test)]
#[path = "engine_bridge_account_tests.rs"]
mod account_tests;
