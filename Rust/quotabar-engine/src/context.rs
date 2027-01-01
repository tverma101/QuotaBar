//! Per-refresh request context (Swift `ProviderRefreshContext` task-locals, made explicit).

use crate::model::Timestamp;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

/// Which domains a refresh pass covers (Swift `ProviderRefreshContext.Scope`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Scope {
    MenuBar,
    PanelMeters,
    LocalAccounting,
    PanelAccounting,
    Full,
}

impl Scope {
    pub fn skips_local_accounting(self) -> bool {
        matches!(self, Scope::MenuBar | Scope::PanelMeters)
    }

    pub fn suppresses_live_quota(self) -> bool {
        matches!(self, Scope::LocalAccounting | Scope::PanelAccounting)
    }

    pub fn refreshes_quota_domain(self) -> bool {
        matches!(self, Scope::MenuBar | Scope::PanelMeters | Scope::Full)
    }

    pub fn refreshes_history_domain(self, panel_meters_includes_history: bool) -> bool {
        match self {
            Scope::LocalAccounting | Scope::PanelAccounting | Scope::Full => true,
            Scope::MenuBar | Scope::PanelMeters => panel_meters_includes_history,
        }
    }
}

/// Cooperative cancellation shared between the caller and long-running scans.
#[derive(Clone, Default, Debug)]
pub struct CancelToken {
    cancelled: Arc<AtomicBool>,
    deadline: Option<Instant>,
    /// Scheduled work: one file at a time, on the background CPU allowance.
    pub(crate) background: bool,
}

impl CancelToken {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn with_deadline(deadline: Instant) -> Self {
        Self {
            deadline: Some(deadline),
            ..Self::default()
        }
    }

    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::SeqCst);
    }

    /// Every scan loop asks this, which makes it the one place that can also hold a scan to its CPU
    /// allowance: the call may wait before it answers (see [`crate::cpu_budget`]).
    pub fn is_cancelled(&self) -> bool {
        if self.is_stopped() {
            return true;
        }
        let waited = crate::cpu_budget::checkpoint(self.background, || self.is_stopped());
        !waited.is_zero() && self.is_stopped()
    }

    pub(crate) fn is_stopped(&self) -> bool {
        self.cancelled.load(Ordering::Relaxed)
            || self
                .deadline
                .is_some_and(|deadline| Instant::now() >= deadline)
    }

    pub fn check(&self) -> Result<(), Cancelled> {
        if self.is_cancelled() {
            Err(Cancelled)
        } else {
            Ok(())
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Cancelled;

impl std::fmt::Display for Cancelled {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("cancelled")
    }
}

impl std::error::Error for Cancelled {}

#[derive(Clone, Debug)]
pub struct RefreshContext {
    pub scope: Scope,
    /// User-initiated refresh: credential prompts are allowed and backoffs are bypassed.
    pub is_manual: bool,
    pub now: Timestamp,
    pub cancel: CancelToken,
    /// Skip network pricing-catalog refreshes (the host already refreshed recently).
    pub skip_model_catalog_refresh: bool,
    /// Background folds scan one file at a time and keep to the background CPU allowance.
    pub paced: bool,
    /// The host's id for this refresh; forwarded with host callbacks (Keychain prompt budgets).
    pub request_id: Option<u64>,
    /// Optional per-call provider configuration (multi-account paths, preferences, overrides).
    pub config: Option<Value>,
    /// Ephemeral saved-account credentials. Keep secrets out of generic JSON configuration.
    pub account_credentials: Option<AccountCredentials>,
    /// Observed account/cache identity produced by the provider during this refresh.
    pub observed_identity_key: Arc<Mutex<Option<String>>>,
}

impl RefreshContext {
    pub fn new(scope: Scope) -> Self {
        RefreshContext {
            scope,
            is_manual: false,
            now: now_timestamp(),
            cancel: CancelToken::new(),
            skip_model_catalog_refresh: false,
            paced: false,
            request_id: None,
            config: None,
            account_credentials: None,
            observed_identity_key: Arc::new(Mutex::new(None)),
        }
    }

    pub fn is_cancelled(&self) -> bool {
        self.cancel.is_cancelled()
    }

    pub fn set_observed_identity_key(&self, key: impl Into<String>) {
        *self
            .observed_identity_key
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = Some(key.into());
    }

    pub fn observed_identity_key(&self) -> Option<String> {
        self.observed_identity_key
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }
}

/// Credentials supplied by a host for one selected account and provider family.
/// Providers must not fall back to machine discovery when their explicit credential fails.
#[derive(Clone)]
pub enum AccountCredentials {
    CopilotToken(String),
    OpenRouterApiKey(String),
    ZaiApiKey {
        key: String,
        /// Only the base card may attach this machine's ZCode history and entitlements.
        include_machine_history: bool,
    },
}

pub const ACCOUNT_SETUP_CHANGED_ERROR: &str =
    "Account setup changed. Select the account and refresh again.";

impl std::fmt::Debug for AccountCredentials {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::CopilotToken(_) => f.debug_tuple("CopilotToken").field(&"[REDACTED]").finish(),
            Self::OpenRouterApiKey(_) => f
                .debug_tuple("OpenRouterApiKey")
                .field(&"[REDACTED]")
                .finish(),
            Self::ZaiApiKey {
                include_machine_history,
                ..
            } => f
                .debug_struct("ZaiApiKey")
                .field("key", &"[REDACTED]")
                .field("include_machine_history", include_machine_history)
                .finish(),
        }
    }
}

pub fn now_timestamp() -> Timestamp {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

pub fn system_time_to_timestamp(time: SystemTime) -> Timestamp {
    match time.duration_since(UNIX_EPOCH) {
        Ok(d) => d.as_secs_f64(),
        Err(e) => -e.duration().as_secs_f64(),
    }
}
