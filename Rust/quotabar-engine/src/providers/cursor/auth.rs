//! Cursor credential resolution across Cursor's SQLite state DB and macOS Keychain (`CursorAuthStore.swift`).

use super::grok_bot::{GrokBotBackend, LiveGrokBot, NoGrokBot};
use super::safe_storage;
use crate::context::RefreshContext;
use crate::host::{
    self, auth_tag, diagnostic_gate, SavedCredentialFields, SecureAccount, SecureReadOutcome,
    SecureReadRequest, SecureWriteOutcome, SecureWriteRequest,
};
use crate::parse;
use crate::{paths, qlog};
use rusqlite::{Connection, OpenFlags};
use sha2::{Digest, Sha256};
#[cfg(test)]
use std::collections::HashMap;
use std::fmt::Write as _;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
#[cfg(test)]
use std::sync::Mutex;

pub const ACCESS_TOKEN_KEY: &str = "cursorAuth/accessToken";
pub const REFRESH_TOKEN_KEY: &str = "cursorAuth/refreshToken";
pub const MEMBERSHIP_TYPE_KEY: &str = "cursorAuth/stripeMembershipType";
pub const KEYCHAIN_ACCESS_SERVICE: &str = "cursor-access-token";
pub const KEYCHAIN_REFRESH_SERVICE: &str = "cursor-refresh-token";

const STATE_DB_RELATIVE: &str = "Cursor/User/globalStorage/state.vscdb";
const REFRESH_LEEWAY_SECS: f64 = 300.0;

static UNRESOLVED_COUNTER: AtomicU64 = AtomicU64::new(1);

