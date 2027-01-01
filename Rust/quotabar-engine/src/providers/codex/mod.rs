//! Codex (Swift `Providers/Codex`): CLI/Keychain auth, live rate-limit meters, reset credits, and
//! native rollout + pi spend.

mod archive_owners;
pub mod auth;
pub mod client;
pub mod event;
pub mod mapper;
pub mod proxy;
mod quota_rollout;
mod quota_speed;
pub mod raw_usage;
pub mod reset_claim;
pub mod rollout_parse;
pub mod rollout_state;
pub mod router;
pub mod sessions;

pub use auth::{CodexAuth, CodexAuthError, CodexAuthState, CodexAuthStore, CodexTokens};
pub use client::{CodexClient, CodexRefreshError, CodexRefreshResponse};
pub use mapper::{CodexMappedUsage, CodexUsageError};
pub use proxy::{CodexProxyScanResult, CodexProxyScanner};
pub use reset_claim::{ClaimReply, ResetClaimOutcome, ResetCreditsReply};
pub use router::{CodexRouterScanResult, CodexRouterScanner};
pub use sessions::{CodexScanResult, CodexSessionScanner, SharedAttribution};

use super::{cancelled_snapshot, ProviderRuntime};
use crate::accounting::{
    append_token_usage, append_usage_trend, DailyUsageAccumulator, DayZone, TokenUsageOptions,
    UsageHistoryWindow,
};
use crate::context::RefreshContext;
use crate::host::plugin_tag;
use crate::http::{self, HttpClient};
use crate::model::{
    ErrorCategory, MetricLine, ProviderInfo, ProviderSnapshot, ProviderUsageHistory,
};
use crate::paths;
use crate::pricing;
use crate::providers::pi::{PiScanResult, PiUsageScanner};
use crate::qlog;
use crate::time::format_iso8601;
use auth::CodexAuthSource;
use client::auth_error_for_refresh;
use mapper::map_usage_response;
use serde_json::Value;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

pub const ID: &str = "codex";

#[derive(Clone, Debug)]
struct CodexConfig {
    card_id: Option<String>,
    display_name: Option<String>,
    expected_identity_key: Option<String>,
    initial_account_identity_key: Option<String>,
    candidate_auth_homes: Vec<String>,
    additional_auth_homes: Vec<String>,
    keychain_auth_homes: Vec<String>,
    log_homes: Vec<String>,
    peer_homes: Vec<String>,
    allows_keychain_fallback: bool,
    allows_unattributed_pi_usage: bool,
    shared_attribution: Option<SharedAttribution>,
    base_provider_id: Option<String>,
    provider_id: Option<String>,
    saved_access_token: Option<String>,
    saved_refresh_token: Option<String>,
    saved_session_key: bool,
}

impl CodexConfig {
    fn from_value(value: Option<&Value>) -> Self {
        let map = value.and_then(Value::as_object);
        let nested = map
            .and_then(|m| m.get("credential"))
            .and_then(Value::as_object);
        let string_in = |object: Option<&serde_json::Map<String, Value>>, key: &str| {
            object
                .and_then(|m| m.get(key))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|v| !v.is_empty())
                .map(str::to_string)
        };
        let string = |key: &str| string_in(map, key);
        let credential_string = |key: &str| string_in(map, key).or_else(|| string_in(nested, key));
        let strings = |key: &str| {
            map.and_then(|m| m.get(key))
                .and_then(Value::as_array)
                .map(|values| {
                    values
                        .iter()
                        .filter_map(Value::as_str)
                        .map(str::to_string)
                        .collect()
                })
                .unwrap_or_default()
        };
        let flag = |key: &str, default: bool| {
            map.and_then(|m| m.get(key))
                .and_then(Value::as_bool)
                .unwrap_or(default)
        };
        let provider_id = string("providerID");
        let saved_access_field = credential_string("accessToken");
        let saved_session_field = credential_string("sessionKey");
        let saved_session_key = saved_access_field.is_none() && saved_session_field.is_some();
        let saved_access_token = saved_access_field.or(saved_session_field);
        let saved_refresh_token = credential_string("refreshToken");
        CodexConfig {
            card_id: string("cardID").or_else(|| provider_id.clone()),
            display_name: string("displayName"),
            expected_identity_key: string("expectedIdentityKey"),
            initial_account_identity_key: string("initialAccountIdentityKey"),
            candidate_auth_homes: strings("candidateAuthHomes"),
            additional_auth_homes: strings("additionalAuthHomes"),
            keychain_auth_homes: strings("keychainAuthHomes"),
            log_homes: strings("logHomes"),
            peer_homes: strings("peerHomes"),
            allows_keychain_fallback: flag("allowsKeychainFallback", true),
            allows_unattributed_pi_usage: flag("allowsUnattributedPiUsage", true),
            shared_attribution: shared_attribution(map),
            base_provider_id: string("baseProviderID"),
            provider_id,
            saved_access_token,
            saved_refresh_token,
            saved_session_key,
        }
    }

    fn expected_identity(&self) -> Option<String> {
        self.expected_identity_key
            .as_deref()
            .map(str::trim)
            .filter(|v| !v.is_empty())
            .map(str::to_lowercase)
    }

    fn has_saved_credential(&self) -> bool {
        self.saved_access_token.is_some() || self.saved_refresh_token.is_some()
    }

    /// An extra account with its own instance ID must never use the machine's default login.
    fn is_isolated_account(&self) -> bool {
        matches!(
            (&self.base_provider_id, &self.provider_id),
            (Some(base), Some(provider)) if base != provider
        )
    }

    fn has_registered_home(&self) -> bool {
        !self.candidate_auth_homes.is_empty()
            || !self.keychain_auth_homes.is_empty()
            || !self.log_homes.is_empty()
    }
}

