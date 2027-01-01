//! Platform credential backends used by the Cursor auth store.

use super::*;
use rusqlite::{Connection, OpenFlags};
#[cfg(test)]
use std::{collections::HashMap, sync::Mutex};

pub(super) struct LiveSqlBackend {
    pub(super) path: PathBuf,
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

pub(super) struct HostKeychainBackend;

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
