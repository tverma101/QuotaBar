//! Cursor credential resolution across Cursor's SQLite state DB and macOS Keychain (`CursorAuthStore.swift`).

use super::grok_bot::{GrokBotBackend, LiveGrokBot, NoGrokBot};
use crate::context::RefreshContext;
use crate::host::{
    self, auth_tag, diagnostic_gate, SecureAccount, SecureReadOutcome, SecureReadRequest,
    SecureWriteOutcome, SecureWriteRequest,
};
use crate::parse;
use crate::{paths, qlog};
use rusqlite::{Connection, OpenFlags};
use sha2::{Digest, Sha256};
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
    /// Grok Bot.app's login. Read-only: QuotaBar never renews or rewrites it.
    GrokBot,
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
    fn query_items(&self, keys: &[&str]) -> Result<HashMap<String, String>, String> {
        let mut values = HashMap::new();
        for key in keys {
            if let Some(value) = self.query_item(key)? {
                values.insert((*key).to_owned(), value);
            }
        }
        Ok(values)
    }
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
        self.query_items(&[key]).map(|mut items| items.remove(key))
    }

    fn query_items(&self, keys: &[&str]) -> Result<HashMap<String, String>, String> {
        let mut items = HashMap::new();
        let Some(connection) =
            crate::sqlite::open_read_only(&self.path).map_err(|error| error.to_string())?
        else {
            return Ok(items);
        };
        let placeholders = vec!["?"; keys.len()].join(", ");
        let sql = format!("SELECT key, value FROM ItemTable WHERE key IN ({placeholders})");
        let mut statement = match connection.prepare(&sql) {
            Ok(statement) => statement,
            Err(err) if err.to_string().contains("no such table") => return Ok(items),
            Err(err) => return Err(err.to_string()),
        };
        let mut rows = statement
            .query(rusqlite::params_from_iter(keys))
            .map_err(|error| error.to_string())?;
        while let Some(row) = rows.next().map_err(|error| error.to_string())? {
            let key: String = row.get(0).map_err(|error| error.to_string())?;
            let field = row.get_ref(1).map_err(|error| error.to_string())?;
            if let Some(value) = crate::sqlite::value_as_text(field) {
                items.insert(key, value);
            }
        }
        Ok(items)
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

#[derive(Clone)]
pub struct CursorAuthStore {
    sql: Arc<dyn SqlBackend>,
    keychain: Arc<dyn KeychainBackend>,
    grok_bot: Arc<dyn GrokBotBackend>,
}

impl CursorAuthStore {
    pub fn live() -> Self {
        Self::at_path(paths::platform_app_support().join(STATE_DB_RELATIVE))
    }

    pub fn at_path(db_path: PathBuf) -> Self {
        CursorAuthStore {
            sql: Arc::new(LiveSqlBackend { path: db_path }),
            keychain: Arc::new(HostKeychainBackend),
            grok_bot: Arc::new(LiveGrokBot::live()),
        }
    }

    pub fn with_backends(sql: Arc<dyn SqlBackend>, keychain: Arc<dyn KeychainBackend>) -> Self {
        CursorAuthStore {
            sql,
            keychain,
            grok_bot: Arc::new(NoGrokBot),
        }
    }

    pub fn with_grok_bot(mut self, grok_bot: Arc<dyn GrokBotBackend>) -> Self {
        self.grok_bot = grok_bot;
        self
    }

    pub fn has_local_credentials(&self) -> bool {
        match self.read_sqlite_snapshot() {
            Ok((Some(_), _)) | Err(()) => return true,
            Ok((None, _)) => {}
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
    }

    pub fn load_auth_state(
        &self,
        ctx: Option<&RefreshContext>,
        now: f64,
        force_keychain_refresh_read: bool,
    ) -> Result<Option<CursorAuthState>, CursorAuthError> {
        let sqlite_result = self.read_sqlite_snapshot();
        let sqlite_unreadable = sqlite_result.is_err();
        let (sqlite_state, membership) = sqlite_result.unwrap_or_default();

        let sqlite_can_auth = sqlite_state.as_ref().is_some_and(|s| {
            (!s.access_token.is_empty() && !is_token_expired(&s.access_token, now))
                || s.refresh_token.is_some()
        });
        let sqlite_looks_free = membership.as_deref() == Some("free");
        let sqlite_subject = sqlite_state
            .as_ref()
            .and_then(|s| token_subject(&s.access_token));
        let needs_keychain_for_selection = sqlite_looks_free && sqlite_subject.is_some();

        if sqlite_can_auth && !sqlite_looks_free {
            return Ok(sqlite_state.map(|mut s| {
                s.membership_type = membership;
                s
            }));
        }

        // Grok Bot.app holds the login people sign in with today. Use it whenever Cursor's own
        // database cannot authenticate. If it is blocked or stale, remember why: an expired CLI
        // login in Keychain must not hide the Grok Bot permission or renewal the user can act on.
        let mut grok_bot_issue = None;
        if !sqlite_can_auth {
            match self.grok_bot.read_access_token(ctx) {
                Ok(Some(token)) if !is_token_expired(&token, now) => {
                    return Ok(Some(CursorAuthState {
                        access_token: token,
                        refresh_token: None,
                        membership_type: membership,
                        source: CursorAuthSource::GrokBot,
                    }));
                }
                Ok(Some(_)) => grok_bot_issue = Some(CursorAuthError::DesktopLoginStale),
                Ok(None) => {}
                Err(CursorAuthError::Cancelled) => return Err(CursorAuthError::Cancelled),
                Err(err) => grok_bot_issue = Some(err),
            }
        }

        // When SQLite can still authenticate, checking Keychain is optional and stays silent.
        // An expired SQLite token without a refresh token needs the manual retry's permission.
        let kc_ctx = if sqlite_can_auth && !needs_keychain_for_selection {
            None
        } else {
            ctx
        };
        let kc_access = match self.read_keychain_item(KEYCHAIN_ACCESS_SERVICE, kc_ctx) {
            Ok(tok) => tok,
            Err(CursorAuthError::Cancelled) => return Err(CursorAuthError::Cancelled),
            Err(CursorAuthError::CredentialPermissionRequired) => {
                if sqlite_can_auth && !needs_keychain_for_selection {
                    return Ok(sqlite_state.map(|mut s| {
                        s.membership_type = membership;
                        s
                    }));
                }
                return Err(grok_bot_issue.unwrap_or(CursorAuthError::CredentialPermissionRequired));
            }
            Err(err) if !sqlite_can_auth || needs_keychain_for_selection => {
                return Err(grok_bot_issue.unwrap_or(err))
            }
            Err(_) => None,
        };

        let kc_subject = kc_access.as_deref().and_then(token_subject);
        let subjects_differ = sqlite_looks_free
            && kc_access.is_some()
            && kc_subject.is_some()
            && sqlite_subject != kc_subject;

        if !sqlite_can_auth || subjects_differ {
            if let Some(kc_tok) = kc_access {
                if is_token_expired(&kc_tok, now) {
                    if let Some(issue) = grok_bot_issue {
                        return Err(issue);
                    }
                }
                let rotation_required =
                    force_keychain_refresh_read || is_token_expired(&kc_tok, now);
                let kc_refresh = if rotation_required {
                    // The selected Keychain account needs its own refresh token when the access
                    // token has expired, even if a different free account remains valid in SQLite.
                    self.read_keychain_item(KEYCHAIN_REFRESH_SERVICE, ctx)?
                } else if kc_subject.is_none() {
                    // An opaque access token can change on rotation without changing accounts.
                    // Reuse the refresh-item identity when it is already readable without a prompt.
                    match self.read_keychain_item(KEYCHAIN_REFRESH_SERVICE, None) {
                        Ok(token) => token,
                        Err(CursorAuthError::Cancelled) => return Err(CursorAuthError::Cancelled),
                        Err(_) => None,
                    }
                } else {
                    None
                };
                return Ok(Some(CursorAuthState {
                    access_token: kc_tok,
                    refresh_token: kc_refresh,
                    membership_type: membership,
                    source: CursorAuthSource::Keychain,
                }));
            }
        }

        if let Some(mut s) = sqlite_state {
            s.membership_type = membership;
            return Ok(Some(s));
        }
        if let Some(issue) = grok_bot_issue {
            return Err(issue);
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
            // Grok Bot renews its own login; QuotaBar never writes it.
            CursorAuthSource::GrokBot => return Err(CursorAuthError::SessionExpired),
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
        let (state, membership) = self.read_sqlite_snapshot().ok()?;
        if membership.as_deref() == Some("free") {
            return None;
        }
        let state = state?;
        if state.refresh_token.is_none() && is_token_expired(&state.access_token, now) {
            return None;
        }
        cache_identity_key(&state)
    }

    fn read_sqlite_snapshot(&self) -> Result<(Option<CursorAuthState>, Option<String>), ()> {
        let mut values = self
            .sql
            .query_items(&[ACCESS_TOKEN_KEY, REFRESH_TOKEN_KEY, MEMBERSHIP_TYPE_KEY])
            .map_err(|_| ())?;
        let mut take = |key: &str| {
            values
                .remove(key)
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
        };
        let access = take(ACCESS_TOKEN_KEY);
        let refresh_token = take(REFRESH_TOKEN_KEY);
        let membership = take(MEMBERSHIP_TYPE_KEY).map(|value| value.to_ascii_lowercase());
        if access.is_none() && refresh_token.is_none() {
            return Ok((None, membership));
        }
        let auth = CursorAuthState {
            access_token: access.unwrap_or_default(),
            refresh_token,
            membership_type: None,
            source: CursorAuthSource::Sqlite,
        };
        Ok((Some(auth), membership))
    }

    fn read_keychain_item(
        &self,
        service: &str,
        ctx: Option<&RefreshContext>,
    ) -> Result<Option<String>, CursorAuthError> {
        let first_failure = match self
            .keychain
            .read_item(service, SecureAccount::CurrentUser, ctx)
        {
            Ok(Some(val)) => return Ok(Some(val)),
            Ok(None) => None,
            Err(CursorAuthError::Cancelled) => return Err(CursorAuthError::Cancelled),
            Err(err @ CursorAuthError::CredentialPermissionRequired) => return Err(err),
            Err(err) => Some(err),
        };
        match (
            self.keychain.read_item(service, SecureAccount::Any, ctx),
            first_failure,
        ) {
            (Ok(None), Some(err)) => Err(err),
            (result, _) => result,
        }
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