/// A per-launch identity that can never match a previous launch's history (Swift uses a fresh UUID):
/// a process nonce from the launch time and pid, plus a counter for keys made within one launch.
pub fn new_unresolved_identity_key() -> String {
    static LAUNCH_NONCE: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    let nonce = LAUNCH_NONCE.get_or_init(|| {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or_default();
        let seed = format!("{nanos}-{}-{:p}", std::process::id(), &UNRESOLVED_COUNTER);
        sha256_hex(seed.as_bytes())[..32].to_string()
    });
    let seq = UNRESOLVED_COUNTER.fetch_add(1, Ordering::Relaxed);
    format!("cursor-unresolved-{nonce}-{seq}")
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CursorAuthSource {
    Sqlite,
    Keychain,
    /// A plaintext login written by `agent login`. Read-only: only the CLI owns this file.
    CliFile,
    /// Grok Bot.app's login. Read-only: QuotaBar never renews or rewrites it.
    GrokBot,
    /// The desktop app's encrypted login. Read-only: only the desktop app can renew it.
    EncryptedSqlite,
    /// A saved account credential supplied in the refresh config. It never reads or writes
    /// another login's local files.
    SavedCredential,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CursorAuthState {
    pub access_token: String,
    pub refresh_token: Option<String>,
    pub membership_type: Option<String>,
    pub source: CursorAuthSource,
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

struct LiveSqlBackend {
    path: PathBuf,
}

impl SqlBackend for LiveSqlBackend {
    fn query_item(&self, key: &str) -> Result<Option<String>, String> {
        let escaped = key.replace('\'', "''");
        let sql = format!("SELECT value FROM ItemTable WHERE key = '{escaped}' LIMIT 1;");
        crate::sqlite::query_value_tolerating_missing_table(&self.path, &sql)
            .map_err(|e| e.to_string())
    }

    fn write_access_token(&self, value: &str) -> Result<(), String> {
        let flags = OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let conn = Connection::open_with_flags(&self.path, flags).map_err(|e| e.to_string())?;
        conn.execute(
            "INSERT OR REPLACE INTO ItemTable (key, value) VALUES (?1, ?2)",
            [ACCESS_TOKEN_KEY, value],
        )
        .map_err(|e| e.to_string())?;
        Ok(())
    }
}

struct HostKeychainBackend;

impl KeychainBackend for HostKeychainBackend {
    fn read_item(
        &self,
        service: &str,
        account: SecureAccount,
        ctx: Option<&RefreshContext>,
    ) -> Result<Option<String>, CursorAuthError> {
        let req = match ctx {
            Some(c) => SecureReadRequest::for_refresh(service, account, "cursor", c),
            None => SecureReadRequest::silent(service, account, "cursor"),
        };
        match host::secure_read(&req) {
            SecureReadOutcome::Found { value } => {
                let trimmed = value.trim();
                Ok((!trimmed.is_empty()).then(|| trimmed.to_string()))
            }
            SecureReadOutcome::NotFound => Ok(None),
            SecureReadOutcome::InteractionRequired
            | SecureReadOutcome::Denied
            | SecureReadOutcome::Deferred => Err(CursorAuthError::CredentialPermissionRequired),
            SecureReadOutcome::Cancelled => Err(CursorAuthError::Cancelled),
            SecureReadOutcome::Failed { .. } => Err(CursorAuthError::CredentialsUnreadable),
        }
    }

    fn write_current_user(&self, service: &str, value: &str) -> Result<(), String> {
        let req = SecureWriteRequest {
            service: service.to_string(),
            account: SecureAccount::CurrentUser,
            value: value.to_string(),
            provider: "cursor".to_string(),
        };
        match host::secure_write(&req) {
            SecureWriteOutcome::Written => Ok(()),
            SecureWriteOutcome::Failed { message } => Err(message),
        }
    }

    fn item_exists(&self, service: &str) -> Option<bool> {
        host::secure_exists(service)
    }
}

/// Cursor's state database on one platform. Windows follows the plugin host order: redirected
/// Roaming AppData, `~/AppData/Roaming`, `~/.config`, then Application Support. macOS/Linux keep
/// the existing Application Support path.
pub fn state_db_path_for(
    platform: paths::Platform,
    home: &std::path::Path,
    env: &dyn Fn(&str) -> Option<String>,
    known_roaming: Option<&std::path::Path>,
) -> PathBuf {
    if platform == paths::Platform::Windows {
        let candidates = paths::app_support_candidates_for(
            STATE_DB_RELATIVE,
            platform,
            home,
            env,
            known_roaming,
        );
        paths::first_existing_path(&candidates)
            .or_else(|| candidates.into_iter().next())
            .unwrap_or_else(|| home.join("AppData/Roaming").join(STATE_DB_RELATIVE))
    } else {
        paths::platform_app_support_for(platform, home, env, known_roaming).join(STATE_DB_RELATIVE)
    }
}

/// Plaintext CLI login candidates. Windows matches the plugin's `firstExistingAppSupport` order for
/// both app-folder spellings; other platforms keep the existing database/Keychain-only lookup.
pub fn cli_auth_paths_for(
    platform: paths::Platform,
    home: &std::path::Path,
    env: &dyn Fn(&str) -> Option<String>,
    known_roaming: Option<&std::path::Path>,
) -> Vec<PathBuf> {
    if platform != paths::Platform::Windows {
        return Vec::new();
    }
    let mut paths = Vec::new();
    for relative in ["Cursor/auth.json", "cursor/auth.json"] {
        for candidate in
            paths::app_support_candidates_for(relative, platform, home, env, known_roaming)
        {
            if !paths.contains(&candidate) {
                paths.push(candidate);
            }
        }
    }
    paths
}

#[derive(Clone)]
pub struct CursorAuthStore {
    sql: Arc<dyn SqlBackend>,
    keychain: Arc<dyn KeychainBackend>,
    grok_bot: Arc<dyn GrokBotBackend>,
    cli_auth_paths: Vec<PathBuf>,
    /// Whether encrypted desktop logins can be decrypted on this platform.
    decrypts_desktop: bool,
    remembers_desktop_key: bool,
}

impl CursorAuthStore {
    pub fn live() -> Self {
        let platform = paths::Platform::current();
        let home = paths::home();
        let env = crate::host::env_var;
        let known_roaming = paths::known_roaming_app_data();
        let db_path = state_db_path_for(platform, &home, &env, known_roaming.as_deref());
        let cli_auth_paths = cli_auth_paths_for(platform, &home, &env, known_roaming.as_deref());
        CursorAuthStore {
            sql: Arc::new(LiveSqlBackend { path: db_path }),
            keychain: Arc::new(HostKeychainBackend),
            grok_bot: Arc::new(LiveGrokBot::live()),
            cli_auth_paths,
            decrypts_desktop: cfg!(target_os = "macos"),
            remembers_desktop_key: true,
        }
    }

    pub fn at_path(db_path: PathBuf) -> Self {
        CursorAuthStore {
            sql: Arc::new(LiveSqlBackend { path: db_path }),
            keychain: Arc::new(HostKeychainBackend),
            grok_bot: Arc::new(LiveGrokBot::live()),
            cli_auth_paths: Vec::new(),
            decrypts_desktop: cfg!(target_os = "macos"),
            remembers_desktop_key: true,
        }
    }

    #[cfg(test)]
    pub(crate) fn with_cli_auth_paths(mut self, paths: Vec<PathBuf>) -> Self {
        self.cli_auth_paths = paths;
        self
    }

    pub fn with_backends(sql: Arc<dyn SqlBackend>, keychain: Arc<dyn KeychainBackend>) -> Self {
        CursorAuthStore {
            sql,
            keychain,
            grok_bot: Arc::new(NoGrokBot),
            cli_auth_paths: Vec::new(),
            decrypts_desktop: true,
            remembers_desktop_key: false,
        }
    }

    pub fn with_grok_bot(mut self, grok_bot: Arc<dyn GrokBotBackend>) -> Self {
        self.grok_bot = grok_bot;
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
            || self.cli_auth_paths.iter().any(|path| path.exists())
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
                }));
            }
        }

        if let Some((access_token, refresh_token)) = self.read_cli_auth_file() {
            return Ok(Some(CursorAuthState {
                access_token,
                refresh_token,
                membership_type: membership,
                source: CursorAuthSource::CliFile,
            }));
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
        if current.source != replacing.source
            || current.access_token != replacing.access_token
            || current.refresh_token != replacing.refresh_token
        {
            return Err(CursorAuthError::SessionExpired);
        }
        match replacing.source {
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
            // The CLI owns its auth file; keep a refreshed token in memory only. Grok Bot renews
            // its own login; QuotaBar never writes it.
            CursorAuthSource::CliFile | CursorAuthSource::SavedCredential => {}
            CursorAuthSource::GrokBot | CursorAuthSource::EncryptedSqlite => {
                return Err(CursorAuthError::SessionExpired)
            }
        }
        Ok(())
    }

    /// Non-secret history-cache identity at launch, from Cursor's state database only (never the
    /// Keychain). Free accounts can select a different Keychain token than the SQLite one, and a
    /// database that cannot authenticate (no refresh token, expired access token) proves nothing, so
    /// both get a per-launch identity that cannot reuse an unverified user's history.
    pub fn cache_identity_key_for_launch(&self) -> String {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs_f64())
            .unwrap_or_default();
        self.launch_identity_key(now)
            .unwrap_or_else(new_unresolved_identity_key)
    }

    fn launch_identity_key(&self, now: f64) -> Option<String> {
        let read = |key: &str| -> Result<Option<String>, String> {
            Ok(self
                .sql
                .query_item(key)?
                .map(|v| v.trim().to_string())
                .filter(|v| !v.is_empty()))
        };
        let membership = read(MEMBERSHIP_TYPE_KEY).ok()?.map(|m| m.to_lowercase());
        if membership.as_deref() == Some("free") {
            return None;
        }
        let access = read(ACCESS_TOKEN_KEY).ok()?;
        let refresh = read(REFRESH_TOKEN_KEY).ok()?;
        if [&access, &refresh]
            .into_iter()
            .flatten()
            .any(|token| safe_storage::is_encrypted(token))
        {
            return None;
        }
        let can_authenticate = refresh.is_some()
            || access
                .as_deref()
                .is_some_and(|token| !is_token_expired(token, now));
        if !can_authenticate {
            return None;
        }
        if let Some(sub) = access.as_deref().and_then(token_subject) {
            return Some(format!("cursor-{}", sha256_hex(sub.as_bytes())));
        }
        let credential = refresh.or(access)?;
        Some(format!(
            "cursor-credential-{}",
            sha256_hex(credential.as_bytes())
        ))
    }

    fn read_sqlite_snapshot(&self) -> Result<Option<CursorAuthState>, ()> {
        let access = self
            .sql
            .query_item(ACCESS_TOKEN_KEY)
            .map_err(|_| ())?
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let refresh_token = self
            .sql
            .query_item(REFRESH_TOKEN_KEY)
            .map_err(|_| ())?
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        if access.is_none() && refresh_token.is_none() {
            return Ok(None);
        }
        if [&access, &refresh_token]
            .into_iter()
            .flatten()
            .any(|token| safe_storage::is_encrypted(token))
        {
            return Ok(Some(CursorAuthState {
                access_token: access
                    .filter(|token| safe_storage::is_encrypted(token))
                    .unwrap_or_default(),
                refresh_token: None,
                membership_type: None,
                source: CursorAuthSource::EncryptedSqlite,
            }));
        }
        Ok(Some(CursorAuthState {
            access_token: access.unwrap_or_default(),
            refresh_token,
            membership_type: None,
            source: CursorAuthSource::Sqlite,
        }))
    }

    fn read_membership_type(&self) -> Option<String> {
        self.sql
            .query_item(MEMBERSHIP_TYPE_KEY)
            .ok()
            .flatten()
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty())
    }

    fn read_cli_auth_file(&self) -> Option<(String, Option<String>)> {
        for path in &self.cli_auth_paths {
            let Ok(text) = std::fs::read_to_string(path) else {
                continue;
            };
            let Ok(value) = serde_json::from_str::<serde_json::Value>(&text) else {
                continue;
            };
            let field = |name: &str| {
                value
                    .get(name)
                    .and_then(serde_json::Value::as_str)
                    .map(str::trim)
                    .filter(|value| !value.is_empty())
                    .map(str::to_string)
            };
            let access = field("accessToken");
            let refresh = field("refreshToken");
            if access.is_some() || refresh.is_some() {
                return Some((access.unwrap_or_default(), refresh));
            }
        }
        None
    }

    fn read_keychain_item(
        &self,
        service: &str,
        ctx: Option<&RefreshContext>,
    ) -> Result<Option<String>, CursorAuthError> {
        match self
            .keychain
            .read_item(service, SecureAccount::CurrentUser, ctx)
        {
            Ok(Some(val)) => return Ok(Some(val)),
            Ok(None) => {}
            Err(CursorAuthError::Cancelled) => return Err(CursorAuthError::Cancelled),
            Err(err @ CursorAuthError::CredentialPermissionRequired) => return Err(err),
            Err(_) => {}
        }
        self.keychain.read_item(service, SecureAccount::Any, ctx)
    }
}

