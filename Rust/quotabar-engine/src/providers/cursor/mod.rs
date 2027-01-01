//! Cursor provider runtime (`Providers/Cursor`).

pub mod auth;
pub mod client;
pub mod csv;
pub mod grok_bot;
pub mod local;
pub mod mapper;
mod optional;
mod safe_storage;
pub mod summary;

#[cfg(test)]
mod csv_tests;
#[cfg(test)]
mod grok_bot_tests;
#[cfg(test)]
mod tests;

use super::auth_retry::{fetch_with_retry, RetryOutcome};
use super::{cancelled_snapshot, ProviderRuntime};
use crate::accounting::UsageHistoryWindow;
use crate::context::RefreshContext;
use crate::host::{diagnostic_gate, plugin_tag};
use crate::http::{self, HttpClient, HttpError};
use crate::model::{
    ErrorCategory, MetricLine, ProviderInfo, ProviderSnapshot, ProviderUsageHistory,
};
use crate::pricing::{self, ModelPricing};
use crate::{parse, qlog};
use auth::{
    cache_identity_key, is_token_expired, new_unresolved_identity_key, token_subject,
    CursorAuthError, CursorAuthSource, CursorAuthState, CursorAuthStore, SavedCredentialConfig,
};
use chrono::{DateTime, Days, Local, TimeDelta, TimeZone};
use mapper::{
    append_spend_lines, map_usage, resolved_plan_label, resolved_plan_name, routing_plan_name,
    should_use_request_based_fallback, CursorMappedUsage,
};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

pub const ID: &str = "cursor";
const DISPLAY_NAME: &str = "Grok Build";
const HISTORY_UNAVAILABLE: &str =
    "Grok Build usage history couldn't be refreshed. Saved history is still available.";
pub const SAVED_CREDENTIAL_MISSING: &str =
    "No saved Cursor account credential. Add an access token for this account in Settings.";

/// How long a completed spend export may be reused by a later non-manual refresh. Matches the
/// host's five-minute full/history freshness window: consecutive eligible refreshes inside it
/// must not re-download, re-parse, and reprice the same 30-day CSV. Explicit user refreshes
/// always bypass the reuse.
const SPEND_CACHE_TTL_SECS: f64 = 5.0 * 60.0;
const SPEND_CACHE_VERSION: u32 = 1;
const SPEND_CACHE_FILE: &str = "spend-cache.json";

/// One completed spend-export result, reusable only for the same verified account, the same
/// local-day export window, and the same pricing snapshot. Kept in memory and (for `live`
/// providers) persisted under the engine cache directory: fold-only accounting passes run in
/// short-lived scan-worker processes, so an in-memory entry alone would die with each worker
/// before the next consecutive refresh could reuse it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct SpendCacheEntry {
    version: u32,
    identity_key: String,
    window_start: f64,
    pricing_token: String,
    fetched_at: f64,
    unpriced_grok_bot_row_count: usize,
    spend_lines: Vec<MetricLine>,
    usage_history: ProviderUsageHistory,
}

impl SpendCacheEntry {
    fn usable(&self, identity_key: &str, window_start: f64, pricing_token: &str, now: f64) -> bool {
        self.version == SPEND_CACHE_VERSION
            && self.identity_key == identity_key
            && self.window_start == window_start
            && self.pricing_token == pricing_token
            && self.fetched_at <= now
            && now - self.fetched_at < SPEND_CACHE_TTL_SECS
    }
}

#[derive(Clone, Default)]
struct SpendCache {
    entry: Option<SpendCacheEntry>,
}

pub struct CursorProvider {
    pub(super) info: ProviderInfo,
    pub auth: CursorAuthStore,
    pub(super) http: Arc<dyn HttpClient>,
    pricing_override: Option<Arc<ModelPricing>>,
    unresolved_identity_key: String,
    spend_cache: Mutex<SpendCache>,
    /// Persisted spend-cache file. Only `live` providers (and tests that opt in) set one;
    /// `new` providers reuse within their own process only.
    spend_cache_file: Option<PathBuf>,
    /// Home folder searched for usage across local Grok Build instances.
    local_home: Option<PathBuf>,
}

