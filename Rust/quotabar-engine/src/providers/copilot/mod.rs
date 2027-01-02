//! GitHub Copilot provider (`Providers/Copilot`).

pub mod auth;
pub mod client;
pub mod mapper;
pub mod org;
mod paths;

#[cfg(any(test, feature = "test-support"))]
pub mod fixture_support;

#[cfg(test)]
mod tests;

use super::{cancelled_snapshot, ProviderRuntime};
use crate::context::{AccountCredentials, RefreshContext, ACCOUNT_SETUP_CHANGED_ERROR};
use crate::http::{self, HttpClient, HttpError};
use crate::model::{ErrorCategory, ProviderInfo, ProviderSnapshot};
use auth::{
    CopilotAuthError, CopilotAuthStore, ACCESS_DENIED_MSG, ID, NOT_LOGGED_IN_MSG, RATE_LIMITED_MSG,
    SAVED_TOKEN_INVALID_MSG, SAVED_TOKEN_MISSING_MSG, TOKEN_INVALID_MSG,
};
use mapper::CopilotUsageError;
use org::{FileOrgStateStore, OrgStateStore};
use std::collections::HashSet;
use std::sync::Arc;

enum AttemptOutcome {
    Done(ProviderSnapshot),
    /// The candidate was rejected; Windows discovery may try another token.
    Rejected {
        forbidden: bool,
    },
}

pub struct CopilotProvider {
    info: ProviderInfo,
    pub auth: Option<CopilotAuthStore>,
    http: Arc<dyn HttpClient>,
    org_store: Arc<dyn OrgStateStore>,
}

impl CopilotProvider {
    pub fn live() -> Self {
        CopilotProvider {
            info: ProviderInfo {
                id: ID.into(),
                display_name: "Copilot".into(),
            },
            auth: None,
            http: http::shared(),
            org_store: Arc::new(FileOrgStateStore::live()),
        }
    }

    pub fn new(
        auth: CopilotAuthStore,
        http: Arc<dyn HttpClient>,
        org_store: Arc<dyn OrgStateStore>,
    ) -> Self {
        CopilotProvider {
            info: ProviderInfo {
                id: ID.into(),
                display_name: "Copilot".into(),
            },
            auth: Some(auth),
            http,
            org_store,
        }
    }

    fn effective_auth(&self) -> CopilotAuthStore {
        self.auth.clone().unwrap_or_else(CopilotAuthStore::live)
    }

    fn error(
        &self,
        message: &str,
        category: ErrorCategory,
        ctx: &RefreshContext,
    ) -> ProviderSnapshot {
        ProviderSnapshot::error(&self.info, message, category, ctx.now)
    }

    fn attempt(&self, token: &str, explicit: bool, ctx: &RefreshContext) -> AttemptOutcome {
        if ctx.is_cancelled() {
            return AttemptOutcome::Done(cancelled_snapshot(&self.info, ctx));
        }
        let resp = match client::fetch_usage(self.http.as_ref(), token, &ctx.cancel) {
            Ok(resp) => resp,
            Err(HttpError::Cancelled) => {
                return AttemptOutcome::Done(cancelled_snapshot(&self.info, ctx));
            }
            Err(_) => {
                let err = CopilotUsageError::ConnectionFailed;
                return AttemptOutcome::Done(ProviderSnapshot::error(
                    &self.info,
                    &err.message(),
                    err.category(),
                    ctx.now,
                ));
            }
        };
        if ctx.is_cancelled() {
            return AttemptOutcome::Done(cancelled_snapshot(&self.info, ctx));
        }
        if resp.status == 401 {
            if explicit {
                return AttemptOutcome::Done(self.error(
                    SAVED_TOKEN_INVALID_MSG,
                    ErrorCategory::AuthInvalid,
                    ctx,
                ));
            }
            return AttemptOutcome::Rejected { forbidden: false };
        }
        if resp.status == 403 {
            // GitHub also answers secondary rate limits with 403; those are
            // transient throttling, not a license or policy refusal.
            if client::is_rate_limit_response(&resp) {
                return AttemptOutcome::Done(self.error(
                    RATE_LIMITED_MSG,
                    ErrorCategory::RateLimited,
                    ctx,
                ));
            }
            if explicit {
                return AttemptOutcome::Done(self.error(
                    SAVED_TOKEN_INVALID_MSG,
                    ErrorCategory::AuthInvalid,
                    ctx,
                ));
            }
            return AttemptOutcome::Rejected { forbidden: true };
        }
        if !resp.is_success() {
            let err = CopilotUsageError::RequestFailed(resp.status);
            return AttemptOutcome::Done(ProviderSnapshot::error(
                &self.info,
                &err.message(),
                err.category(),
                ctx.now,
            ));
        }

        let mut mapped = match mapper::map_user_response(&resp.body) {
            Ok(mapped) => mapped,
            Err(err) => {
                return AttemptOutcome::Done(ProviderSnapshot::error(
                    &self.info,
                    &err.message(),
                    err.category(),
                    ctx.now,
                ));
            }
        };
        if mapped.is_org_managed_seat {
            let scoped = self.org_store.for_credential(token);
            let store = scoped.as_deref().unwrap_or(self.org_store.as_ref());
            match org::org_billing_lines(self.http.as_ref(), store, token, ctx) {
                Ok(org_lines) => mapped.lines.extend(org_lines),
                Err(()) => {
                    return AttemptOutcome::Done(cancelled_snapshot(&self.info, ctx));
                }
            }
        }
        AttemptOutcome::Done(ProviderSnapshot::new(
            &self.info,
            mapped.plan,
            mapped.lines,
            ctx.now,
        ))
    }

