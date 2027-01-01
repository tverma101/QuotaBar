use super::batch::{self, BatchParams};
use super::Engine;
use crate::context::{now_timestamp, CancelToken, RefreshContext, Scope};
use crate::paths::{self, Paths};
use crate::pricing::TokenBreakdown;
use serde::Deserialize;
use serde_json::{json, Value};
use std::path::PathBuf;

pub(super) fn dispatch(engine: &Engine, method: &str, params: Value) -> Result<Value, String> {
    if let Some(result) = crate::customization::dispatch(method, params.clone()) {
        return result;
    }
    match method {
        "configure" => {
            let p: ConfigureParams = from_params(params)?;
            paths::configure(Paths {
                home: PathBuf::from(p.home),
                app_data: PathBuf::from(p.app_data),
            });
            Ok(Value::Null)
        }
        "providers" => Ok(Value::Array(
            engine
                .providers()
                .iter()
                .map(|p| json!({ "id": p.info().id, "displayName": p.info().display_name }))
                .collect(),
        )),
        "sqliteQuery" => {
            let p: SqliteParams = from_params(params)?;
            let seconds = p
                .timeout_seconds
                .filter(|seconds| seconds.is_finite() && *seconds > 0.0)
                .unwrap_or(5.0);
            let result = crate::sqlite::query_text_with_options(
                &p.path,
                &p.sql,
                p.allow_wal_retry,
                std::time::Duration::from_secs_f64(seconds.min(60.0)),
                p.memory_map_bytes,
            );
            result
                .map(|value| json!(value))
                .map_err(|error| error.to_string())
        }
        "sqliteExecute" => {
            let p: SqliteParams = from_params(params)?;
            crate::sqlite::execute(&p.path, &p.sql)
                .map(|_| Value::Null)
                .map_err(|error| error.to_string())
        }
        "hasLocalCredentials" => {
            let p: HasCredsParams = from_params(params)?;
            let provider = engine
                .provider_for_card(&p.provider_id, p.config.as_ref())
                .ok_or_else(|| unknown(&p.provider_id))?;
            Ok(Value::Bool(
                provider.has_local_credentials_with_config(p.config.as_ref()),
            ))
        }
        "credentialAction" => {
            let p: CredentialActionParams = from_params(params)?;
            crate::providers::api_key::dispatch(&p.provider_id, &p.action, p.key.as_deref())
        }
        "cacheIdentityKey" => {
            let p: ProviderIdParams = from_params(params)?;
            match p.provider_id.as_str() {
                "cursor" => Ok(Value::String(
                    crate::providers::cursor::auth::CursorAuthStore::live()
                        .cache_identity_key_for_launch(),
                )),
                other => Err(format!(
                    "provider does not support cacheIdentityKey: {other}"
                )),
            }
        }
        "refresh" => {
            let p: RefreshParams = from_params(params)?;
            let mut ctx = RefreshContext::new(p.scope.unwrap_or(Scope::Full));
            ctx.is_manual = p.is_manual.unwrap_or(false);
            ctx.skip_model_catalog_refresh = p.skip_model_catalog_refresh.unwrap_or(false);
            ctx.paced = p.paced.unwrap_or(false);
            ctx.config = p.config;
            if let Some(now) = p.now {
                ctx.now = now;
            }
            let (snapshot, identity) = engine
                .refresh_with_identity(&p.provider_id, ctx, p.request_id)
                .ok_or_else(|| unknown(&p.provider_id))?;
            if p.include_identity.unwrap_or(false) {
                Ok(json!({ "snapshot": snapshot, "identityKey": identity }))
            } else {
                serde_json::to_value(snapshot).map_err(|e| e.to_string())
            }
        }
        "refreshBatch" => {
            let p: BatchParams = from_params(params)?;
            let response = batch::run(engine, p);
            serde_json::to_value(response).map_err(|e| e.to_string())
        }
        "codexResetCredits" => {
            let p: ResetCreditsParams = from_params(params)?;
            let mut ctx = RefreshContext::new(Scope::Full);
            ctx.is_manual = p.is_manual.unwrap_or(false);
            ctx.now = p.now.unwrap_or_else(now_timestamp);
            ctx.request_id = p.request_id;
            ctx.config = p.config.clone();
            let mut cancel = CancelToken::new();
            engine.register_token(p.request_id, &mut cancel);
            ctx.cancel = cancel;
            let config = crate::providers::codex::reset_claim::ClaimConfig::from_value(
                &p.provider_id,
                p.config.as_ref(),
            );
            let reply = crate::providers::codex::reset_claim::available_credits(&config, &ctx);
            engine.finish_token(p.request_id);
            serde_json::to_value(reply).map_err(|e| e.to_string())
        }
        "codexResetClaim" => {
            let p: ResetClaimParams = from_params(params)?;
            let mut ctx = RefreshContext::new(Scope::Full);
            ctx.is_manual = p.is_manual.unwrap_or(false);
            ctx.now = p.now.unwrap_or_else(now_timestamp);
            ctx.request_id = p.request_id;
            ctx.config = p.config.clone();
            let mut cancel = CancelToken::new();
            engine.register_token(p.request_id, &mut cancel);
            ctx.cancel = cancel;
            let config = crate::providers::codex::reset_claim::ClaimConfig::from_value(
                &p.provider_id,
                p.config.as_ref(),
            );
            let request = crate::providers::codex::reset_claim::ClaimRequest {
                expiry: p.expiry,
                redeem_request_id: p.redeem_request_id,
                credit_id: p.credit_id,
                owner_identity: p.owner_identity,
                is_retry: p.is_retry.unwrap_or(false),
                automatic: p.automatic.unwrap_or(false),
            };
            let reply = crate::providers::codex::reset_claim::claim(&config, &request, &ctx);
            engine.finish_token(p.request_id);
            serde_json::to_value(reply).map_err(|e| e.to_string())
        }
        "customProviderUsage" => crate::generation_speed::custom_usage(params),
        "generationSpeedScan" => {
            let request: crate::generation_speed::ScanRequest = from_params(params)?;
            let mut cancel = CancelToken::new();
            engine.register_token(request.request_id, &mut cancel);
            cancel.background = request.background;
            let scan = crate::generation_speed::scan_report(&request, &cancel);
            engine.finish_token(request.request_id);
            match scan {
                Ok(report) => serde_json::to_value(report).map_err(|e| e.to_string()),
                Err(_) => Err("cancelled".into()),
            }
        }
        "unloadCaches" => {
            let p: UnloadParams = from_params_or_default(params)?;
            if !p.keep_timing.unwrap_or(false) {
                crate::generation_speed::clear_cache();
            }
            if let Some(pricing) = crate::pricing::shared_if_initialized() {
                pricing.clear_caches();
            }
            for provider in engine.providers() {
                provider.unload_caches();
            }
            Ok(Value::Null)
        }
        // Token Speed has been closed for a while. Every row it kept is also on disk.
        "unloadTimingCaches" => Ok(Value::Bool(crate::generation_speed::clear_idle_cache())),
        "unloadProviderCaches" => {
            let p: ProviderIdParams = from_params(params)?;
            let provider = engine
                .provider(&p.provider_id)
                .ok_or_else(|| unknown(&p.provider_id))?;
            provider.unload_caches();
            Ok(Value::Null)
        }
        "pricingStatus" => Ok(crate::pricing::shared().status()),
        "pricingRefresh" => {
            let p: PricingRefreshParams = from_params_or_default(params)?;
            if p.join_only.unwrap_or(false) && !p.background.unwrap_or(false) {
                let Some(store) = crate::pricing::shared_if_initialized() else {
                    // No pricing store exists, so no refresh or discovery can be running.
                    // Return the status fields callers read instead of an empty object.
                    return Ok(json!({
                        "loaded": false,
                        "refreshRunning": false,
                        "discoveryRunning": false,
                        "aggregateCacheToken": null,
                    }));
                };
                let deadline = p
                    .max_seconds
                    .filter(|s| s.is_finite() && *s > 0.0)
                    .map(|s| std::time::Instant::now() + std::time::Duration::from_secs_f64(s));
                store.join_pricing_activity(deadline);
                return Ok(store.status());
            }
            let store = crate::pricing::shared();
            if p.background.unwrap_or(false) {
                let _ = store.current(false);
            } else {
                let deadline = p
                    .max_seconds
                    .filter(|s| s.is_finite() && *s > 0.0)
                    .map(|s| std::time::Instant::now() + std::time::Duration::from_secs_f64(s));
                store.refresh_now_deadline(deadline);
            }
            Ok(store.status())
        }
        "pricingReportUnknown" => {
            let p: PricingReportUnknownParams = from_params(params)?;
            let deadline = p
                .max_seconds
                .filter(|s| s.is_finite() && *s > 0.0)
                .map(|s| std::time::Instant::now() + std::time::Duration::from_secs_f64(s));
            let store = crate::pricing::shared();
            store.report_unknown_models(p.names.iter().map(String::as_str));
            store.refresh_now_deadline(deadline);
            if deadline.is_none_or(|deadline| std::time::Instant::now() < deadline) {
                store.run_discovery_now_deadline(false, deadline);
            }
            store.join_pricing_activity(deadline);
            Ok(store.status())
        }
        "pricingClearCaches" => {
            crate::pricing::shared().clear_caches();
            Ok(Value::Null)
        }
        "pricingResolve" => {
            let p: PricingResolveParams = from_params(params)?;
            let pricing =
                crate::pricing::shared().current(p.skip_model_catalog_refresh.unwrap_or(true));
            let apply_long = p.apply_long_context_rates.unwrap_or(true);
            let rates = pricing.resolve(&p.model);
            let cost_usd = p.tokens.as_ref().and_then(|t| {
                if p.is_cursor.unwrap_or(false) {
                    pricing.estimated_cursor_cost_dollars(&p.model, t, apply_long)
                } else {
                    pricing.estimated_cost_dollars(&p.model, t, p.timestamp, apply_long)
                }
            });
            Ok(json!({
                "canonicalName": pricing.canonical_name(&p.model),
                "cursorCanonicalName": pricing.cursor_canonical_name(&p.model),
                "hasExactOpenRouterRate": pricing.has_exact_open_router_rate(&p.model),
                "cacheToken": pricing.aggregate_cache_token(),
                "rates": rates.as_deref(),
                "costUsd": cost_usd,
            }))
        }
        "cancel" => {
            let p: CancelParams = from_params(params)?;
            Ok(Value::Bool(engine.cancel(p.request_id)))
        }
        other => Err(format!("unknown method: {other}")),
    }
}