impl CursorProvider {
    pub fn live() -> Self {
        CursorProvider {
            info: ProviderInfo {
                id: ID.into(),
                display_name: DISPLAY_NAME.into(),
            },
            auth: CursorAuthStore::live(),
            http: http::shared(),
            pricing_override: None,
            unresolved_identity_key: new_unresolved_identity_key(),
            spend_cache: Mutex::new(SpendCache::default()),
            spend_cache_file: Some(crate::paths::cache_dir("cursor").join(SPEND_CACHE_FILE)),
            local_home: Some(crate::paths::home()),
        }
    }

    pub fn new(auth: CursorAuthStore, http: Arc<dyn HttpClient>) -> Self {
        CursorProvider {
            info: ProviderInfo {
                id: ID.into(),
                display_name: DISPLAY_NAME.into(),
            },
            auth,
            http,
            pricing_override: None,
            unresolved_identity_key: new_unresolved_identity_key(),
            spend_cache: Mutex::new(SpendCache::default()),
            spend_cache_file: None,
            local_home: None,
        }
    }

    pub fn with_local_home(mut self, home: PathBuf) -> Self {
        self.local_home = Some(home);
        self
    }

    /// Keep machine-wide usage separate from the signed-in account, including on a successful export.
    fn with_local_usage(
        &self,
        mut snapshot: ProviderSnapshot,
        ctx: &RefreshContext,
    ) -> ProviderSnapshot {
        let Some(home) = self.local_home.as_deref() else {
            return snapshot;
        };
        if snapshot.error_category == Some(ErrorCategory::Cancelled)
            || ctx.scope.skips_local_accounting()
            || ctx.is_cancelled()
        {
            return snapshot;
        }
        let owned_pricing;
        let pricing = match self.pricing_override.as_deref() {
            Some(p) => p,
            None => {
                owned_pricing = pricing::shared().current(ctx.skip_model_catalog_refresh);
                &owned_pricing
            }
        };
        match local::history(home, pricing, ctx) {
            Ok(history) => {
                snapshot.local_fallback_history = history;
                snapshot
            }
            Err(_) => cancelled_snapshot(&self.info, ctx),
        }
    }

    /// The desktop app's encrypted login is read-only. Pick up a token it renewed, or else try
    /// the other logins on this computer.
    fn reload_desktop_login(
        &self,
        auth_state: &mut CursorAuthState,
        ctx: &RefreshContext,
    ) -> Result<(), ProviderSnapshot> {
        let reloaded = match self.auth.load_auth_state(Some(ctx), ctx.now, false) {
            Ok(Some(state)) if state.access_token != auth_state.access_token => Ok(Some(state)),
            Ok(_) => self.auth.load_fallback_auth_state(Some(ctx), ctx.now),
            Err(err) => Err(err),
        };
        let error = match reloaded {
            Ok(Some(state)) if !is_token_expired(&state.access_token, ctx.now) => {
                *auth_state = state;
                if let Some(id) = cache_identity_key(auth_state) {
                    ctx.set_observed_identity_key(id);
                }
                return Ok(());
            }
            Ok(_) => CursorAuthError::SessionExpired,
            Err(CursorAuthError::Cancelled) => return Err(cancelled_snapshot(&self.info, ctx)),
            Err(err) => err,
        };
        Err(ProviderSnapshot::error(
            &self.info,
            error.message(),
            map_auth_err(&error),
            ctx.now,
        ))
    }

    pub fn with_pricing_override(mut self, pricing: Arc<ModelPricing>) -> Self {
        self.pricing_override = Some(pricing);
        self
    }

    /// Persist spend-cache reuse at `path` so a later provider instance (a fresh scan-worker
    /// process) can reuse a recent completed export instead of downloading it again.
    pub fn with_spend_cache_file(mut self, path: PathBuf) -> Self {
        self.spend_cache_file = Some(path);
        self
    }