pub fn token_subject(token: &str) -> Option<String> {
    let payload = parse::jwt_payload(token)?;
    parse::trimmed_string(payload.get("sub"))
}

pub fn token_expiry(token: &str) -> Option<f64> {
    let payload = parse::jwt_payload(token)?;
    parse::number(payload.get("exp"))
}

pub fn is_token_expired(token: &str, now: f64) -> bool {
    token_expiry(token).is_some_and(|exp| exp <= now)
}

pub fn needs_refresh(token: &str, now: f64) -> bool {
    token_expiry(token).is_some_and(|exp| exp <= now + REFRESH_LEEWAY_SECS)
}

/// The Windows account config a refresh carries. A saved account never falls back to the
/// machine's own login, and an extra account needs its own saved credential.
#[derive(Clone, Debug, Default)]
pub struct SavedCredentialConfig {
    provider_id: Option<String>,
    base_provider_id: Option<String>,
    credential_source: Option<String>,
    access_token: Option<String>,
    refresh_token: Option<String>,
    session_key: Option<String>,
    effective_access_token: Option<String>,
    api_key: Option<String>,
}

impl SavedCredentialConfig {
    pub fn from_ctx(ctx: &RefreshContext) -> Self {
        Self::from_value(ctx.config.as_ref())
    }