fn shared_attribution(map: Option<&serde_json::Map<String, Value>>) -> Option<SharedAttribution> {
    let home = map
        .and_then(|m| m.get("sharedAttributionHome"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())?;
    let identity = map
        .and_then(|m| m.get("sharedAttributionIdentity"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())?;
    let keeps_unattributed = map
        .and_then(|m| m.get("sharedAttributionKeepsUnattributed"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    Some(SharedAttribution {
        home: paths::expand_home(home),
        identity: identity.to_string(),
        keeps_unattributed,
    })
}

pub struct CodexProvider {
    info: ProviderInfo,
    http: Arc<dyn HttpClient>,
    home: PathBuf,
    proxy: CodexProxyScanner,
    router: CodexRouterScanner,
    resolved_identity: Mutex<std::collections::HashMap<String, String>>,
}

impl CodexProvider {
    pub fn live() -> Self {
        CodexProvider {
            info: ProviderInfo {
                id: ID.into(),
                display_name: "Codex".into(),
            },
            http: http::shared(),
            home: paths::home(),
            proxy: CodexProxyScanner::live(paths::home()),
            router: CodexRouterScanner::live(paths::home()),
            resolved_identity: Mutex::new(std::collections::HashMap::new()),
        }
    }

    pub fn new(http: Arc<dyn HttpClient>, home: PathBuf) -> Self {
        CodexProvider {
            info: ProviderInfo {
                id: ID.into(),
                display_name: "Codex".into(),
            },
            proxy: CodexProxyScanner::live(home.clone()),
            router: CodexRouterScanner::live(home.clone()),
            http,
            home,
            resolved_identity: Mutex::new(std::collections::HashMap::new()),
        }
    }

    fn info_for(&self, config: &CodexConfig) -> ProviderInfo {
        ProviderInfo {
            id: config
                .card_id
                .clone()
                .unwrap_or_else(|| self.info.id.clone()),
            display_name: config
                .display_name
                .clone()
                .unwrap_or_else(|| self.info.display_name.clone()),
        }
    }

    fn auth_store(&self, config: &CodexConfig) -> CodexAuthStore {
        CodexAuthStore::live(
            config.expected_identity(),
            config.candidate_auth_homes.clone(),
            config.additional_auth_homes.clone(),
        )
        .with_keychain_auth_homes(&config.keychain_auth_homes)
        .with_saved_credential(
            config.saved_access_token.clone(),
            config.saved_refresh_token.clone(),
        )
        .with_saved_session_key(config.saved_session_key)
        .with_isolated_account(config.is_isolated_account())
    }

    fn log_homes(&self, config: &CodexConfig) -> Vec<PathBuf> {
        let homes: Vec<PathBuf> = if !config.log_homes.is_empty() {
            config
                .log_homes
                .iter()
                .map(|h| paths::expand_home(h))
                .collect()
        } else {
            match crate::host::env_var("CODEX_HOME").filter(|v| !v.trim().is_empty()) {
                Some(value) => value
                    .split(',')
                    .map(str::trim)
                    .filter(|v| !v.is_empty())
                    .map(paths::expand_home)
                    .collect(),
                None => vec![self.home.join(".codex")],
            }
        };
        if homes.is_empty() {
            vec![self.home.join(".codex")]
        } else {
            homes
        }
    }

    fn scanner(&self, config: &CodexConfig) -> CodexSessionScanner {
        let peers = config
            .peer_homes
            .iter()
            .map(|h| paths::expand_home(h))
            .collect();
        // An isolated saved account without its own log homes must not read this PC's shared
        // ~/.codex history. A registered home supplies logHomes and keeps its own history.
        let homes = if config.is_isolated_account() && config.log_homes.is_empty() {
            Vec::new()
        } else {
            self.log_homes(config)
        };
        CodexSessionScanner::new(
            self.home.clone(),
            homes,
            peers,
            config.shared_attribution.clone(),
        )
    }

    fn resolved_identity(&self, info: &ProviderInfo, config: &CodexConfig) -> Option<String> {
        config
            .expected_identity()
            .or_else(|| {
                self.resolved_identity
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(&info.id)
                    .cloned()
            })
            .or_else(|| {
                config
                    .initial_account_identity_key
                    .as_deref()
                    .map(|v| v.trim().to_lowercase())
            })
    }

    fn remember_identity(&self, info: &ProviderInfo, auth: &CodexAuthState) {
        if let Some(identity) = CodexAuthStore::account_identity(&auth.auth) {
            self.resolved_identity
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(info.id.clone(), identity);
        }
    }

    fn has_credentials(&self, config: &CodexConfig) -> bool {
        if config.has_saved_credential() {
            return config.saved_access_token.is_some();
        }
        if config.is_isolated_account() && !config.has_registered_home() {
            return false;
        }
        let auth = self.auth_store(config);
        let file_candidates = match auth.load_auth_candidates() {
            Ok(candidates) => candidates,
            Err(
                CodexAuthError::CredentialsUnreadable
                | CodexAuthError::InvalidAuthPayload
                | CodexAuthError::AccountMismatch,
            ) => return true,
            Err(_) => return false,
        };
        if file_candidates
            .iter()
            .any(CodexAuthState::has_usable_access_token)
        {
            return true;
        }
        if !(config.allows_keychain_fallback || !config.keychain_auth_homes.is_empty()) {
            return false;
        }
        match auth.load_allowed_keychain_auth(None, config.allows_keychain_fallback) {
            Ok(Some(state)) => state.has_usable_access_token(),
            Ok(None) => false,
            Err(
                CodexAuthError::CredentialPermissionRequired
                | CodexAuthError::CredentialsUnreadable
                | CodexAuthError::InvalidAuthPayload
                | CodexAuthError::AccountMismatch,
            ) => true,
            Err(_) => false,
        }
    }

    fn refresh_with_config(&self, ctx: &RefreshContext, config: CodexConfig) -> ProviderSnapshot {
        let info = self.info_for(&config);
        if config.is_isolated_account()
            && !config.has_saved_credential()
            && !config.has_registered_home()
        {
            return ProviderSnapshot::error(
                &info,
                CodexAuthError::NotLoggedIn.message(),
                ErrorCategory::NotLoggedIn,
                ctx.now,
            );
        }
        if ctx.scope.suppresses_live_quota() {
            let mut lines = Vec::new();
            let history = if let Some(identity) = self.resolved_identity(&info, &config) {
                self.append_local_usage(&info, &config, ctx, &mut lines, Some(&identity))
            } else {
                None
            };
            MetricLine::append_no_data_if_needed(&mut lines);
            return ProviderSnapshot::new(&info, None, lines, ctx.now).with_usage_history(history);
        }

        let auth = self.auth_store(&config);
        let (file_candidates, mut last_fallback) = match auth.load_auth_candidates() {
            Ok(candidates) => (candidates, None),
            Err(error) => (Vec::new(), Some(error)),
        };
        let allow_default_keychain = config.allows_keychain_fallback
            && !matches!(
                last_fallback,
                Some(CodexAuthError::CredentialsUnreadable | CodexAuthError::InvalidAuthPayload)
            );
        for candidate in file_candidates {
            if ctx.is_cancelled() {
                return cancelled_snapshot(&info, ctx);
            }
            match self.probe(ctx, &info, &config, &auth, candidate) {
                Ok(snapshot) => return snapshot,
                Err(ProbeFailure::Auth(error)) if error.allows_auth_fallback() => {
                    last_fallback = Some(error);
                    continue;
                }
                Err(ProbeFailure::Auth(error)) => {
                    return self.local_only_snapshot(&info, &config, ctx, error)
                }
                Err(ProbeFailure::Cancelled) => return cancelled_snapshot(&info, ctx),
                Err(ProbeFailure::Usage(error)) => {
                    return self.usage_failure_snapshot(&info, &config, ctx, error)
                }
            }
        }

        let may_use_keychain =
            !config.is_isolated_account() || !config.keychain_auth_homes.is_empty();
        if may_use_keychain && (allow_default_keychain || !config.keychain_auth_homes.is_empty()) {
            match auth.load_allowed_keychain_auth(Some(ctx), allow_default_keychain) {
                Ok(Some(candidate)) if auth.matches_expected_account(&candidate.auth) => {
                    match self.probe(ctx, &info, &config, &auth, candidate) {
                        Ok(snapshot) => return snapshot,
                        Err(ProbeFailure::Cancelled) => return cancelled_snapshot(&info, ctx),
                        Err(ProbeFailure::Auth(error)) => last_fallback = Some(error),
                        Err(ProbeFailure::Usage(error)) => {
                            return self.usage_failure_snapshot(&info, &config, ctx, error)
                        }
                    }
                }
                Ok(_) => {}
                Err(CodexAuthError::CredentialPermissionRequired) => {
                    return ProviderSnapshot::error(
                        &info,
                        CodexAuthError::CredentialPermissionRequired.message(),
                        ErrorCategory::CredentialAccess,
                        ctx.now,
                    )
                }
                Err(error) => last_fallback = Some(error),
            }
        }
        self.local_only_snapshot(
            &info,
            &config,
            ctx,
            last_fallback.unwrap_or(CodexAuthError::NotLoggedIn),
        )
    }

    fn probe(
        &self,
        ctx: &RefreshContext,
        info: &ProviderInfo,
        config: &CodexConfig,
        auth: &CodexAuthStore,
        initial: CodexAuthState,
    ) -> Result<ProviderSnapshot, ProbeFailure> {
        if ctx.is_cancelled() {
            return Err(ProbeFailure::Cancelled);
        }
        let mut state = initial;
        if !auth.matches_expected_account(&state.auth) {
            return Err(ProbeFailure::Auth(CodexAuthError::TokenConflict));
        }
        self.remember_identity(info, &state);
        let Some(mut access_token) = state
            .auth
            .tokens
            .as_ref()
            .and_then(|t| t.access_token.clone())
            .filter(|v| !v.is_empty())
        else {
            if state.auth.api_key.as_deref().is_some_and(|v| !v.is_empty()) {
                return Err(ProbeFailure::Auth(CodexAuthError::UsageApiKey));
            }
            return Err(ProbeFailure::Auth(CodexAuthError::NotLoggedIn));
        };

        if auth.needs_refresh(&state.auth) {
            if let Ok(Some(live)) = self.reload_live_auth(&state, auth) {
                if let Some(token) = live
                    .auth
                    .tokens
                    .as_ref()
                    .and_then(|t| t.access_token.clone())
                    .filter(|v| !v.is_empty())
                {
                    state = live;
                    access_token = token;
                }
            }
        }
        if auth.needs_refresh(&state.auth) {
            if let Some(refresh_token) = state
                .auth
                .tokens
                .as_ref()
                .and_then(|t| t.refresh_token.clone())
                .filter(|v| !v.is_empty())
            {
                access_token = self.rotate(ctx, &state, &refresh_token, auth)?;
            }
        }
        if !auth.matches_expected_account(&state.auth) {
            return Err(ProbeFailure::Auth(CodexAuthError::TokenConflict));
        }
        self.remember_identity(info, &state);

        let response = self.fetch_usage_with_retry(ctx, &mut state, &access_token, auth)?;
        #[cfg(all(target_os = "macos", not(test)))]
        let quota_measured_at = crate::context::now_timestamp();
        let current_token = state
            .auth
            .tokens
            .as_ref()
            .and_then(|t| t.access_token.clone())
            .unwrap_or(access_token);
        let account_id = state
            .auth
            .tokens
            .as_ref()
            .and_then(|t| t.account_id.clone());
        let reset_credits = if mapper::should_fetch_reset_credits(&response) {
            CodexClient::new(self.http.clone())
                .fetch_reset_credits(&current_token, account_id.as_deref(), &ctx.cancel)
                .ok()
        } else {
            None
        };
        let data_account_id = serde_json::from_slice::<Value>(&response.body)
            .ok()
            .and_then(|value| {
                value
                    .get("account_id")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|value| !value.is_empty())
                    .map(str::to_lowercase)
            });
        let mut mapped = map_usage_response(&response, reset_credits.as_ref(), ctx.now)
            .map_err(ProbeFailure::Usage)?;
        if ctx.identity_probe {
            let state_identity = CodexAuthStore::account_identity(&state.auth);
            let identity = match (state_identity, data_account_id) {
                (Some(state_id), Some(data_id)) if state_id.eq_ignore_ascii_case(&data_id) => {
                    Some(state_id)
                }
                (Some(_), Some(_)) => None,
                (Some(state_id), None) => Some(state_id),
                (None, Some(data_id)) => Some(data_id),
                (None, None) => None,
            };
            if let Some(identity) = identity {
                ctx.set_observed_identity_key(identity);
            }
        }

        #[cfg(all(target_os = "macos", not(test)))]
        if !ctx.is_cancelled() {
            if let Some(account) = CodexAuthStore::account_identity(&state.auth) {
                quota_speed::annotate(
                    &account,
                    &response,
                    quota_measured_at,
                    mapped.plan.as_deref(),
                    &mut mapped.lines,
                );
            }
        }
        let history = if ctx.scope.skips_local_accounting() {
            None
        } else {
            let identity = self.resolved_identity(info, config);
            self.append_local_usage(info, config, ctx, &mut mapped.lines, identity.as_deref())
        };
        MetricLine::append_no_data_if_needed(&mut mapped.lines);
        Ok(
            ProviderSnapshot::new(info, mapped.plan, mapped.lines, ctx.now)
                .with_usage_history(history),
        )
    }

    fn fetch_usage_with_retry(
        &self,
        ctx: &RefreshContext,
        state: &mut CodexAuthState,
        access_token: &str,
        auth: &CodexAuthStore,
    ) -> Result<http::Response, ProbeFailure> {
        let client = CodexClient::new(self.http.clone());
        let account_id = state
            .auth
            .tokens
            .as_ref()
            .and_then(|t| t.account_id.clone());
        let first = client
            .fetch_usage(access_token, account_id.as_deref(), &ctx.cancel)
            .map_err(ProbeFailure::Usage)?;
        if first.status != 401 && first.status != 403 {
            return Ok(first);
        }
        if let Ok(Some(live)) = self.reload_live_auth(state, auth) {
            if let Some(token) = live
                .auth
                .tokens
                .as_ref()
                .and_then(|t| t.access_token.clone())
            {
                if token != *access_token && live.auth.tokens == state.auth.tokens {
                    *state = live;
                    let response = client
                        .fetch_usage(&token, account_id.as_deref(), &ctx.cancel)
                        .map_err(ProbeFailure::Usage)?;
                    if response.status != 401 && response.status != 403 {
                        return Ok(response);
                    }
                }
            }
        }
        let refresh_token = state
            .auth
            .tokens
            .as_ref()
            .and_then(|t| t.refresh_token.clone())
            .filter(|v| !v.is_empty())
            .ok_or(ProbeFailure::Auth(CodexAuthError::TokenExpired))?;
        let token = self.rotate(ctx, state, &refresh_token, auth)?;
        let response = client
            .fetch_usage(&token, account_id.as_deref(), &ctx.cancel)
            .map_err(ProbeFailure::Usage)?;
        if response.status == 401 || response.status == 403 {
            return Err(ProbeFailure::Auth(CodexAuthError::TokenExpired));
        }
        Ok(response)
    }

    fn reload_live_auth(
        &self,
        state: &CodexAuthState,
        auth: &CodexAuthStore,
    ) -> Result<Option<CodexAuthState>, CodexAuthError> {
        let candidate = match &state.source {
            CodexAuthSource::File(path) => auth.load_auth(path)?,
            CodexAuthSource::Keychain(account) => auth.load_keychain_account(account, None)?,
            CodexAuthSource::ProviderAccount => Some(state.clone()),
        };
        Ok(candidate.filter(|candidate| auth.matches_expected_account(&candidate.auth)))
    }

    fn rotate(
        &self,
        ctx: &RefreshContext,
        state: &CodexAuthState,
        refresh_token: &str,
        auth: &CodexAuthStore,
    ) -> Result<String, ProbeFailure> {
        let original = state.clone();
        let response = CodexClient::new(self.http.clone())
            .refresh_token(refresh_token, &ctx.cancel)
            .map_err(|error| match auth_error_for_refresh(&error) {
                Some(error) => ProbeFailure::Auth(error),
                None => match error {
                    CodexRefreshError::Usage(error) => ProbeFailure::Usage(error),
                    CodexRefreshError::Auth(error) => ProbeFailure::Auth(error),
                },
            })?;
        let mut refreshed = state.clone();
        let tokens = refreshed.auth.tokens.get_or_insert_with(Default::default);
        tokens.access_token = Some(response.access_token.clone());
        if let Some(rotate) = response.refresh_token {
            tokens.refresh_token = Some(rotate);
        }
        if let Some(id_token) = response.id_token {
            tokens.id_token = Some(id_token);
        }
        refreshed.auth.last_refresh = Some(format_iso8601(ctx.now));
        if !auth.matches_expected_account(&refreshed.auth) {
            return Err(ProbeFailure::Auth(CodexAuthError::TokenConflict));
        }
        match auth.save(ctx, &refreshed, &original) {
            Ok(()) => {}
            Err(
                CodexAuthError::TokenConflict
                | CodexAuthError::CredentialPermissionRequired
                | CodexAuthError::CredentialsUnreadable
                | CodexAuthError::InvalidAuthPayload,
            ) => return Err(ProbeFailure::Auth(auth_error_for_save(&refreshed, auth))),
            Err(error) => {
                qlog!(
                    Error,
                    plugin_tag(ID),
                    "failed to persist rotated Codex credentials: {error:?}"
                );
            }
        }
        Ok(response.access_token)
    }

    fn append_local_usage(
        &self,
        info: &ProviderInfo,
        config: &CodexConfig,
        ctx: &RefreshContext,
        lines: &mut Vec<MetricLine>,
        account_identity: Option<&str>,
    ) -> Option<ProviderUsageHistory> {
        if ctx.is_cancelled() {
            return None;
        }
        if config.is_isolated_account() && config.log_homes.is_empty() {
            return None;
        }
        let pricing = pricing::shared().current(ctx.skip_model_catalog_refresh);
        let days_back = UsageHistoryWindow::lifetime_days(ctx.now, DayZone::Local);
        let scanner = self.scanner(config);
        let native = match scanner.scan_result(days_back, ctx.now, &pricing, &ctx.cancel) {
            CodexScanResult::Complete(scan) => scan,
            CodexScanResult::Incomplete => return None,
        };
        if ctx.is_cancelled() {
            return None;
        }
        let proxy = match self.proxy.scan_result(
            account_identity,
            days_back,
            ctx.now,
            &pricing,
            &ctx.cancel,
        ) {
            CodexProxyScanResult::Complete(scan) => scan,
            CodexProxyScanResult::Incomplete => return None,
        };
        if ctx.is_cancelled() {
            return None;
        }
        // Multi-account cards prefer CodexRouter's stamped metering, because a shared `~/.codex`
        // tree mixes accounts. Single/default cards keep logs -> FCC -> router, so native rollouts
        // still win when the router ledger is absent.
        // Older Router events predate account stamps. Only the shared rollout owner
        // may fold them alongside its own stamped events. Peer cards stay scoped.
        let include_unstamped = account_identity.is_none()
            || config.shared_attribution.as_ref().is_some_and(|owner| {
                owner.keeps_unattributed
                    && account_identity.is_some_and(|id| id.eq_ignore_ascii_case(&owner.identity))
            });
        let router_scan = match self.router.scan_result(
            account_identity,
            include_unstamped,
            days_back,
            ctx.now,
            &pricing,
            &ctx.cancel,
        ) {
            CodexRouterScanResult::Complete(scan) => scan,
            CodexRouterScanResult::Incomplete => return None,
        };
        if ctx.is_cancelled() {
            return None;
        }
        let partial_days = router_scan
            .as_ref()
            .and_then(|scan| scan.unmeasured_usage_days.clone())
            .unwrap_or_default();
        let model_identity =
            |model: &str| crate::accounting::codex_cross_source_model_identity(model, &pricing);
        let (core_scan, used_logs, used_proxy, used_router) = if account_identity.is_some() {
            let (router_then_logs, used_logs) =
                DailyUsageAccumulator::merged_preferring_primary_by_model(
                    router_scan.as_ref(),
                    &[native.as_ref()],
                    &model_identity,
                );
            let (with_proxy, used_proxy) =
                DailyUsageAccumulator::merged_preferring_primary_by_model(
                    router_then_logs.as_ref(),
                    &[proxy.as_ref()],
                    &model_identity,
                );
            (with_proxy, used_logs, used_proxy, router_scan.is_some())
        } else {
            let (logs_and_proxy, used_proxy) =
                DailyUsageAccumulator::merged_preferring_primary_by_model(
                    native.as_ref(),
                    &[proxy.as_ref()],
                    &model_identity,
                );
            let (all, used_router) = DailyUsageAccumulator::merged_preferring_primary_by_model(
                logs_and_proxy.as_ref(),
                &[router_scan.as_ref()],
                &model_identity,
            );
            (all, native.is_some(), used_proxy, used_router)
        };
        let pi = if config.allows_unattributed_pi_usage {
            match PiUsageScanner::live().scan_result(
                &info.id,
                days_back,
                ctx.now,
                &pricing,
                &ctx.cancel,
            ) {
                PiScanResult::Complete(scan) => scan,
                PiScanResult::Incomplete => return None,
            }
        } else {
            None
        };
        #[cfg(all(target_os = "macos", not(test)))]
        if let Some(account) = account_identity.filter(|_| !ctx.is_cancelled()) {
            let native_events = scanner.recent_quota_events(ctx.now);
            let routed_events =
                self.router
                    .recent_quota_events(account, include_unstamped, days_back, ctx.now);
            let recent_external_usage = [proxy.as_ref(), pi.as_ref()]
                .into_iter()
                .flatten()
                .any(|scan| quota_speed::recent_external(scan, ctx.now));
            quota_speed::learn(
                account,
                &self.home,
                ctx.now,
                native_events.as_deref().map(Vec::as_slice),
                routed_events.as_deref().map(Vec::as_slice),
                &pricing,
                recent_external_usage,
            );
        }
        let saw_pi = pi.is_some();
        let scan = DailyUsageAccumulator::merged(&[core_scan, pi], None)?;
        let source_names = [
            used_logs.then_some("Codex logs"),
            used_proxy.then_some("FCC proxy"),
            used_router.then_some("Codex Router"),
            saw_pi.then_some("pi"),
        ]
        .into_iter()
        .flatten()
        .collect::<Vec<_>>();
        let note = if partial_days.is_empty() {
            format!("From your {}", source_names.join(", "))
        } else {
            qlog!(
                Warn,
                plugin_tag(ID),
                "Some Router requests have no token measurements; affected daily totals are partial"
            );
            format!(
                "From your {}. Some routed requests have no token measurements; totals include measured requests only.",
                source_names.join(", ")
            )
        };
        let opts = TokenUsageOptions {
            estimated: true,
            unknown_models_by_day: scan.unknown_models_by_day.clone(),
            model_usage: scan.model_usage.clone(),
            model_source_note: Some(note.clone()),
            partial_days: partial_days.clone(),
            api_estimate_by_day: scan.api_estimate_by_day.clone(),
            estimated_cost_days: scan.estimated_cost_days.clone(),
        };
        append_token_usage(&scan.series, lines, ctx.now, &opts);
        append_usage_trend(&scan.series, lines, ctx.now, &note, &partial_days, None);
        Some(ProviderUsageHistory {
            series: scan.series,
            model_usage: scan.model_usage,
            unknown_models_by_day: scan.unknown_models_by_day,
            api_estimate_by_day: scan.api_estimate_by_day,
            api_estimate_incomplete_days: scan.api_estimate_incomplete_days,
            partial_days: (!partial_days.is_empty()).then_some(partial_days),
            estimated_cost_days: scan.estimated_cost_days,
        })
    }

    fn local_history(
        &self,
        config: &CodexConfig,
        ctx: &RefreshContext,
        info: &ProviderInfo,
    ) -> Option<ProviderUsageHistory> {
        if ctx.scope.skips_local_accounting() {
            return None;
        }
        let mut lines = Vec::new();
        let identity = self.resolved_identity(info, config);
        self.append_local_usage(info, config, ctx, &mut lines, identity.as_deref())
    }

    fn usage_failure_snapshot(
        &self,
        info: &ProviderInfo,
        config: &CodexConfig,
        ctx: &RefreshContext,
        error: CodexUsageError,
    ) -> ProviderSnapshot {
        if ctx.is_cancelled() {
            return cancelled_snapshot(info, ctx);
        }
        let category = match error {
            CodexUsageError::ConnectionFailed => ErrorCategory::Network,
            CodexUsageError::InvalidResponse => ErrorCategory::Decoding,
            CodexUsageError::RequestFailed(status) => ErrorCategory::http(status),
        };
        let local = self.local_history(config, ctx, info);
        ProviderSnapshot::error(info, &error.message(), category, ctx.now).with_usage_history(local)
    }

    fn local_only_snapshot(
        &self,
        info: &ProviderInfo,
        config: &CodexConfig,
        ctx: &RefreshContext,
        error: CodexAuthError,
    ) -> ProviderSnapshot {
        let mut lines = Vec::new();
        let history = if ctx.scope.skips_local_accounting() {
            None
        } else {
            let identity = self.resolved_identity(info, config);
            self.append_local_usage(info, config, ctx, &mut lines, identity.as_deref())
        };
        MetricLine::append_no_data_if_needed(&mut lines);
        let mut snapshot =
            ProviderSnapshot::new(info, None, lines, ctx.now).with_usage_history(history);
        snapshot.warning = Some(format!(
            "Live Codex limits unavailable: {}",
            error.message()
        ));
        if error == CodexAuthError::AccountMismatch {
            snapshot.clears_prior_menu_bar_quota_state = Some(true);
        }
        snapshot
    }
}

impl ProviderRuntime for CodexProvider {
    fn info(&self) -> &ProviderInfo {
        &self.info
    }

    fn has_local_credentials(&self) -> bool {
        self.has_credentials(&CodexConfig::from_value(None))
    }

    fn has_local_credentials_with_config(&self, config: Option<&Value>) -> bool {
        self.has_credentials(&CodexConfig::from_value(config))
    }

    fn refresh(&self, ctx: &RefreshContext) -> ProviderSnapshot {
        self.refresh_with_config(ctx, CodexConfig::from_value(ctx.config.as_ref()))
    }

    fn unload_caches(&self) {
        self.resolved_identity
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
    }
}

fn auth_error_for_save(state: &CodexAuthState, _auth: &CodexAuthStore) -> CodexAuthError {
    if state.has_usable_access_token() {
        CodexAuthError::TokenConflict
    } else {
        CodexAuthError::CredentialsUnreadable
    }
}

enum ProbeFailure {
    Auth(CodexAuthError),
    Usage(CodexUsageError),
    Cancelled,
}

#[cfg(test)]
mod tests {
    use super::auth::keychain_account_for_codex_home;
    use super::*;
    use serde_json::json;

    #[test]
    fn config_reads_account_card_fields() {
        let config = CodexConfig::from_value(Some(&json!({
            "cardID": "codex-work",
            "displayName": "Codex Work",
            "expectedIdentityKey": "ACCT",
            "candidateAuthHomes": ["/tmp/a"],
            "logHomes": ["/tmp/a"],
            "allowsKeychainFallback": false
        })));
        assert_eq!(config.card_id.as_deref(), Some("codex-work"));
        assert_eq!(config.expected_identity().as_deref(), Some("acct"));
        assert_eq!(config.candidate_auth_homes, vec!["/tmp/a"]);
        assert!(!config.allows_keychain_fallback);
    }

    #[test]
    fn identity_falls_back_to_the_initial_default() {
        let provider = CodexProvider::new(
            http::mock::MockClient::new(Vec::new()),
            PathBuf::from("/tmp/x"),
        );
        let config = CodexConfig::from_value(Some(&json!({"initialAccountIdentityKey": "Acct"})));
        let info = provider.info_for(&config);
        assert_eq!(
            provider.resolved_identity(&info, &config).as_deref(),
            Some("acct")
        );
    }

    struct CodexHomeEnvHost;

    impl crate::host::Host for CodexHomeEnvHost {
        fn log(&self, _level: crate::host::LogLevel, _tag: &str, _message: &str) {}

        fn log_level(&self) -> crate::host::LogLevel {
            crate::host::LogLevel::Error
        }

        fn secure_read(
            &self,
            _request: &crate::host::SecureReadRequest,
        ) -> crate::host::SecureReadOutcome {
            crate::host::SecureReadOutcome::NotFound
        }

        fn env_var(&self, name: &str) -> Option<String> {
            (name == "CODEX_HOME").then(|| "/tmp/host-login-shell-codex".to_string())
        }
    }

    #[test]
    fn default_log_homes_use_the_host_environment() {
        crate::host::with_test_host(Arc::new(CodexHomeEnvHost), || {
            let provider = CodexProvider::new(
                http::mock::MockClient::new(Vec::new()),
                PathBuf::from("/tmp/process-home"),
            );
            let config = CodexConfig::from_value(None);
            assert_eq!(
                provider.log_homes(&config),
                vec![PathBuf::from("/tmp/host-login-shell-codex")]
            );
        });
    }

    #[test]
    fn skips_reset_credits_only_on_usage_failure_and_preserves_dedicated_authority() {
        let stamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let home = std::env::temp_dir().join(format!(
            "quotabar-codex-reset-skip-{}-{stamp}",
            std::process::id()
        ));
        std::fs::create_dir_all(&home).unwrap();
        std::fs::write(
            home.join("auth.json"),
            r#"{"tokens":{"access_token":"token","account_id":"ACCT-RESET"}}"#,
        )
        .unwrap();
        let config = CodexConfig {
            card_id: Some("codex".into()),
            display_name: None,
            expected_identity_key: Some("acct-reset".into()),
            initial_account_identity_key: None,
            candidate_auth_homes: vec![home.to_string_lossy().into_owned()],
            additional_auth_homes: vec![],
            keychain_auth_homes: vec![],
            log_homes: vec![home.to_string_lossy().into_owned()],
            peer_homes: vec![],
            allows_keychain_fallback: false,
            allows_unattributed_pi_usage: false,
            shared_attribution: None,
            base_provider_id: None,
            provider_id: None,
            saved_access_token: None,
            saved_refresh_token: None,
            saved_session_key: false,
        };
        let mut ctx = RefreshContext::new(crate::context::Scope::PanelMeters);
        ctx.now = 1_800_000_000.0;

        let failed_http = http::mock::MockClient::new(vec![
            Ok(http::mock::MockClient::json(429, "{}").unwrap()),
            Ok(http::mock::MockClient::json(200, r#"{"available_count":1}"#).unwrap()),
        ]);
        let failed = CodexProvider::new(failed_http.clone(), home.clone())
            .refresh_with_config(&ctx, config.clone());
        assert_eq!(failed.error_category, Some(ErrorCategory::RateLimited));
        assert_eq!(failed_http.requests.lock().unwrap().len(), 1);

        let zero_http = http::mock::MockClient::new(vec![
            Ok(http::mock::MockClient::json(
                200,
                r#"{"rate_limit_reset_credits":{"available_count":0}}"#,
            )
            .unwrap()),
            Ok(http::mock::MockClient::json(
                200,
                r#"{"available_count":1,"credits":[{"status":"available","expires_at":1800003600}]}"#,
            )
            .unwrap()),
        ]);
        let zero = CodexProvider::new(zero_http.clone(), home.clone())
            .refresh_with_config(&ctx, config.clone());
        assert_eq!(zero.error_category, None);
        let zero_requests = zero_http.requests.lock().unwrap();
        assert_eq!(zero_requests.len(), 2);
        assert_eq!(zero_requests[0].url, client::USAGE_URL);
        assert_eq!(zero_requests[1].url, client::RESET_CREDITS_URL);
        drop(zero_requests);
        assert!(matches!(
            zero.lines.iter().find(|line| line.label() == "Rate Limit Resets"),
            Some(MetricLine::Values { values, expiries_at, .. })
                if values.len() == 1 && values[0].number == 1.0
                    && expiries_at == &[1_800_003_600.0]
        ));

        let positive_http = http::mock::MockClient::new(vec![
            Ok(http::mock::MockClient::json(
                200,
                r#"{"rate_limit_reset_credits":{"available_count":1}}"#,
            )
            .unwrap()),
            Ok(http::mock::MockClient::json(200, r#"{"available_count":1}"#).unwrap()),
        ]);
        let _ = CodexProvider::new(positive_http.clone(), home.clone())
            .refresh_with_config(&ctx, config);
        let positive_requests = positive_http.requests.lock().unwrap();
        assert_eq!(positive_requests.len(), 2);
        assert_eq!(positive_requests[1].url, client::RESET_CREDITS_URL);
        drop(positive_requests);

        std::fs::remove_dir_all(&home).ok();
    }

    #[test]
    fn transport_usage_failure_is_network_not_a_login_prompt() {
        let stamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let home = std::env::temp_dir().join(format!(
            "quotabar-codex-network-{}-{stamp}",
            std::process::id()
        ));
        std::fs::create_dir_all(&home).unwrap();
        std::fs::write(
            home.join("auth.json"),
            r#"{"tokens":{"access_token":"token","account_id":"ACCT-NETWORK"}}"#,
        )
        .unwrap();
        let http =
            http::mock::MockClient::new(vec![Err(http::HttpError::Transport("offline".into()))]);
        let provider = CodexProvider::new(http.clone(), home.clone());
        let config = CodexConfig {
            card_id: Some("codex".into()),
            display_name: None,
            expected_identity_key: Some("acct-network".into()),
            initial_account_identity_key: None,
            candidate_auth_homes: vec![home.to_string_lossy().into_owned()],
            additional_auth_homes: vec![],
            keychain_auth_homes: vec![],
            log_homes: vec![home.to_string_lossy().into_owned()],
            peer_homes: vec![],
            allows_keychain_fallback: false,
            allows_unattributed_pi_usage: false,
            shared_attribution: None,
            base_provider_id: None,
            provider_id: None,
            saved_access_token: None,
            saved_refresh_token: None,
            saved_session_key: false,
        };
        let ctx = RefreshContext::new(crate::context::Scope::PanelMeters);
        let snapshot = provider.refresh_with_config(&ctx, config);

        assert_eq!(snapshot.error_category, Some(ErrorCategory::Network));
        assert_eq!(snapshot.warning, None);
        assert!(
            !snapshot
                .lines
                .iter()
                .any(|line| format!("{line:?}").contains("Run `codex`")),
            "network failure must not masquerade as a login warning: {:?}",
            snapshot.lines
        );
        let requests = http.requests.lock().unwrap();
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0].url, client::USAGE_URL);
        std::fs::remove_dir_all(&home).ok();
    }

    struct RecordingKeychainHost {
        exact_account: String,
        scoped_value: Option<String>,
        requests: std::sync::Mutex<Vec<crate::host::SecureAccount>>,
    }

    impl crate::host::Host for RecordingKeychainHost {
        fn log(&self, _level: crate::host::LogLevel, _tag: &str, _message: &str) {}

        fn log_level(&self) -> crate::host::LogLevel {
            crate::host::LogLevel::Error
        }

        fn secure_read(
            &self,
            request: &crate::host::SecureReadRequest,
        ) -> crate::host::SecureReadOutcome {
            self.requests.lock().unwrap().push(request.account.clone());
            match (&request.account, &self.scoped_value) {
                (crate::host::SecureAccount::Named(account), Some(value))
                    if account == &self.exact_account =>
                {
                    crate::host::SecureReadOutcome::Found {
                        value: value.clone(),
                    }
                }
                _ => crate::host::SecureReadOutcome::NotFound,
            }
        }
    }

    #[test]
    fn unscoped_unreadable_or_invalid_file_does_not_switch_to_default_keychain() {
        let stamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let home = std::env::temp_dir().join(format!(
            "quotabar-codex-invalid-file-{}-{stamp}",
            std::process::id()
        ));
        std::fs::create_dir_all(&home).unwrap();
        std::fs::write(home.join("auth.json"), "not-json").unwrap();
        let canonical_home = std::fs::canonicalize(&home).unwrap();
        let exact_account = keychain_account_for_codex_home(&canonical_home);
        let host = Arc::new(RecordingKeychainHost {
            exact_account: exact_account.clone(),
            scoped_value: Some(
                r#"{"tokens":{"access_token":"token","account_id":"ACCT-KEYCHAIN"}}"#.into(),
            ),
            requests: std::sync::Mutex::new(vec![]),
        });

        let make_config = |keychain_homes: Vec<String>| CodexConfig {
            card_id: Some("codex".into()),
            display_name: None,
            expected_identity_key: Some("acct-keychain".into()),
            initial_account_identity_key: None,
            candidate_auth_homes: vec![canonical_home.to_string_lossy().into_owned()],
            additional_auth_homes: vec![],
            keychain_auth_homes: keychain_homes,
            log_homes: vec![canonical_home.to_string_lossy().into_owned()],
            peer_homes: vec![],
            allows_keychain_fallback: true,
            allows_unattributed_pi_usage: false,
            shared_attribution: None,
            base_provider_id: None,
            provider_id: None,
            saved_access_token: None,
            saved_refresh_token: None,
            saved_session_key: false,
        };

        crate::host::with_test_host(host.clone(), || {
            let http = http::mock::MockClient::new(vec![]);
            let provider = CodexProvider::new(http, canonical_home.clone());
            let ctx = RefreshContext::new(crate::context::Scope::PanelMeters);
            let snapshot = provider.refresh_with_config(&ctx, make_config(vec![]));
            assert!(
                snapshot
                    .warning
                    .as_deref()
                    .is_some_and(|warning| warning.contains("unreadable sign-in data")),
                "invalid explicit file must stay an invalid-credential warning: {:?}",
                snapshot.warning
            );
            assert!(
                host.requests.lock().unwrap().is_empty(),
                "broken file evidence must not fall through to the unscoped default Keychain"
            );

            let http = http::mock::MockClient::new(vec![]);
            let provider = CodexProvider::new(http, canonical_home.clone());
            let snapshot = provider.refresh_with_config(
                &ctx,
                make_config(vec![canonical_home.to_string_lossy().into_owned()]),
            );
            assert_eq!(snapshot.error_category, Some(ErrorCategory::Network));
            assert_eq!(
                host.requests.lock().unwrap().as_slice(),
                &[crate::host::SecureAccount::Named(exact_account.clone())],
                "the explicitly registered same home may use only its exact scoped item"
            );
        });
        std::fs::remove_dir_all(&home).ok();
    }

    #[test]
    fn local_usage_folds_fcc_proxy_and_router_through_the_provider() {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs_f64();
        let stamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let home = std::env::temp_dir().join(format!(
            "quotabar-codex-port-{}-{stamp}",
            std::process::id()
        ));
        std::fs::create_dir_all(home.join(".codex/codex-router")).unwrap();
        let identity = "1118f6f1-8697-4e7b-9112-1771b3e36099";
        let fingerprint = CodexProxyScanner::account_fingerprint(Some(identity)).unwrap();
        let day = crate::accounting::day_key(now - 60.0);

        let database = home.join("usage.db");
        crate::sqlite::execute(
            &database,
            &format!(
                "CREATE TABLE usage_events (provider_id TEXT, local_day TEXT, model TEXT, \
                 input_tokens INTEGER, output_tokens INTEGER, cache_read_input_tokens INTEGER, \
                 cache_creation_input_tokens INTEGER, source TEXT, account_fingerprint TEXT);\
                 INSERT INTO usage_events VALUES ('openai', '{day}', 'gpt-5', 100, 0, 0, 0, 'fcc_proxy', '{fingerprint}');"
            ),
        )
        .unwrap();
        let ledger = home.join(".codex/codex-router/usage-events.jsonl");
        std::fs::write(
            &ledger,
            format!(
                "{}\n{}\n",
                json!({
                    "at": crate::time::format_iso8601(now - 60.0),
                    "model": "gpt-5-mini",
                    "provider": "openai",
                    "status": 200,
                    "inputTokens": 25,
                    "outputTokens": 5,
                    "totalTokens": 30,
                    "accountFingerprint": fingerprint,
                }),
                json!({
                    "at": crate::time::format_iso8601(now - 65.0),
                    "model": "gpt-5-mini",
                    "provider": "openai",
                    "status": 200,
                    "inputTokens": 40,
                    "outputTokens": 2,
                    "totalTokens": 42
                })
            ),
        )
        .unwrap();

        let mut provider =
            CodexProvider::new(http::mock::MockClient::new(Vec::new()), home.clone());
        provider.proxy = CodexProxyScanner::new(home.clone(), vec![database]);
        provider.router = CodexRouterScanner::new(home.clone(), vec![ledger], vec![]);
        let config = CodexConfig {
            card_id: Some("codex".into()),
            display_name: None,
            expected_identity_key: Some(identity.into()),
            initial_account_identity_key: None,
            candidate_auth_homes: vec![home.display().to_string()],
            additional_auth_homes: vec![],
            keychain_auth_homes: vec![],
            log_homes: vec![home.display().to_string()],
            peer_homes: vec![],
            allows_keychain_fallback: false,
            allows_unattributed_pi_usage: false,
            shared_attribution: None,
            base_provider_id: None,
            provider_id: None,
            saved_access_token: None,
            saved_refresh_token: None,
            saved_session_key: false,
        };
        let info = provider.info_for(&config);
        let mut ctx = RefreshContext::new(crate::context::Scope::Full);
        ctx.now = now;
        ctx.skip_model_catalog_refresh = true;
        let mut lines = Vec::new();
        let history = provider
            .append_local_usage(&info, &config, &ctx, &mut lines, Some(identity))
            .expect("history");

        assert_eq!(
            history
                .series
                .daily
                .iter()
                .map(|day| day.total_tokens)
                .sum::<i64>(),
            130
        );
        let models: std::collections::BTreeSet<_> = history
            .model_usage
            .as_ref()
            .expect("model usage")
            .daily
            .iter()
            .flat_map(|day| day.models.iter().map(|model| model.model.clone()))
            .collect();
        assert!(models.contains("gpt-5"), "native proxy rows: {models:?}");
        assert!(models.contains("gpt-5-mini"), "router rows: {models:?}");
        let note = lines
            .iter()
            .find_map(|line| match line {
                MetricLine::Chart { note, .. } => note.clone(),
                _ => None,
            })
            .unwrap_or_default();
        assert!(
            note.contains("FCC proxy") && note.contains("Codex Router"),
            "{note}"
        );
        let mut owner = config;
        owner.shared_attribution = Some(SharedAttribution {
            home: home.clone(),
            identity: identity.into(),
            keeps_unattributed: true,
        });
        let shared = provider
            .append_local_usage(&info, &owner, &ctx, &mut Vec::new(), Some(identity))
            .expect("shared home history");
        assert_eq!(
            shared
                .series
                .daily
                .iter()
                .map(|d| d.total_tokens)
                .sum::<i64>(),
            172
        );
        std::fs::remove_dir_all(&home).ok();
    }

    fn usage_ok_body() -> String {
        json!({
            "plan_type": "plus",
            "rate_limit": {
                "primary_window": {
                    "used_percent": 6,
                    "reset_at": 1_900_000_000,
                    "limit_window_seconds": 18000
                },
                "secondary_window": {
                    "used_percent": 24,
                    "reset_at": 1_900_400_000,
                    "limit_window_seconds": 604800
                }
            }
        })
        .to_string()
    }

    fn saved_account_config(access: &str, refresh: &str) -> Value {
        json!({
            "providerID": "codex:work",
            "baseProviderID": "codex",
            "cardID": "codex:work",
            "credentialSource": "saved",
            "allowsKeychainFallback": false,
            "credential": {
                "accessToken": access,
                "refreshToken": refresh
            }
        })
    }

    #[test]
    fn saved_access_token_authenticates_without_local_login() {
        let home = tempfile::tempdir().unwrap();
        let http = http::mock::MockClient::new(vec![
            Ok(http::mock::MockClient::json(200, &usage_ok_body()).unwrap()),
            Ok(http::mock::MockClient::json(200, r#"{"available_count":0}"#).unwrap()),
        ]);
        let provider = CodexProvider::new(http.clone(), home.path().to_path_buf());
        let mut ctx = RefreshContext::new(crate::context::Scope::PanelMeters);
        ctx.now = 1_800_000_000.0;
        ctx.config = Some(saved_account_config("saved-access", "saved-refresh"));
        let snapshot = provider.refresh(&ctx);
        assert_eq!(snapshot.error_category, None, "{:?}", snapshot.lines);
        assert!(!snapshot.lines.is_empty());
        let requests = http.requests.lock().unwrap();
        assert_eq!(requests[0].url, client::USAGE_URL);
        assert_eq!(
            requests[0]
                .headers
                .iter()
                .find(|(name, _)| name.eq_ignore_ascii_case("authorization"))
                .map(|(_, value)| value.as_str()),
            Some("Bearer saved-access")
        );
    }

    #[test]
    fn saved_refresh_token_rotates_without_writing_local_auth() {
        let home = tempfile::tempdir().unwrap();
        let local_auth = home.path().join(".codex/auth.json");
        std::fs::create_dir_all(local_auth.parent().unwrap()).unwrap();
        let local_text = r#"{"tokens":{"access_token":"local-token"}}"#;
        std::fs::write(&local_auth, local_text).unwrap();
        let http = http::mock::MockClient::new(vec![
            Ok(http::mock::MockClient::json(401, "{}").unwrap()),
            Ok(http::mock::MockClient::json(
                200,
                r#"{"access_token":"rotated-access","refresh_token":"rotated-refresh"}"#,
            )
            .unwrap()),
            Ok(http::mock::MockClient::json(200, &usage_ok_body()).unwrap()),
            Ok(http::mock::MockClient::json(200, r#"{"available_count":0}"#).unwrap()),
        ]);
        let provider = CodexProvider::new(http.clone(), home.path().to_path_buf());
        let mut ctx = RefreshContext::new(crate::context::Scope::PanelMeters);
        ctx.now = 1_800_000_000.0;
        ctx.config = Some(saved_account_config("stale-access", "saved-refresh"));
        let snapshot = provider.refresh(&ctx);
        assert_eq!(snapshot.error_category, None, "{:?}", snapshot.lines);
        let requests = http.requests.lock().unwrap();
        assert_eq!(requests[1].url, client::REFRESH_URL);
        let body = String::from_utf8(requests[1].body.clone().unwrap()).unwrap();
        assert!(body.contains("saved-refresh"), "{body}");
        assert_eq!(
            requests[2]
                .headers
                .iter()
                .find(|(name, _)| name.eq_ignore_ascii_case("authorization"))
                .map(|(_, value)| value.as_str()),
            Some("Bearer rotated-access")
        );
        assert_eq!(std::fs::read_to_string(&local_auth).unwrap(), local_text);
    }

    #[test]
    fn isolated_account_without_saved_credential_fails_closed() {
        let home = tempfile::tempdir().unwrap();
        let http = http::mock::MockClient::new(Vec::new());
        let provider = CodexProvider::new(http.clone(), home.path().to_path_buf());
        let ctx = RefreshContext {
            config: Some(json!({
                "providerID": "codex:work",
                "baseProviderID": "codex",
                "cardID": "codex:work",
                "credentialSource": "local",
                "allowsKeychainFallback": false
            })),
            ..RefreshContext::new(crate::context::Scope::Full)
        };
        let snapshot = provider.refresh(&ctx);
        assert_eq!(snapshot.error_category, Some(ErrorCategory::NotLoggedIn));
        assert!(http.requests.lock().unwrap().is_empty());
    }

    #[test]
    fn isolated_saved_account_does_not_read_shared_local_history() {
        let home = tempfile::tempdir().unwrap();
        let sessions = home.path().join(".codex/sessions/2026/01/01");
        std::fs::create_dir_all(&sessions).unwrap();
        std::fs::write(
            sessions.join("rollout-shared.jsonl"),
            "{\"timestamp\":\"2026-01-01T00:00:00Z\",\"type\":\"event_msg\"}\n",
        )
        .unwrap();
        let http = http::mock::MockClient::new(vec![
            Ok(http::mock::MockClient::json(200, &usage_ok_body()).unwrap()),
            Ok(http::mock::MockClient::json(200, r#"{"available_count":0}"#).unwrap()),
        ]);
        let provider = CodexProvider::new(http, home.path().to_path_buf());
        let mut ctx = RefreshContext::new(crate::context::Scope::Full);
        ctx.now = 1_800_000_000.0;
        ctx.skip_model_catalog_refresh = true;
        ctx.config = Some(saved_account_config("saved-access", "saved-refresh"));
        let snapshot = provider.refresh(&ctx);
        assert_eq!(snapshot.error_category, None);
        assert!(snapshot.usage_history.is_none());
    }

    #[test]
    fn registered_codex_home_without_saved_credential_still_reads_its_own_auth() {
        let home = tempfile::tempdir().unwrap();
        std::fs::write(
            home.path().join("auth.json"),
            r#"{"tokens":{"access_token":"registered-token","account_id":"ACCT-WORK"}}"#,
        )
        .unwrap();
        let path = home.path().to_string_lossy().to_string();
        let http = http::mock::MockClient::new(vec![
            Ok(http::mock::MockClient::json(200, &usage_ok_body()).unwrap()),
            Ok(http::mock::MockClient::json(200, r#"{"available_count":0}"#).unwrap()),
        ]);
        let provider = CodexProvider::new(http.clone(), home.path().to_path_buf());
        let mut ctx = RefreshContext::new(crate::context::Scope::PanelMeters);
        ctx.now = 1_800_000_000.0;
        ctx.config = Some(json!({
            "providerID": "codex:work",
            "baseProviderID": "codex",
            "credentialSource": "local",
            "expectedIdentityKey": "acct-work",
            "candidateAuthHomes": [path],
            "keychainAuthHomes": [path],
            "logHomes": [path],
            "allowsKeychainFallback": false
        }));
        let snapshot = provider.refresh(&ctx);
        assert_eq!(snapshot.error_category, None, "{:?}", snapshot.lines);
        assert_eq!(
            http.requests.lock().unwrap()[0]
                .headers
                .iter()
                .find(|(name, _)| name.eq_ignore_ascii_case("authorization"))
                .map(|(_, value)| value.as_str()),
            Some("Bearer registered-token")
        );
    }

    #[test]
    fn identity_probe_publishes_the_verified_codex_account() {
        let home = tempfile::tempdir().unwrap();
        std::fs::write(
            home.path().join("auth.json"),
            r#"{"tokens":{"access_token":"registered-token","account_id":"ACCT-WORK"}}"#,
        )
        .unwrap();
        let path = home.path().to_string_lossy().to_string();
        let http = http::mock::MockClient::new(vec![
            Ok(http::mock::MockClient::json(200, &usage_ok_body()).unwrap()),
            Ok(http::mock::MockClient::json(200, r#"{"available_count":0}"#).unwrap()),
        ]);
        let provider = CodexProvider::new(http, home.path().to_path_buf());
        let mut ctx = RefreshContext::new(crate::context::Scope::PanelMeters);
        ctx.now = 1_800_000_000.0;
        ctx.identity_probe = true;
        ctx.config = Some(json!({
            "providerID": "codex:work",
            "baseProviderID": "codex",
            "credentialSource": "local",
            "expectedIdentityKey": "acct-work",
            "candidateAuthHomes": [path],
            "keychainAuthHomes": [path],
            "logHomes": [path],
            "allowsKeychainFallback": false
        }));
        let snapshot = provider.refresh(&ctx);
        assert_eq!(snapshot.error_category, None, "{:?}", snapshot.lines);
        assert_eq!(ctx.observed_identity_key().as_deref(), Some("acct-work"));
    }

    #[test]
    fn cleared_base_credential_uses_local_login_path() {
        let config = CodexConfig::from_value(Some(&json!({
            "providerID": "codex",
            "baseProviderID": "codex",
            "credentialSource": "local"
        })));
        assert!(!config.has_saved_credential());
        assert!(!config.is_isolated_account());
    }
}