    fn probe(&self, initial_state: &CursorAuthState, ctx: &RefreshContext) -> ProviderSnapshot {
        let mut auth_state = initial_state.clone();
        if auth_state.access_token.is_empty() || is_token_expired(&auth_state.access_token, ctx.now)
        {
            match self.rotate_token(&mut auth_state, ctx, false) {
                Ok(()) => {}
                Err(snap) => return snap,
            }
            if ctx.is_cancelled() {
                return cancelled_snapshot(&self.info, ctx);
            }
        }

        if ctx.scope.suppresses_live_quota() {
            return self.finish_with_optional_spend(
                CursorMappedUsage {
                    plan: None,
                    lines: Vec::new(),
                },
                &mut auth_state,
                ctx,
            );
        }

        let current_token = auth_state.access_token.clone();
        let diag_source = retry_source_id(&auth_state);
        let outcome = fetch_with_retry(
            ID,
            &diag_source,
            &current_token,
            ctx,
            |tok| client::fetch_usage(self.http.as_ref(), tok, &ctx.cancel),
            || {
                self.rotate_token(&mut auth_state, ctx, true)
                    .map(|()| auth_state.access_token.clone())
            },
        );

        let usage_resp = match outcome {
            RetryOutcome::Response(resp) => resp,
            RetryOutcome::Cancelled => return cancelled_snapshot(&self.info, ctx),
            RetryOutcome::ConnectionFailed | RetryOutcome::RetriedConnectionFailed => {
                return ProviderSnapshot::error(
                    &self.info,
                    "Couldn't reach Cursor. Check your connection.",
                    ErrorCategory::Network,
                    ctx.now,
                );
            }
            RetryOutcome::AuthExpired => {
                return ProviderSnapshot::error(
                    &self.info,
                    CursorAuthError::TokenExpired.message(),
                    ErrorCategory::AuthExpired,
                    ctx.now,
                );
            }
            RetryOutcome::RefreshError(snap) => return snap,
        };
        if ctx.is_cancelled() {
            return cancelled_snapshot(&self.info, ctx);
        }
        if !usage_resp.is_success() {
            return ProviderSnapshot::error(
                &self.info,
                &format!("Cursor request failed (HTTP {}).", usage_resp.status),
                ErrorCategory::http(usage_resp.status),
                ctx.now,
            );
        }
        let Some(usage) = json_object(&usage_resp.body) else {
            return ProviderSnapshot::error(
                &self.info,
                "Cursor returned an unexpected response.",
                ErrorCategory::Decoding,
                ctx.now,
            );
        };

        let current_token = auth_state.access_token.clone();
        let (plan_info_name, plan_info_unavailable) =
            match optional::fetch_plan_name(self, &current_token, ctx) {
                Ok(v) => v,
                Err(()) => return cancelled_snapshot(&self.info, ctx),
            };
        if ctx.is_cancelled() {
            return cancelled_snapshot(&self.info, ctx);
        }

        let routing_plan = routing_plan_name(
            plan_info_name.as_deref(),
            auth_state.membership_type.as_deref(),
        );
        let display_plan = resolved_plan_name(
            plan_info_name.as_deref(),
            auth_state.membership_type.as_deref(),
        );
        let (use_fallback, fallback_msg) = should_use_request_based_fallback(
            &usage,
            routing_plan.as_deref(),
            plan_info_unavailable,
        );

        let mut mapped = if use_fallback {
            match optional::fetch_fallback_usage(
                self,
                &current_token,
                display_plan.as_deref().or(routing_plan.as_deref()),
                fallback_msg,
                ctx,
            ) {
                Ok(m) => m,
                Err(snap) => return snap,
            }
        } else {
            let credit_grants = match optional::fetch_credit_grants(self, &current_token, ctx) {
                Ok(v) => v,
                Err(()) => return cancelled_snapshot(&self.info, ctx),
            };
            let stripe_balance =
                match optional::fetch_stripe_balance_cents(self, &current_token, ctx) {
                    Ok(v) => v,
                    Err(()) => return cancelled_snapshot(&self.info, ctx),
                };
            let mut m = match map_usage(
                &usage,
                plan_info_name.as_deref(),
                credit_grants.as_ref(),
                stripe_balance,
            ) {
                Ok(m) => m,
                Err(err) => {
                    return ProviderSnapshot::error(
                        &self.info,
                        err.message(),
                        ErrorCategory::Decoding,
                        ctx.now,
                    )
                }
            };
            if let Some(lbl) = resolved_plan_label(
                plan_info_name.as_deref(),
                auth_state.membership_type.as_deref(),
            ) {
                m.plan = Some(lbl);
            }
            if optional::enrich_primary_usage_from_summary_if_needed(
                self,
                &current_token,
                &usage,
                plan_info_name.as_deref(),
                auth_state.membership_type.as_deref(),
                &mut m,
                ctx,
            )
            .is_err()
            {
                return cancelled_snapshot(&self.info, ctx);
            }
            m
        };

        if optional::append_grok_bot_usage(self, &current_token, &mut mapped.lines, ctx).is_err() {
            return cancelled_snapshot(&self.info, ctx);
        }
        self.finish_with_optional_spend(mapped, &mut auth_state, ctx)
    }