    pub fn from_value(value: Option<&serde_json::Value>) -> Self {
        let Some(map) = value.and_then(serde_json::Value::as_object) else {
            return Self::default();
        };
        let nested = map.get("credential").and_then(serde_json::Value::as_object);
        let string = |key: &str| {
            map.get(key)
                .and_then(serde_json::Value::as_str)
                .or_else(|| {
                    nested
                        .and_then(|credential| credential.get(key))
                        .and_then(serde_json::Value::as_str)
                })
                .map(str::trim)
                .filter(|value| !value.is_empty())
                .map(str::to_string)
        };
        SavedCredentialConfig {
            provider_id: string("providerID").or_else(|| string("providerId")),
            base_provider_id: string("baseProviderID").or_else(|| string("baseProviderId")),
            credential_source: string("credentialSource"),
            access_token: string("accessToken"),
            refresh_token: string("refreshToken"),
            session_key: string("sessionKey"),
            effective_access_token: string("effectiveAccessToken"),
            api_key: string("apiKey"),
        }
    }

    pub fn is_extra(&self) -> bool {
        matches!(
            (&self.base_provider_id, &self.provider_id),
            (Some(base), Some(id)) if !base.is_empty() && !id.is_empty() && base != id
        )
    }

    pub fn instance_id(&self) -> Option<&str> {
        self.provider_id.as_deref()
    }

