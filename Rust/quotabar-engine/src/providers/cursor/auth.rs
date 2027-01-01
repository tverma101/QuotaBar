//! Cursor credential resolution across Cursor's SQLite state DB and macOS Keychain (`CursorAuthStore.swift`).

use super::grok_bot::{GrokBotBackend, LiveGrokBot, NoGrokBot};
use super::safe_storage;
use crate::context::RefreshContext;
use crate::host::{
    self, auth_tag, diagnostic_gate, SecureAccount, SecureReadOutcome, SecureReadRequest,
    SecureWriteOutcome, SecureWriteRequest,
};
use crate::qlog;
use std::path::PathBuf;
use std::sync::Arc;

mod backends;
mod identity;
mod readers;
#[cfg(test)]
pub use backends::MemorySqlite;
use backends::{HostKeychainBackend, LiveSqlBackend};
use identity::sha256_hex;
pub use identity::{
    cache_identity_key, is_token_expired, needs_refresh, new_unresolved_identity_key, token_expiry,
    token_subject,
};

pub const ACCESS_TOKEN_KEY: &str = "cursorAuth/accessToken";
pub const REFRESH_TOKEN_KEY: &str = "cursorAuth/refreshToken";
pub const MEMBERSHIP_TYPE_KEY: &str = "cursorAuth/stripeMembershipType";
pub const KEYCHAIN_ACCESS_SERVICE: &str = "cursor-access-token";
pub const KEYCHAIN_REFRESH_SERVICE: &str = "cursor-refresh-token";

const REFRESH_LEEWAY_SECS: f64 = 300.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CursorAuthSource {
    Sqlite,
    Keychain,
    /// Grok Bot.app's login. Read-only: QuotaBar never renews or rewrites it.
    GrokBot,
    /// The desktop app's encrypted login. Read-only: only the desktop app can renew it.
    EncryptedSqlite,
    /// Stable CLI login. Refreshed access tokens remain in memory only.
    CliFile,
}

#[derive(Clone, PartialEq, Eq)]
pub struct CursorAuthState {
    pub access_token: String,
    pub refresh_token: Option<String>,
    pub membership_type: Option<String>,
    pub source: CursorAuthSource,
    pub(super) cli_anchor: Option<super::cli_auth::CliAnchor>,
}

impl std::fmt::Debug for CursorAuthState {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("CursorAuthState")
            .field("source", &self.source)
            .field("has_access_token", &!self.access_token.is_empty())
            .field("has_refresh_token", &self.refresh_token.is_some())
            .finish_non_exhaustive()
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CursorAuthError {
    NotLoggedIn,
    CredentialPermissionRequired,
    CredentialsUnreadable,
    SessionExpired,
    TokenExpired,
    /// Grok Bot's saved access token has expired. Grok Bot renews it when it runs.
    DesktopLoginStale,
    Cancelled,
}

impl CursorAuthError {
    pub fn message(&self) -> &'static str {
        match self {
            CursorAuthError::NotLoggedIn => "Not logged in. Sign in to the Grok Build desktop app.",
            CursorAuthError::CredentialPermissionRequired => {
                "macOS needs permission to read the Grok Build sign-in. Select Request Keychain Access, then choose Always Allow."
            }
            CursorAuthError::CredentialsUnreadable => {
                "QuotaBar couldn't read Cursor's local credential data. Check access to Cursor's state database and login Keychain, then refresh again."
            }
            CursorAuthError::SessionExpired => "Session expired. Sign in to the Grok Build desktop app.",
            CursorAuthError::TokenExpired => "Token expired. Sign in to the Grok Build desktop app.",
            CursorAuthError::DesktopLoginStale => {
                "Grok Bot's sign-in has expired. Open Grok Bot so it can renew it, then refresh."
            }
            CursorAuthError::Cancelled => "Cancelled.",
        }
    }
}

pub trait SqlBackend: Send + Sync {
    fn query_item(&self, key: &str) -> Result<Option<String>, String>;
    fn write_access_token(&self, value: &str) -> Result<(), String>;
}

pub trait KeychainBackend: Send + Sync {
    fn read_item(
        &self,
        service: &str,
        account: SecureAccount,
        ctx: Option<&RefreshContext>,
    ) -> Result<Option<String>, CursorAuthError>;
    fn write_current_user(&self, service: &str, value: &str) -> Result<(), String>;
    fn item_exists(&self, service: &str) -> Option<bool>;
}