    fn refresh_explicit(&self, token: &str, ctx: &RefreshContext) -> ProviderSnapshot {
        match self.attempt(token, true, ctx) {
            AttemptOutcome::Done(snapshot) => snapshot,
            AttemptOutcome::Rejected { .. } => {
                self.error(SAVED_TOKEN_INVALID_MSG, ErrorCategory::AuthInvalid, ctx)
            }
        }
    }

    fn refresh_windows_discovery(
        &self,
        auth: &CopilotAuthStore,
        ctx: &RefreshContext,
    ) -> ProviderSnapshot {
        let discovery = auth.discover_windows(Some(ctx));
        if ctx.is_cancelled() || discovery.error == Some(CopilotAuthError::Cancelled) {
            return cancelled_snapshot(&self.info, ctx);
        }
        let mut attempted = HashSet::new();
        let mut saw_unauthorized = false;
        let mut saw_forbidden = false;
        for candidate in discovery.candidates {
            if !attempted.insert(candidate.token.clone()) {
                continue;
            }
            match self.attempt(&candidate.token, false, ctx) {
                AttemptOutcome::Done(snapshot) => return snapshot,
                AttemptOutcome::Rejected { forbidden: false } => saw_unauthorized = true,
                AttemptOutcome::Rejected { forbidden: true } => saw_forbidden = true,
            }
        }
        if ctx.is_cancelled() {
            return cancelled_snapshot(&self.info, ctx);
        }
        if saw_unauthorized {
            return self.error(TOKEN_INVALID_MSG, ErrorCategory::AuthExpired, ctx);
        }
        if saw_forbidden {
            return self.error(ACCESS_DENIED_MSG, ErrorCategory::http(403), ctx);
        }
        match discovery.error.unwrap_or(CopilotAuthError::NotLoggedIn) {
            CopilotAuthError::Cancelled => cancelled_snapshot(&self.info, ctx),
            err => ProviderSnapshot::error(&self.info, err.message(), err.category(), ctx.now),
        }
    }
}

impl ProviderRuntime for CopilotProvider {
    fn info(&self) -> &ProviderInfo {
        &self.info
    }

    fn has_local_credentials(&self) -> bool {
        let auth = self.effective_auth();
        if auth.windows_discovery {
            let discovery = auth.discover_windows(None);
            if !discovery.candidates.is_empty() {
                return true;
            }
            return matches!(
                discovery.error,
                Some(
                    CopilotAuthError::CredentialPermissionRequired
                        | CopilotAuthError::CredentialsUnreadable
                        | CopilotAuthError::InvalidCredentials
                )
            );
        }
        match auth.load_token(None) {
            Ok(Some(_)) => true,
            Ok(None) | Err(CopilotAuthError::Cancelled) => false,
            Err(
                CopilotAuthError::CredentialPermissionRequired
                | CopilotAuthError::CredentialsUnreadable
                | CopilotAuthError::InvalidCredentials,
            ) => true,
            Err(CopilotAuthError::NotLoggedIn) => false,
        }
    }

    fn refresh(&self, ctx: &RefreshContext) -> ProviderSnapshot {
        match &ctx.account_credentials {
            Some(AccountCredentials::CopilotToken(raw)) => {
                let token = raw.trim();
                if token.is_empty() {
                    return self.error(SAVED_TOKEN_MISSING_MSG, ErrorCategory::NotLoggedIn, ctx);
                }
                return self.refresh_explicit(token, ctx);
            }
            Some(_) => {
                return self.error(ACCOUNT_SETUP_CHANGED_ERROR, ErrorCategory::NotLoggedIn, ctx);
            }
            None => {}
        }
        if ctx.is_cancelled() {
            return cancelled_snapshot(&self.info, ctx);
        }
        let auth = self.effective_auth();
        if auth.windows_discovery {
            return self.refresh_windows_discovery(&auth, ctx);
        }
        let token = match auth.load_token(Some(ctx)) {
            Ok(Some(token)) => token,
            Ok(None) => {
                return self.error(NOT_LOGGED_IN_MSG, ErrorCategory::NotLoggedIn, ctx);
            }
            Err(CopilotAuthError::Cancelled) => {
                return cancelled_snapshot(&self.info, ctx);
            }
            Err(err) => {
                return ProviderSnapshot::error(&self.info, err.message(), err.category(), ctx.now);
            }
        };
        if ctx.is_cancelled() {
            return cancelled_snapshot(&self.info, ctx);
        }
        match self.attempt(&token, false, ctx) {
            AttemptOutcome::Done(snapshot) => snapshot,
            AttemptOutcome::Rejected { forbidden: false } => {
                self.error(TOKEN_INVALID_MSG, ErrorCategory::AuthExpired, ctx)
            }
            AttemptOutcome::Rejected { forbidden: true } => {
                self.error(ACCESS_DENIED_MSG, ErrorCategory::http(403), ctx)
            }
        }
    }

    fn unload_caches(&self) {
        self.org_store.clear_cache();
    }
}