    fn finish_with_optional_spend(
        &self,
        mut mapped: CursorMappedUsage,
        auth_state: &mut CursorAuthState,
        ctx: &RefreshContext,
    ) -> ProviderSnapshot {
        if ctx.scope.skips_local_accounting() {
            return ProviderSnapshot::new(&self.info, mapped.plan, mapped.lines, ctx.now);
        }
        if ctx.is_cancelled() {
            return cancelled_snapshot(&self.info, ctx);
        }
        let end = ctx.now;
        let Some(start) = usage_export_start(end, &Local) else {
            optional::log_optional_warning(
                "csv",
                "usage-csv",
                "window",
                "usage CSV calendar window could not be determined",
            );
            return self.without_history(mapped, ctx);
        };
        let owned_pricing;
        let pricing = match self.pricing_override.as_deref() {
            Some(p) => p,
            None => {
                owned_pricing = pricing::shared().current(ctx.skip_model_catalog_refresh);
                &owned_pricing
            }
        };
        let pricing_token = pricing.aggregate_cache_token().to_string();
        if let Some(identity_key) = cache_identity_key(auth_state).as_deref() {
            if !ctx.is_manual {
                if let Some(entry) =
                    self.cached_spend_entry(identity_key, start, &pricing_token, end)
                {
                    return self.spend_snapshot_from_cache(mapped, entry, ctx);
                }
            }
        }
        let fetch = |access_token: &str| {
            client::fetch_usage_csv(self.http.as_ref(), access_token, start, end, &ctx.cancel)
        };
        let mut response = fetch(&auth_state.access_token);
        if matches!(&response, Ok(Some(r)) if r.status == 401) {
            if let Err(error) = self.rotate_token(auth_state, ctx, true) {
                // A history-only pass has nothing else to show, so its sign-in error is the result.
                if ctx.scope.suppresses_live_quota()
                    || error.error_category == Some(ErrorCategory::Cancelled)
                {
                    return error;
                }
                optional::log_optional_warning(
                    "csv",
                    "usage-csv",
                    "auth",
                    "usage CSV rejected the login and it could not be renewed",
                );
                return self.without_history(mapped, ctx);
            }
            response = fetch(&auth_state.access_token);
        }
        let resp = match response {
            Ok(Some(r)) if r.is_success() => r,
            Err(HttpError::Cancelled) => return cancelled_snapshot(&self.info, ctx),
            Ok(Some(r)) => {
                optional::log_optional_warning(
                    "csv",
                    "usage-csv",
                    &format!("http.{}", r.status),
                    &format!("optional usage CSV request returned HTTP {}", r.status),
                );
                return self.without_history(mapped, ctx);
            }
            Ok(None) => {
                optional::log_optional_warning(
                    "csv",
                    "usage-csv",
                    "unprepared",
                    "usage CSV request could not be built from this login",
                );
                return self.without_history(mapped, ctx);
            }
            Err(_) => {
                optional::log_optional_warning(
                    "csv",
                    "usage-csv",
                    "transport",
                    "usage CSV endpoint could not be reached",
                );
                return self.without_history(mapped, ctx);
            }
        };
        if ctx.is_cancelled() {
            return cancelled_snapshot(&self.info, ctx);
        }
        let Ok(csv_text) = std::str::from_utf8(&resp.body) else {
            optional::log_optional_warning(
                "csv",
                "usage-csv",
                "utf8",
                "usage CSV response was not valid UTF-8",
            );
            return self.without_history(mapped, ctx);
        };
        let parsed = match csv::parse_usage_csv(
            csv_text,
            pricing,
            end + csv::FUTURE_TOLERANCE_SECONDS,
            &ctx.cancel,
        ) {
            Ok(p) => p,
            Err(_) if ctx.is_cancelled() => return cancelled_snapshot(&self.info, ctx),
            Err(_) => {
                optional::log_optional_warning(
                    "csv",
                    "usage-csv",
                    "malformed",
                    "optional usage CSV response could not be parsed",
                );
                return self.without_history(mapped, ctx);
            }
        };
        if ctx.is_cancelled() {
            return cancelled_snapshot(&self.info, ctx);
        }
        if parsed.rejected_row_count > 0 {
            optional::log_optional_warning(
                "csv",
                "usage-csv",
                "partial",
                "withheld partial usage CSV with invalid rows",
            );
            return self.without_history(mapped, ctx);
        }
        note_unpriced_grok_bot_rows(parsed.unpriced_grok_bot_row_count);
        clear_csv_warnings();
        let spend_lines_before = mapped.lines.len();
        let history = append_spend_lines(&parsed.rows, end, pricing, &mut mapped.lines);
        // Read again: a renewed token can carry a different identity.
        if let Some(identity_key) = cache_identity_key(auth_state) {
            let entry = SpendCacheEntry {
                version: SPEND_CACHE_VERSION,
                identity_key,
                window_start: start,
                pricing_token: pricing_token.clone(),
                fetched_at: end,
                unpriced_grok_bot_row_count: parsed.unpriced_grok_bot_row_count,
                spend_lines: mapped.lines[spend_lines_before..].to_vec(),
                usage_history: history.clone(),
            };
            self.store_spend_entry(&entry);
        }
        ProviderSnapshot::new(&self.info, mapped.plan, mapped.lines, ctx.now)
            .with_usage_history(Some(history))
    }

