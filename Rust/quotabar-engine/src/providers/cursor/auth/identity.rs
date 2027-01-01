//! Credential-derived history identities and token expiry inspection.

use super::{CursorAuthState, REFRESH_LEEWAY_SECS};
use crate::parse;
use sha2::{Digest, Sha256};
use std::fmt::Write as _;
use std::sync::atomic::{AtomicU64, Ordering};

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

pub(super) fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(digest.len() * 2);
    for b in digest {
        let _ = write!(out, "{b:02x}");
    }
    out
}