    pub fn expected_fields(&self) -> SavedCredentialFields {
        SavedCredentialFields {
            access_token: self.access_token.clone(),
            refresh_token: self.refresh_token.clone(),
            session_key: self.session_key.clone(),
            expires_at: None,
        }
    }

    pub fn updated_fields(
        &self,
        access_token: &str,
        refresh_token: Option<String>,
        expires_at: Option<i64>,
    ) -> SavedCredentialFields {
        let token = Some(access_token.trim().to_string()).filter(|value| !value.is_empty());
        let (next_access, next_session) = if self.access_token.is_some() {
            (token, None)
        } else if self.session_key.is_some() {
            (None, token)
        } else {
            (token, None)
        };
        SavedCredentialFields {
            access_token: next_access,
            refresh_token,
            session_key: next_session,
            expires_at,
        }
    }

    fn is_saved(&self) -> bool {
        self.credential_source.as_deref() == Some("saved")
    }

    /// True when this refresh belongs to a saved or extra account and must not read machine logins.
    pub fn requires_saved_credential(&self) -> bool {
        self.is_saved() || self.is_extra()
    }

    pub fn has_credential(&self) -> bool {
        self.access_token.is_some()
            || self.session_key.is_some()
            || self.refresh_token.is_some()
            || self.effective_access_token.is_some()
            || self.api_key.is_some()
    }

    pub fn auth_state(&self) -> Option<CursorAuthState> {
        let access_token = self
            .access_token
            .clone()
            .or_else(|| self.session_key.clone())
            .or_else(|| self.effective_access_token.clone())
            .or_else(|| self.api_key.clone())
            .unwrap_or_default();
        if access_token.is_empty() && self.refresh_token.is_none() {
            return None;
        }
        Some(CursorAuthState {
            access_token,
            refresh_token: self.refresh_token.clone(),
            membership_type: None,
            source: CursorAuthSource::SavedCredential,
        })
    }
}