    /// The refresh worked but its usage export did not. Say so, and let the host keep saved history.
    fn without_history(&self, mapped: CursorMappedUsage, ctx: &RefreshContext) -> ProviderSnapshot {
        let mut snapshot = ProviderSnapshot::new(&self.info, mapped.plan, mapped.lines, ctx.now);
        snapshot.history_warning = Some(HISTORY_UNAVAILABLE.into());
        snapshot
    }

    /// The reusable entry for this identity/window/pricing, from memory first and then from the
    /// persisted file a previous (possibly short-lived worker) process wrote.
    fn cached_spend_entry(
        &self,
        identity_key: &str,
        window_start: f64,
        pricing_token: &str,
        now: f64,
    ) -> Option<SpendCacheEntry> {
        {
            let cache = self.spend_cache.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(entry) = cache.entry.clone() {
                if entry.usable(identity_key, window_start, pricing_token, now) {
                    return Some(entry);
                }
            }
        }
        let path = self.spend_cache_file.as_ref()?;
        let data = std::fs::read(path).ok()?;
        let entry: SpendCacheEntry = serde_json::from_slice(&data).ok()?;
        if !entry.usable(identity_key, window_start, pricing_token, now) {
            return None;
        }
        self.spend_cache
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .entry = Some(entry.clone());
        Some(entry)
    }

    fn store_spend_entry(&self, entry: &SpendCacheEntry) {
        self.spend_cache
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .entry = Some(entry.clone());
        let Some(path) = self.spend_cache_file.as_ref() else {
            return;
        };
        let result = serde_json::to_vec(entry)
            .map_err(|e| e.to_string())
            .and_then(|bytes| crate::paths::write_atomic(path, &bytes).map_err(|e| e.to_string()));
        if let Err(error) = result {
            qlog!(
                Warn,
                plugin_tag(ID),
                "could not persist Cursor spend cache: {error}"
            );
        }
    }

    fn spend_snapshot_from_cache(
        &self,
        mut mapped: CursorMappedUsage,
        entry: SpendCacheEntry,
        ctx: &RefreshContext,
    ) -> ProviderSnapshot {
        if ctx.is_cancelled() {
            return cancelled_snapshot(&self.info, ctx);
        }
        note_unpriced_grok_bot_rows(entry.unpriced_grok_bot_row_count);
        clear_csv_warnings();
        mapped.lines.extend(entry.spend_lines.iter().cloned());
        ProviderSnapshot::new(&self.info, mapped.plan, mapped.lines, ctx.now)
            .with_usage_history(Some(entry.usage_history))
    }

    /// Grok Bot's login is read-only. When Cursor rejects its token, pick up a token Grok Bot has
    /// already renewed; otherwise ask the user to open Grok Bot.
    fn reload_grok_bot_login(
        &self,
        auth_state: &mut CursorAuthState,
        ctx: &RefreshContext,
    ) -> Result<(), ProviderSnapshot> {
        match self.auth.load_auth_state(Some(ctx), ctx.now, false) {
            Ok(Some(reloaded))
                if reloaded.source == CursorAuthSource::GrokBot
                    && reloaded.access_token != auth_state.access_token =>
            {
                *auth_state = reloaded;
                if let Some(id) = cache_identity_key(auth_state) {
                    ctx.set_observed_identity_key(id);
                }
                Ok(())
            }
            Ok(_) => Err(ProviderSnapshot::error(
                &self.info,
                CursorAuthError::DesktopLoginStale.message(),
                ErrorCategory::AuthExpired,
                ctx.now,
            )),
            Err(CursorAuthError::Cancelled) => Err(cancelled_snapshot(&self.info, ctx)),
            Err(err) => Err(ProviderSnapshot::error(
                &self.info,
                err.message(),
                map_auth_err(&err),
                ctx.now,
            )),
        }
    }