#[derive(Clone)]
pub struct CursorAuthStore {
    sql: Arc<dyn SqlBackend>,
    keychain: Arc<dyn KeychainBackend>,
    grok_bot: Arc<dyn GrokBotBackend>,
    /// Whether encrypted desktop logins can be decrypted on this platform.
    decrypts_desktop: bool,
    remembers_desktop_key: bool,
    cli_files: Option<Arc<super::cli_auth::CliAuthFiles>>,
}

impl CursorAuthStore {
    pub fn live() -> Self {
        let store = Self::at_path(super::locations::state_database());
        #[cfg(windows)]
        let store = store.with_cli_files(super::locations::cli_auth_candidates());
        store
    }

    pub fn at_path(db_path: PathBuf) -> Self {
        CursorAuthStore {
            sql: Arc::new(LiveSqlBackend { path: db_path }),
            keychain: Arc::new(HostKeychainBackend),
            grok_bot: Arc::new(LiveGrokBot::live()),
            decrypts_desktop: cfg!(target_os = "macos"),
            remembers_desktop_key: true,
            cli_files: None,
        }
    }

    pub fn with_backends(sql: Arc<dyn SqlBackend>, keychain: Arc<dyn KeychainBackend>) -> Self {
        CursorAuthStore {
            sql,
            keychain,
            grok_bot: Arc::new(NoGrokBot),
            decrypts_desktop: true,
            remembers_desktop_key: false,
            cli_files: None,
        }
    }

    pub fn with_grok_bot(mut self, grok_bot: Arc<dyn GrokBotBackend>) -> Self {
        self.grok_bot = grok_bot;
        self
    }

    #[cfg(any(windows, test))]
    pub(super) fn with_cli_files(mut self, paths: Vec<PathBuf>) -> Self {
        self.cli_files = Some(Arc::new(super::cli_auth::CliAuthFiles::new(paths)));
        self
    }

    pub fn has_local_credentials(&self) -> bool {
        match self.read_sqlite_snapshot() {
            Ok(Some(_)) | Err(()) => return true,
            Ok(None) => {}
        }
        if self.grok_bot.has_login() {
            return true;
        }
        match self.read_keychain_item(KEYCHAIN_ACCESS_SERVICE, None) {
            Ok(Some(_))
            | Err(CursorAuthError::CredentialPermissionRequired | CursorAuthError::Cancelled) => {
                return true
            }
            Ok(None) | Err(_) => {}
        }
        self.keychain.item_exists(KEYCHAIN_ACCESS_SERVICE) == Some(true)
            || self
                .cli_files
                .as_ref()
                .is_some_and(|files| !matches!(files.load(), Ok(None)))
    }

    pub fn load_auth_state(
        &self,
        ctx: Option<&RefreshContext>,
        now: f64,
        force_keychain_refresh_read: bool,
    ) -> Result<Option<CursorAuthState>, CursorAuthError> {
        self.load_auth_state_from(ctx, now, force_keychain_refresh_read, true)
    }

    /// The login to try after the desktop app's encrypted login was rejected.
    pub fn load_fallback_auth_state(
        &self,
        ctx: Option<&RefreshContext>,
        now: f64,
    ) -> Result<Option<CursorAuthState>, CursorAuthError> {
        self.load_auth_state_from(ctx, now, false, false)
    }

    fn load_auth_state_from(
        &self,
        ctx: Option<&RefreshContext>,
        now: f64,
        force_keychain_refresh_read: bool,
        use_desktop: bool,
    ) -> Result<Option<CursorAuthState>, CursorAuthError> {
        let primary =
            self.load_primary_auth_state(ctx, now, force_keychain_refresh_read, use_desktop);
        let Some(files) = &self.cli_files else {
            return primary;
        };
        if ctx.is_some_and(RefreshContext::is_cancelled) {
            return Err(CursorAuthError::Cancelled);
        }
        if matches!(&primary, Err(CursorAuthError::Cancelled))
            || matches!(&primary, Ok(Some(state)) if
                (!state.access_token.is_empty() && !is_token_expired(&state.access_token, now))
                    || state.refresh_token.is_some())
        {
            return primary;
        }
        match files.load() {
            Ok(Some(state))
                if !state.access_token.is_empty()
                    && is_token_expired(&state.access_token, now)
                    && state.refresh_token.is_none() =>
            {
                Err(CursorAuthError::TokenExpired)
            }
            Ok(Some(state)) => Ok(Some(state)),
            Ok(None) => primary,
            Err(error) => {
                qlog!(
                    Warn,
                    auth_tag("cursor"),
                    "could not read the selected Cursor CLI credential file"
                );
                Err(error)
            }
        }
    }