pub fn cache_identity_key(state: &CursorAuthState) -> Option<String> {
    if let Some(sub) = token_subject(&state.access_token) {
        return Some(format!("cursor-{}", sha256_hex(sub.as_bytes())));
    }
    let cred = state
        .refresh_token
        .as_deref()
        .unwrap_or(&state.access_token);
    (!cred.is_empty()).then(|| format!("cursor-credential-{}", sha256_hex(cred.as_bytes())))
}

fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(digest.len() * 2);
    for b in digest {
        let _ = write!(out, "{b:02x}");
    }
    out
}

#[cfg(test)]
mod path_tests {
    use super::*;

    #[test]
    fn windows_paths_match_the_legacy_plugin_roots() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("Users/dana");
        let roaming = temp.path().join("Roaming");
        let env = |_: &str| None;
        let db = state_db_path_for(paths::Platform::Windows, &home, &env, Some(&roaming));
        assert_eq!(db, roaming.join("Cursor/User/globalStorage/state.vscdb"));
        let roaming_db = roaming.join("Cursor/User/globalStorage/state.vscdb");
        std::fs::create_dir_all(roaming_db.parent().unwrap()).unwrap();
        std::fs::write(&roaming_db, []).unwrap();
        assert_eq!(
            state_db_path_for(paths::Platform::Windows, &home, &env, Some(&roaming)),
            roaming_db
        );
        let cli = cli_auth_paths_for(paths::Platform::Windows, &home, &env, Some(&roaming));
        assert_eq!(cli[0], roaming.join("Cursor/auth.json"));
        assert!(cli.contains(&home.join(".config/Cursor/auth.json")));
        assert!(cli.contains(&roaming.join("cursor/auth.json")));
        assert!(cli_auth_paths_for(paths::Platform::MacOs, &home, &env, None).is_empty());
    }

    #[test]
    fn windows_cli_auth_file_is_read_when_other_sources_are_missing() {
        let dir = tempfile::tempdir().unwrap();
        let auth = dir.path().join("auth.json");
        std::fs::write(
            &auth,
            r#"{"accessToken":"cli-access","refreshToken":"cli-refresh"}"#,
        )
        .unwrap();
        let store = CursorAuthStore::with_backends(
            Arc::new(MemorySqlite::new(HashMap::new())),
            Arc::new(HostKeychainBackend),
        )
        .with_cli_auth_paths(vec![auth]);
        let state = store
            .load_auth_state(None, 1_784_115_000.0, false)
            .unwrap()
            .unwrap();
        assert_eq!(state.source, CursorAuthSource::CliFile);
        assert_eq!(state.access_token, "cli-access");
        assert_eq!(state.refresh_token.as_deref(), Some("cli-refresh"));
    }

    #[test]
    fn macos_path_keeps_application_support() {
        let home = std::path::Path::new("/Users/dana");
        let env = |_: &str| None;
        assert_eq!(
            state_db_path_for(paths::Platform::MacOs, home, &env, None),
            home.join("Library/Application Support/Cursor/User/globalStorage/state.vscdb")
        );
    }
}

/// In-memory SQLite stub for unit tests (shared with `tests.rs`).
#[cfg(test)]
pub struct MemorySqlite {
    pub values: Mutex<HashMap<String, String>>,
    pub written_values: Mutex<HashMap<String, String>>,
    pub fail_reads: bool,
}

#[cfg(test)]
impl MemorySqlite {
    pub fn new(initial: HashMap<String, String>) -> Self {
        MemorySqlite {
            values: Mutex::new(initial),
            written_values: Mutex::new(HashMap::new()),
            fail_reads: false,
        }
    }
}

#[cfg(test)]
impl SqlBackend for MemorySqlite {
    fn query_item(&self, key: &str) -> Result<Option<String>, String> {
        if self.fail_reads {
            return Err("injected state database read failure".into());
        }
        Ok(self
            .values
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(key)
            .cloned())
    }

    fn write_access_token(&self, value: &str) -> Result<(), String> {
        self.values
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(ACCESS_TOKEN_KEY.into(), value.into());
        self.written_values
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(ACCESS_TOKEN_KEY.into(), value.into());
        Ok(())
    }
}