    fn rotate_token(
        &self,
        auth_state: &mut CursorAuthState,
        ctx: &RefreshContext,
        force_keychain_refresh: bool,
    ) -> Result<(), ProviderSnapshot> {
        if auth_state.source == CursorAuthSource::GrokBot {
            return self.reload_grok_bot_login(auth_state, ctx);
        }
        if auth_state.source == CursorAuthSource::EncryptedSqlite {
            return self.reload_desktop_login(auth_state, ctx);
        }
        if auth_state.source == CursorAuthSource::Keychain
            && (force_keychain_refresh || auth_state.refresh_token.is_none())
        {
            match self.auth.load_auth_state(Some(ctx), ctx.now, true) {
                Ok(Some(reloaded))
                    if reloaded.source == auth_state.source
                        && reloaded.access_token == auth_state.access_token
                        && (auth_state.refresh_token.is_none()
                            || reloaded.refresh_token == auth_state.refresh_token) =>
                {
                    *auth_state = reloaded
                }
                Ok(_) => {
                    return Err(ProviderSnapshot::error(
                        &self.info,
                        CursorAuthError::SessionExpired.message(),
                        ErrorCategory::AuthExpired,
                        ctx.now,
                    ))
                }
                Err(CursorAuthError::Cancelled) => return Err(cancelled_snapshot(&self.info, ctx)),
                Err(err) => {
                    return Err(ProviderSnapshot::error(
                        &self.info,
                        err.message(),
                        map_auth_err(&err),
                        ctx.now,
                    ))
                }
            }
        }
        let Some(ref refresh_tok) = auth_state.refresh_token else {
            return Err(ProviderSnapshot::error(
                &self.info,
                CursorAuthError::TokenExpired.message(),
                ErrorCategory::AuthExpired,
                ctx.now,
            ));
        };
        let resp = match client::refresh_token(self.http.as_ref(), refresh_tok, &ctx.cancel) {
            Ok(r) => r,
            Err(HttpError::Cancelled) => return Err(cancelled_snapshot(&self.info, ctx)),
            Err(_) => {
                return Err(ProviderSnapshot::error(
                    &self.info,
                    "Couldn't reach Cursor. Check your connection.",
                    ErrorCategory::Network,
                    ctx.now,
                ))
            }
        };
        if !resp.is_success() {
            if matches!(resp.status, 400 | 401 | 403) {
                return Err(ProviderSnapshot::error(
                    &self.info,
                    CursorAuthError::SessionExpired.message(),
                    ErrorCategory::AuthExpired,
                    ctx.now,
                ));
            }
            return Err(ProviderSnapshot::error(
                &self.info,
                &format!("Cursor request failed (HTTP {}).", resp.status),
                ErrorCategory::http(resp.status),
                ctx.now,
            ));
        }
        let body = json_object(&resp.body);
        // An expired or revoked sign-in still answers 200 with `shouldLogout: true` and an empty
        // access token. That is a sign-in problem the user must fix, not a malformed response.
        if body
            .as_ref()
            .and_then(|o| o.get("shouldLogout"))
            .and_then(|v| v.as_bool())
            == Some(true)
        {
            qlog!(
                Warn,
                plugin_tag(ID),
                "refresh rejected with shouldLogout; the sign-in needs to be renewed"
            );
            return Err(ProviderSnapshot::error(
                &self.info,
                CursorAuthError::SessionExpired.message(),
                ErrorCategory::AuthExpired,
                ctx.now,
            ));
        }
        let Some(new_access) = body
            .as_ref()
            .and_then(|o| parse::trimmed_string(o.get("access_token")))
        else {
            return Err(ProviderSnapshot::error(
                &self.info,
                "Cursor returned an unexpected response.",
                ErrorCategory::Decoding,
                ctx.now,
            ));
        };
        let new_refresh = body
            .as_ref()
            .and_then(|o| parse::trimmed_string(o.get("refresh_token")));
        if auth_state.source == CursorAuthSource::SavedCredential {
            // Never overwrite the machine's own Cursor database or Keychain with a saved account's
            // login. The host writes the rotated token to the saved row with a compare-and-swap.
            auth_state.access_token = new_access;
            if let Some(refresh) = new_refresh {
                auth_state.refresh_token = Some(refresh);
            }
            let saved = SavedCredentialConfig::from_ctx(ctx);
            if let Some(instance_id) = saved.instance_id() {
                let expires_at = auth::token_expiry(&auth_state.access_token)
                    .map(|seconds| seconds.round() as i64);
                let update = crate::host::SavedCredentialUpdate {
                    instance_id: instance_id.to_string(),
                    expected: saved.expected_fields(),
                    update: saved.updated_fields(
                        &auth_state.access_token,
                        auth_state.refresh_token.clone(),
                        expires_at,
                    ),
                };
                match crate::host::save_saved_credential(&update) {
                    crate::host::SavedCredentialSaveOutcome::Saved => {}
                    crate::host::SavedCredentialSaveOutcome::Stale => {
                        qlog!(Warn, plugin_tag(ID), "saved Cursor account changed during token refresh; kept the new token for this refresh only");
                    }
                    crate::host::SavedCredentialSaveOutcome::NotSupported
                    | crate::host::SavedCredentialSaveOutcome::Failed => {
                        qlog!(
                            Warn,
                            plugin_tag(ID),
                            "rotated saved-account Cursor credential was not persisted by the host"
                        );
                    }
                }
            }
            if let Some(id) = cache_identity_key(auth_state) {
                ctx.set_observed_identity_key(id);
            }
            if ctx.is_cancelled() {
                return Err(cancelled_snapshot(&self.info, ctx));
            }
            return Ok(());
        }
        match self
            .auth
            .save_access_token(&new_access, auth_state, ctx.now)
        {
            Ok(()) => {
                auth_state.access_token = new_access;
                if let Some(id) = cache_identity_key(auth_state) {
                    ctx.set_observed_identity_key(id);
                }
                if ctx.is_cancelled() {
                    return Err(cancelled_snapshot(&self.info, ctx));
                }
                Ok(())
            }
            Err(CursorAuthError::Cancelled) => Err(cancelled_snapshot(&self.info, ctx)),
            Err(err) => Err(ProviderSnapshot::error(
                &self.info,
                err.message(),
                map_auth_err(&err),
                ctx.now,
            )),
        }
    }
}