    fn load_primary_auth_state(
        &self,
        ctx: Option<&RefreshContext>,
        now: f64,
        force_keychain_refresh_read: bool,
        use_desktop: bool,
    ) -> Result<Option<CursorAuthState>, CursorAuthError> {
        let sqlite_result = self.read_sqlite_snapshot();
        let sqlite_unreadable = sqlite_result.is_err();
        let mut sqlite_state = sqlite_result.ok().flatten();

        let membership = self.read_membership_type();
        let mut desktop_issue = None;
        let encrypted = match sqlite_state.take() {
            Some(state) if state.source == CursorAuthSource::EncryptedSqlite => Some(state),
            other => {
                sqlite_state = other;
                None
            }
        };
        if let Some(stored) = encrypted {
            desktop_issue = Some(CursorAuthError::SessionExpired);
            if use_desktop && self.decrypts_desktop && !stored.access_token.is_empty() {
                match safe_storage::read_access_token(
                    &stored.access_token,
                    self.keychain.as_ref(),
                    ctx,
                    self.remembers_desktop_key,
                ) {
                    Ok(Some(token)) if !is_token_expired(&token, now) => {
                        return Ok(Some(CursorAuthState {
                            access_token: token,
                            refresh_token: None,
                            membership_type: membership,
                            source: CursorAuthSource::EncryptedSqlite,
                            cli_anchor: None,
                        }));
                    }
                    Ok(Some(_)) => desktop_issue = Some(CursorAuthError::TokenExpired),
                    Ok(None) => {}
                    Err(CursorAuthError::Cancelled) => return Err(CursorAuthError::Cancelled),
                    Err(err) => desktop_issue = Some(err),
                }
            }
        }
        let sqlite_can_auth = sqlite_state.as_ref().is_some_and(|s| {
            (!s.access_token.is_empty() && !is_token_expired(&s.access_token, now))
                || s.refresh_token.is_some()
        });
        let sqlite_looks_free = membership.as_deref() == Some("free");

        if sqlite_can_auth && !sqlite_looks_free {
            return Ok(sqlite_state.map(|mut s| {
                s.membership_type = membership;
                s
            }));
        }

        // Grok Bot.app holds the login people sign in with today. Use it whenever Cursor's own
        // database cannot authenticate. If it is blocked or stale, remember why: an expired CLI
        // login in Keychain must not hide the Grok Bot permission or renewal the user can act on.
        // A stale CLI login must not hide the desktop key the user can still allow.
        let desktop_blocked = desktop_issue == Some(CursorAuthError::CredentialPermissionRequired)
            && !force_keychain_refresh_read;
        let mut grok_bot_issue = desktop_issue.clone();
        if !sqlite_can_auth {
            match self.grok_bot.read_access_token(ctx) {
                Ok(Some(token)) if !is_token_expired(&token, now) => {
                    return Ok(Some(CursorAuthState {
                        access_token: token,
                        refresh_token: None,
                        membership_type: None,
                        source: CursorAuthSource::GrokBot,
                        cli_anchor: None,
                    }));
                }
                Ok(Some(_)) => {
                    grok_bot_issue = desktop_issue.or(Some(CursorAuthError::DesktopLoginStale))
                }
                Ok(None) => {}
                Err(CursorAuthError::Cancelled) => return Err(CursorAuthError::Cancelled),
                Err(err) => {
                    grok_bot_issue = Some(match desktop_issue {
                        Some(CursorAuthError::CredentialPermissionRequired) => {
                            CursorAuthError::CredentialPermissionRequired
                        }
                        _ => err,
                    })
                }
            }
        }

        let kc_ctx = if sqlite_can_auth { None } else { ctx };
        let kc_access = match self.read_keychain_item(KEYCHAIN_ACCESS_SERVICE, kc_ctx) {
            Ok(tok) => tok,
            Err(CursorAuthError::Cancelled) => return Err(CursorAuthError::Cancelled),
            Err(CursorAuthError::CredentialPermissionRequired) => {
                if sqlite_can_auth {
                    return Ok(sqlite_state.map(|mut s| {
                        s.membership_type = membership;
                        s
                    }));
                }
                return Err(grok_bot_issue.unwrap_or(CursorAuthError::CredentialPermissionRequired));
            }
            Err(err) if !sqlite_can_auth => return Err(grok_bot_issue.unwrap_or(err)),
            Err(_) => None,
        };

        let sqlite_subject = sqlite_state
            .as_ref()
            .and_then(|s| token_subject(&s.access_token));
        let kc_subject = kc_access.as_deref().and_then(token_subject);
        let subjects_differ = sqlite_looks_free
            && kc_access.is_some()
            && kc_subject.is_some()
            && sqlite_subject != kc_subject;

        if !sqlite_can_auth || subjects_differ {
            if let Some(kc_tok) = kc_access {
                let rotation_needed = force_keychain_refresh_read || needs_refresh(&kc_tok, now);
                let kc_refresh = if rotation_needed {
                    match self.read_keychain_item(KEYCHAIN_REFRESH_SERVICE, kc_ctx) {
                        Ok(r) => r,
                        Err(CursorAuthError::Cancelled) => return Err(CursorAuthError::Cancelled),
                        Err(err) => {
                            if force_keychain_refresh_read || is_token_expired(&kc_tok, now) {
                                return Err(grok_bot_issue.unwrap_or(err));
                            }
                            None
                        }
                    }
                } else {
                    None
                };
                if is_token_expired(&kc_tok, now) && (kc_refresh.is_none() || desktop_blocked) {
                    if let Some(issue) = grok_bot_issue {
                        return Err(issue);
                    }
                }
                return Ok(Some(CursorAuthState {
                    access_token: kc_tok,
                    refresh_token: kc_refresh,
                    membership_type: membership,
                    source: CursorAuthSource::Keychain,
                    cli_anchor: None,
                }));
            }
        }

        if let Some(issue) = grok_bot_issue {
            return Err(issue);
        }
        if let Some(mut s) = sqlite_state {
            s.membership_type = membership;
            return Ok(Some(s));
        }
        if sqlite_unreadable {
            return Err(CursorAuthError::CredentialsUnreadable);
        }
        Ok(None)
    }

