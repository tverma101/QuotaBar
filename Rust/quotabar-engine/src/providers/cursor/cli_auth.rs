//! Read-only Stable CLI credentials and an immutable anchor for in-memory token refreshes.

use super::auth::{CursorAuthError, CursorAuthSource, CursorAuthState};
use super::safe_storage;
use sha2::{Digest, Sha256};
use std::io::Read;
use std::path::PathBuf;

const MAX_CREDENTIAL_BYTES: u64 = 64 * 1024;

#[derive(Clone, PartialEq, Eq)]
pub(super) struct CliAnchor {
    path: PathBuf,
    digest: [u8; 32],
}

impl std::fmt::Debug for CliAnchor {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("CliAnchor([REDACTED])")
    }
}

pub(super) struct CliAuthFiles {
    paths: Vec<PathBuf>,
}

impl CliAuthFiles {
    #[cfg(any(windows, test))]
    pub(super) fn new(paths: Vec<PathBuf>) -> Self {
        Self { paths }
    }

    pub(super) fn load(&self) -> Result<Option<CursorAuthState>, CursorAuthError> {
        for path in &self.paths {
            match path.metadata() {
                Ok(metadata) if metadata.is_file() => {}
                Ok(_) => continue,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
                Err(_) => return Err(CursorAuthError::CredentialsUnreadable),
            }
            let mut bytes = Vec::new();
            std::fs::File::open(path)
                .and_then(|file| file.take(MAX_CREDENTIAL_BYTES + 1).read_to_end(&mut bytes))
                .map_err(|_| CursorAuthError::CredentialsUnreadable)?;
            if bytes.len() as u64 > MAX_CREDENTIAL_BYTES {
                return Err(CursorAuthError::CredentialsUnreadable);
            }
            let text =
                std::str::from_utf8(&bytes).map_err(|_| CursorAuthError::CredentialsUnreadable)?;
            let object: serde_json::Map<String, serde_json::Value> =
                serde_json::from_str(text.strip_prefix('﻿').unwrap_or(text))
                    .map_err(|_| CursorAuthError::CredentialsUnreadable)?;
            let token = |key| {
                object
                    .get(key)
                    .and_then(serde_json::Value::as_str)
                    .map(str::trim)
                    .filter(|token| !token.is_empty() && !safe_storage::is_encrypted(token))
                    .map(str::to_owned)
            };
            let access = token("accessToken");
            let refresh = token("refreshToken");
            // The first existing file owns this login, including an empty signed-out file.
            if access.is_none() && refresh.is_none() {
                return Ok(None);
            }
            return Ok(Some(CursorAuthState {
                access_token: access.unwrap_or_default(),
                refresh_token: refresh,
                membership_type: None,
                source: CursorAuthSource::CliFile,
                cli_anchor: Some(CliAnchor {
                    path: path.clone(),
                    digest: Sha256::digest(&bytes).into(),
                }),
            }));
        }
        Ok(None)
    }
}