impl ProviderRuntime for CursorProvider {
    fn info(&self) -> &ProviderInfo {
        &self.info
    }

    fn has_local_credentials(&self) -> bool {
        self.auth.has_local_credentials()
    }

    fn has_local_credentials_with_config(&self, config: Option<&Value>) -> bool {
        let saved = SavedCredentialConfig::from_value(config);
        if saved.requires_saved_credential() {
            return saved.has_credential();
        }
        self.auth.has_local_credentials()
    }

    fn unload_caches(&self) {
        // Memory only: the persisted entry (TTL-bounded) is what lets the next short-lived
        // scan worker reuse the export, so memory pressure must not discard it.
        self.spend_cache
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .entry = None;
    }

    fn refresh(&self, ctx: &RefreshContext) -> ProviderSnapshot {
        let saved = SavedCredentialConfig::from_ctx(ctx);
        let snapshot = self.refresh_account(ctx);
        // Local Cursor history belongs to whoever is signed in on this computer. A saved or
        // extra account must not receive it as its own fallback history.
        if saved.requires_saved_credential() {
            snapshot
        } else {
            self.with_local_usage(snapshot, ctx)
        }
    }
}

impl CursorProvider {
    fn refresh_account(&self, ctx: &RefreshContext) -> ProviderSnapshot {
        if ctx.is_cancelled() {
            return cancelled_snapshot(&self.info, ctx);
        }
        let saved = SavedCredentialConfig::from_ctx(ctx);
        if saved.requires_saved_credential() {
            let Some(state) = saved.auth_state() else {
                ctx.set_observed_identity_key(self.unresolved_identity_key.clone());
                return ProviderSnapshot::error(
                    &self.info,
                    SAVED_CREDENTIAL_MISSING,
                    ErrorCategory::NotLoggedIn,
                    ctx.now,
                );
            };
            ctx.set_observed_identity_key(
                cache_identity_key(&state).unwrap_or_else(|| self.unresolved_identity_key.clone()),
            );
            if ctx.is_cancelled() {
                return cancelled_snapshot(&self.info, ctx);
            }
            return self.probe(&state, ctx);
        }
        let state = match self.auth.load_auth_state(Some(ctx), ctx.now, false) {
            Ok(Some(state)) => {
                ctx.set_observed_identity_key(
                    cache_identity_key(&state)
                        .unwrap_or_else(|| self.unresolved_identity_key.clone()),
                );
                state
            }
            Ok(None) => {
                ctx.set_observed_identity_key(self.unresolved_identity_key.clone());
                return ProviderSnapshot::error(
                    &self.info,
                    CursorAuthError::NotLoggedIn.message(),
                    ErrorCategory::NotLoggedIn,
                    ctx.now,
                );
            }
            Err(CursorAuthError::Cancelled) => return cancelled_snapshot(&self.info, ctx),
            Err(err) => {
                return ProviderSnapshot::error(
                    &self.info,
                    err.message(),
                    map_auth_err(&err),
                    ctx.now,
                )
            }
        };
        if ctx.is_cancelled() {
            return cancelled_snapshot(&self.info, ctx);
        }
        self.probe(&state, ctx)
    }
}

