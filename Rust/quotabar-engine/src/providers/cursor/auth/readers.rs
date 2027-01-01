//! Local credential reads and conservative launch identity.

use super::*;

impl CursorAuthStore {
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

    pub(super) fn read_sqlite_snapshot(&self) -> Result<Option<CursorAuthState>, ()> {
        let mut access = self
            .sql
            .query_item(ACCESS_TOKEN_KEY)
            .map_err(|_| ())?
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let mut refresh_token = self
            .sql
            .query_item(REFRESH_TOKEN_KEY)
            .map_err(|_| ())?
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        if access.is_none() && refresh_token.is_none() {
            return Ok(None);
        }
        let encrypted = [&access, &refresh_token]
            .into_iter()
            .flatten()
            .any(|token| safe_storage::is_encrypted(token));
        if encrypted && self.cli_files.is_some() {
            // Windows retains a readable field when its paired desktop field is encrypted.
            // macOS keeps its existing desktop-decryption policy.
            access = access.filter(|token| !safe_storage::is_encrypted(token));
            refresh_token = refresh_token.filter(|token| !safe_storage::is_encrypted(token));
        }
        if encrypted && (self.cli_files.is_none() || (access.is_none() && refresh_token.is_none()))
        {
            return Ok(Some(CursorAuthState {
                access_token: access
                    .filter(|token| safe_storage::is_encrypted(token))
                    .unwrap_or_default(),
                refresh_token: None,
                membership_type: None,
                source: CursorAuthSource::EncryptedSqlite,
                cli_anchor: None,
            }));
        }
        Ok(Some(CursorAuthState {
            access_token: access.unwrap_or_default(),
            refresh_token,
            membership_type: None,
            source: CursorAuthSource::Sqlite,
            cli_anchor: None,
        }))
    }

    pub(super) fn read_membership_type(&self) -> Option<String> {
        self.sql
            .query_item(MEMBERSHIP_TYPE_KEY)
            .ok()
            .flatten()
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty())
    }

    pub(super) fn read_keychain_item(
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