fn unknown(id: &str) -> String {
    format!("unknown provider: {id}")
}

fn from_params<T: for<'de> Deserialize<'de>>(params: Value) -> Result<T, String> {
    serde_json::from_value(params).map_err(|e| format!("invalid params: {e}"))
}

fn from_params_or_default<T: Default + for<'de> Deserialize<'de>>(
    params: Value,
) -> Result<T, String> {
    if params.is_null() {
        Ok(T::default())
    } else {
        from_params(params)
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ConfigureParams {
    home: String,
    app_data: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct HasCredsParams {
    provider_id: String,
    #[serde(default)]
    config: Option<Value>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SqliteParams {
    path: PathBuf,
    sql: String,
    #[serde(default)]
    allow_wal_retry: bool,
    /// Per-query wall-clock budget in seconds; the engine default (5s) when absent.
    #[serde(default)]
    timeout_seconds: Option<f64>,
    memory_map_bytes: Option<u64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ResetCreditsParams {
    provider_id: String,
    #[serde(default)]
    config: Option<Value>,
    #[serde(default)]
    is_manual: Option<bool>,
    #[serde(default)]
    request_id: Option<u64>,
    #[serde(default)]
    now: Option<f64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ResetClaimParams {
    provider_id: String,
    #[serde(default)]
    config: Option<Value>,
    expiry: f64,
    redeem_request_id: String,
    #[serde(default)]
    credit_id: Option<String>,
    #[serde(default)]
    owner_identity: Option<String>,
    #[serde(default)]
    is_retry: Option<bool>,
    #[serde(default)]
    automatic: Option<bool>,
    #[serde(default)]
    is_manual: Option<bool>,
    #[serde(default)]
    request_id: Option<u64>,
    #[serde(default)]
    now: Option<f64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RefreshParams {
    provider_id: String,
    scope: Option<Scope>,
    is_manual: Option<bool>,
    request_id: Option<u64>,
    now: Option<f64>,
    skip_model_catalog_refresh: Option<bool>,
    paced: Option<bool>,
    config: Option<Value>,
    include_identity: Option<bool>,
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct UnloadParams {
    /// Spare Token Speed's small timing caches, which cost far more to rebuild than they free.
    keep_timing: Option<bool>,
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PricingRefreshParams {
    background: Option<bool>,
    max_seconds: Option<f64>,
    join_only: Option<bool>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PricingReportUnknownParams {
    names: Vec<String>,
    max_seconds: Option<f64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PricingResolveParams {
    model: String,
    is_cursor: Option<bool>,
    tokens: Option<TokenBreakdown>,
    timestamp: Option<f64>,
    apply_long_context_rates: Option<bool>,
    skip_model_catalog_refresh: Option<bool>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ProviderIdParams {
    provider_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CredentialActionParams {
    provider_id: String,
    action: String,
    #[serde(default)]
    key: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CancelParams {
    request_id: u64,
}