fn clear_csv_warnings() {
    optional::clear_optional_warnings(
        "csv",
        "usage-csv",
        &[
            "malformed",
            "partial",
            "utf8",
            "window",
            "auth",
            "unprepared",
            "transport",
        ],
    );
}

fn note_unpriced_grok_bot_rows(count: usize) {
    if count > 0 {
        let plural = if count == 1 { "" } else { "s" };
        diagnostic_gate::log_once("auth.cursor.csv.unpriced-grok-bot", || {
            qlog!(Info, plugin_tag(ID), "usage CSV kept {count} Grok Bot row{plural} with measured tokens but no serving-model price");
        });
    } else {
        diagnostic_gate::clear("auth.cursor.csv.unpriced-grok-bot");
    }
}

fn usage_export_start(now: f64, zone: &impl TimeZone) -> Option<f64> {
    window_start(now, zone, UsageHistoryWindow::PREVIOUS_DAYS)
}

fn window_start(now: f64, zone: &impl TimeZone, previous_days: usize) -> Option<f64> {
    if !now.is_finite() {
        return None;
    }
    let date = DateTime::from_timestamp(now.floor() as i64, 0)?
        .with_timezone(zone)
        .date_naive()
        .checked_sub_days(Days::new(previous_days as u64))?;
    let midnight = date.and_hms_opt(0, 0, 0)?;
    // Some local zones skip midnight on a clock transition.
    (0..=24 * 60)
        .find_map(|minutes| {
            zone.from_local_datetime(&midnight.checked_add_signed(TimeDelta::minutes(minutes))?)
                .earliest()
        })
        .map(|start| start.timestamp() as f64)
}

pub(super) fn json_object(bytes: &[u8]) -> Option<Map<String, Value>> {
    serde_json::from_slice::<Value>(bytes)
        .ok()?
        .as_object()
        .cloned()
}

fn retry_source_id(state: &CursorAuthState) -> String {
    let src = match state.source {
        CursorAuthSource::Sqlite => "sqlite",
        CursorAuthSource::Keychain => "keychain",
        CursorAuthSource::CliFile => "cli-file",
        CursorAuthSource::GrokBot => "grok-bot",
        CursorAuthSource::EncryptedSqlite => "encrypted-sqlite",
        CursorAuthSource::SavedCredential => "saved-credential",
    };
    let sub = token_subject(&state.access_token).unwrap_or_default();
    format!("{src}\n{sub}")
}

fn map_auth_err(err: &CursorAuthError) -> ErrorCategory {
    match err {
        CursorAuthError::NotLoggedIn => ErrorCategory::NotLoggedIn,
        CursorAuthError::CredentialPermissionRequired | CursorAuthError::CredentialsUnreadable => {
            ErrorCategory::CredentialAccess
        }
        CursorAuthError::SessionExpired
        | CursorAuthError::TokenExpired
        | CursorAuthError::DesktopLoginStale => ErrorCategory::AuthExpired,
        CursorAuthError::Cancelled => ErrorCategory::Cancelled,
    }
}