    pub fn save_access_token(
        &self,
        new_access: &str,
        replacing: &CursorAuthState,
        now: f64,
    ) -> Result<(), CursorAuthError> {
        let current = match self.load_auth_state(
            None,
            now,
            replacing.source == CursorAuthSource::Keychain && replacing.refresh_token.is_some(),
        ) {
            Ok(Some(c)) => c,
            Ok(None) => return Err(CursorAuthError::SessionExpired),
            Err(CursorAuthError::Cancelled) => return Err(CursorAuthError::Cancelled),
            Err(_) => return Err(CursorAuthError::SessionExpired),
        };
        let changed = if replacing.source == CursorAuthSource::CliFile {
            // The effective access token can change several times in one probe while the CLI
            // file stays read-only. Compare its immutable source anchor instead of that token.
            replacing.cli_anchor.is_none() || current.cli_anchor != replacing.cli_anchor
        } else {
            current.access_token != replacing.access_token
                || current.refresh_token != replacing.refresh_token
        };
        if current.source != replacing.source || changed {
            return Err(CursorAuthError::SessionExpired);
        }
        match replacing.source {
            CursorAuthSource::CliFile => {}
            CursorAuthSource::Sqlite => {
                if let Err(err) = self.sql.write_access_token(new_access) {
                    diagnostic_gate::log_once("auth.cursor.persist.sqlite", || {
                        qlog!(
                            Warn,
                            auth_tag("cursor"),
                            "failed to persist Cursor SQLite token: {err}"
                        );
                    });
                    return Err(CursorAuthError::CredentialsUnreadable);
                }
            }
            CursorAuthSource::Keychain => {
                if let Err(err) = self
                    .keychain
                    .write_current_user(KEYCHAIN_ACCESS_SERVICE, new_access)
                {
                    diagnostic_gate::log_once("auth.cursor.persist.keychain", || {
                        qlog!(
                            Warn,
                            auth_tag("cursor"),
                            "failed to persist Cursor Keychain token: {err}"
                        );
                    });
                    return Err(CursorAuthError::CredentialsUnreadable);
                }
            }
            // Grok Bot renews its own login; QuotaBar never writes it.
            CursorAuthSource::GrokBot | CursorAuthSource::EncryptedSqlite => {
                return Err(CursorAuthError::SessionExpired)
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod constructor_tests {
    use super::*;

    #[test]
    fn explicit_database_store_never_enables_ambient_cli_discovery() {
        let temp = tempfile::tempdir().unwrap();
        let store = CursorAuthStore::at_path(temp.path().join("Cursor Nightly/state.db"));
        assert!(store.cli_files.is_none());
    }
}
