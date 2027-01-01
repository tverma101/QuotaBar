//! One adapter for the OS credential store used by the plugin host, the encrypted account
//! store, and the shared engine host. Keeping high-level policy (interaction, cancellation,
//! Google terms) in the callers means there is only one place that knows each store's quirks.

#[cfg(target_os = "linux")]
use std::path::Path;

/// Why the credential store gave no result. `missing` is true only when the store holds no
/// such item, so callers never disable a provider after a locked or unavailable store.
#[derive(Debug, PartialEq)]
pub(crate) struct KeyringError {
    pub(crate) missing: bool,
    pub(crate) message: String,
}

impl std::fmt::Display for KeyringError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

fn is_missing(error: &keyring::Error) -> bool {
    matches!(error, keyring::Error::NoEntry)
}

/// The signed-in OS user's account name for items QuotaBar writes itself.
pub(crate) fn current_platform_keychain_account() -> String {
    let user = std::env::var("USER")
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
        .or_else(|| {
            std::env::var("USERNAME")
                .ok()
                .map(|value| value.trim().to_string())
                .filter(|value| !value.is_empty())
        });
    if let Some(user) = user {
        return user;
    }
    #[cfg(target_os = "macos")]
    if let Ok(output) = std::process::Command::new("id").arg("-un").output()
        && output.status.success()
    {
        let user = String::from_utf8_lossy(&output.stdout).trim().to_string();
        if !user.is_empty() {
            return user;
        }
    }
    "quotabar-user".to_string()
}

/// Windows Credential Manager target for [zalando/go-keyring] (`agy`, Antigravity CLI):
/// `service:username`. The Rust `keyring` crate default is `username.service` instead.
#[cfg(target_os = "windows")]
fn windows_go_keyring_target(service: &str, user: &str) -> String {
    format!("{service}:{user}")
}

/// Credential Manager targets other tools use: go-keyring's `service:user`, then `service/user`
/// from Node's `keytar` (Factory's Droid). Both store raw UTF-8.
#[cfg(any(target_os = "windows", test))]
pub(crate) fn windows_foreign_keyring_targets(service: &str, user: &str) -> Vec<String> {
    if user.is_empty() {
        // gh's legacy active account has an empty username. Only a request
        // without a configured user may use this specific target.
        return if service == "gh:github.com" {
            vec![format!("{service}:")]
        } else {
            Vec::new()
        };
    }
    vec![format!("{service}:{user}"), format!("{service}/{user}")]
}

/// `zalando/go-keyring` writes raw UTF-8 bytes to Windows Credential Manager.
/// Rust `keyring::Entry::get_password` / `set_password` use UTF-16LE instead.
#[cfg(any(target_os = "windows", test))]
pub(crate) fn decode_windows_go_keyring_secret(secret: Vec<u8>) -> Result<String, String> {
    let value = String::from_utf8(secret)
        .map_err(|_| "go-keyring credential is not valid UTF-8".to_string())?;
    if value.trim().is_empty() {
        return Err("go-keyring credential is empty".to_string());
    }
    if value.contains('\0') {
        return Err("go-keyring credential unexpectedly contains NUL bytes".to_string());
    }
    Ok(value)
}

/// Decode a blob written by Rust `keyring` `set_password` (UTF-16LE, no BOM).
#[cfg(any(target_os = "windows", test))]
pub(crate) fn decode_windows_keyring_utf16le_secret(secret: &[u8]) -> Result<String, String> {
    if secret.is_empty() {
        return Err("UTF-16LE credential is empty".to_string());
    }
    if secret.len() % 2 != 0 {
        return Err("UTF-16LE credential has odd length".to_string());
    }
    let units: Vec<u16> = secret
        .chunks_exact(2)
        .map(|chunk| u16::from_le_bytes([chunk[0], chunk[1]]))
        .collect();
    let value = String::from_utf16(&units)
        .map_err(|_| "credential is not valid UTF-16LE".to_string())?;
    if value.trim().is_empty() {
        return Err("UTF-16LE credential is empty".to_string());
    }
    if value.contains('\0') {
        return Err("UTF-16LE credential unexpectedly contains NUL bytes".to_string());
    }
    Ok(value)
}

/// Prefer go-keyring UTF-8, then keyring-crate UTF-16LE (same target can be either).
#[cfg(any(target_os = "windows", test))]
pub(crate) fn decode_windows_credential_blob(secret: Vec<u8>) -> Result<String, String> {
    match decode_windows_go_keyring_secret(secret.clone()) {
        Ok(value) => Ok(value),
        Err(utf8_err) => decode_windows_keyring_utf16le_secret(&secret)
            .map_err(|utf16_err| format!("{utf8_err}; then UTF-16LE: {utf16_err}")),
    }
}

/// Reads a generic password from the platform store (Keychain, Secret Service, Credential Manager).
/// Matches [zalando/go-keyring](https://github.com/zalando/go-keyring) (`service` + `username` on Linux).
pub(crate) fn read_platform_keyring_password(
    service: &str,
    account: Option<&str>,
) -> Result<String, KeyringError> {
    #[cfg(target_os = "windows")]
    {
        return read_windows_keyring_password(service, account);
    }

    #[cfg(not(target_os = "windows"))]
    {
        let user = account.map(str::trim).filter(|a| !a.is_empty()).unwrap_or("");
        let keyring_err = match keyring::Entry::new(service, user).and_then(|entry| entry.get_password()) {
            Ok(password) if !password.trim().is_empty() => return Ok(password),
            Ok(_) => {
                return Err(KeyringError {
                    missing: true,
                    message: "platform keyring returned an empty secret".to_string(),
                });
            }
            Err(e) => e,
        };
        if !is_missing(&keyring_err) {
            return Err(KeyringError {
                missing: false,
                message: format!("keyring read failed: {keyring_err}"),
            });
        }

        #[cfg(target_os = "linux")]
        {
            return match read_linux_secret_tool_password(service, account) {
                Ok(password) if !password.trim().is_empty() => Ok(password),
                Ok(_) => Err(KeyringError {
                    missing: true,
                    message: format!("{keyring_err}; secret-tool lookup returned empty secret"),
                }),
                Err(secret_tool_err) => {
                    let missing = secret_tool_err.contains("returned no entry")
                        || secret_tool_err.contains("returned empty secret")
                        || secret_tool_err.contains("not installed");
                    Err(KeyringError {
                        missing,
                        message: format!("{keyring_err}; {secret_tool_err}"),
                    })
                }
            };
        }

        #[cfg(not(target_os = "linux"))]
        {
            Err(KeyringError { missing: true, message: "keyring read failed".to_string() })
        }
    }
}

pub(crate) fn write_platform_keyring_password(
    service: &str,
    account: Option<&str>,
    value: &str,
) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        return write_windows_keyring_password(service, account, value);
    }
    #[cfg(not(target_os = "windows"))]
    {
        let user = account.map(str::trim).filter(|a| !a.is_empty()).unwrap_or("");
        keyring::Entry::new(service, user)
            .map_err(|e| e.to_string())?
            .set_password(value)
            .map_err(|e| e.to_string())
    }
}

pub(crate) fn delete_platform_keyring_password(
    service: &str,
    account: Option<&str>,
) -> Result<(), KeyringError> {
    #[cfg(target_os = "windows")]
    {
        let user = account.map(str::trim).filter(|a| !a.is_empty()).unwrap_or("");
        let mut errors: Vec<String> = Vec::new();
        let mut deleted_any = false;
        let mut missing = true;
        // Credential Manager can hold the same secret under several target layouts
        // (go-keyring, keytar, keyring crate). Delete every copy so the next read
        // cannot fall back to a stale duplicate.
        for target in windows_foreign_keyring_targets(service, user) {
            match keyring::Entry::new_with_target(&target, service, user) {
                Ok(entry) => match entry.delete_credential() {
                    Ok(()) => deleted_any = true,
                    Err(e) => {
                        missing &= is_missing(&e);
                        errors.push(format!("target {service} delete: {e}"));
                    }
                },
                Err(e) => {
                    missing = false;
                    errors.push(format!("target {service}: {e}"));
                }
            }
        }
        match keyring::Entry::new(service, user).and_then(|entry| entry.delete_credential()) {
            Ok(()) => deleted_any = true,
            Err(e) => {
                missing &= is_missing(&e);
                errors.push(format!("keyring crate default: {e}"));
            }
        }
        if deleted_any {
            return Ok(());
        }
        return Err(KeyringError { missing, message: errors.join("; ") });
    }
    #[cfg(not(target_os = "windows"))]
    {
        let user = account.map(str::trim).filter(|a| !a.is_empty()).unwrap_or("");
        keyring::Entry::new(service, user)
            .and_then(|entry| entry.delete_credential())
            .map_err(|e| KeyringError { missing: is_missing(&e), message: e.to_string() })
    }
}

/// Whether an item exists, from its attributes only. The engine's service-only lookup checks
/// both the service-only layout and the signed-in user's layout, because QuotaBar writes its
/// own items under the OS user. `None` when the store cannot answer without a secret read.
pub(crate) fn platform_keyring_item_exists(service: &str) -> Option<bool> {
    #[cfg(target_os = "windows")]
    {
        let mut candidates: Vec<(Option<String>, String)> = Vec::new();
        candidates.push((None, String::new()));
        for target in windows_foreign_keyring_targets(service, "") {
            candidates.push((Some(target), String::new()));
        }
        let current_user = current_platform_keychain_account();
        candidates.push((None, current_user.clone()));
        for target in windows_foreign_keyring_targets(service, &current_user) {
            candidates.push((Some(target), current_user.clone()));
        }
        let mut saw_error = false;
        for (target, user) in candidates {
            let entry = match target.as_deref() {
                Some(target) => keyring::Entry::new_with_target(target, service, &user),
                None => keyring::Entry::new(service, &user),
            };
            match entry.and_then(|entry| entry.get_attributes()) {
                Ok(_) => return Some(true),
                Err(keyring::Error::NoEntry) => {}
                Err(_) => saw_error = true,
            }
        }
        if saw_error { None } else { Some(false) }
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = service;
        None
    }
}

#[cfg(target_os = "windows")]
fn read_windows_keyring_password(
    service: &str,
    account: Option<&str>,
) -> Result<String, KeyringError> {
    let user = account.map(str::trim).filter(|a| !a.is_empty()).unwrap_or("");
    // These messages reach the log, so they name the service only: the target also holds the user name.
    let mut errors: Vec<String> = Vec::new();
    let mut missing = true;

    for target in windows_foreign_keyring_targets(service, user) {
        match keyring::Entry::new_with_target(&target, service, user) {
            Ok(entry) => {
                // Prefer raw bytes: agy stores UTF-8; QuotaBar refresh may have stored UTF-16LE.
                match entry.get_secret() {
                    Ok(secret) => match decode_windows_credential_blob(secret) {
                        Ok(password) => return Ok(password),
                        Err(e) => {
                            missing = false;
                            errors.push(format!("target {service} get_secret: {e}"));
                        }
                    },
                    Err(e) => {
                        missing &= is_missing(&e);
                        errors.push(format!("target {service} get_secret: {e}"));
                    }
                }
                // Same target via get_password (UTF-16LE path inside the crate).
                match entry.get_password() {
                    Ok(password) if !password.trim().is_empty() => return Ok(password),
                    Ok(_) => {
                        missing = false;
                        errors.push(format!("target {service} get_password: empty"));
                    }
                    Err(e) => {
                        missing &= is_missing(&e);
                        errors.push(format!("target {service} get_password: {e}"));
                    }
                }
            }
            Err(e) => {
                missing = false;
                errors.push(format!("target {service}: {e}"));
            }
        }
    }

    match keyring::Entry::new(service, user).and_then(|entry| entry.get_password()) {
        Ok(password) if !password.trim().is_empty() => return Ok(password),
        Ok(_) => {
            missing = false;
            errors.push("keyring crate default: empty".to_string());
        }
        Err(e) => {
            missing &= is_missing(&e);
            errors.push(format!("keyring crate default: {e}"));
        }
    }

    Err(KeyringError { missing, message: errors.join("; ") })
}

#[cfg(target_os = "windows")]
fn write_windows_keyring_password(
    service: &str,
    account: Option<&str>,
    value: &str,
) -> Result<(), String> {
    let user = account.map(str::trim).filter(|a| !a.is_empty()).unwrap_or("");
    if !user.is_empty() {
        let go_target = windows_go_keyring_target(service, user);
        if let Ok(entry) = keyring::Entry::new_with_target(&go_target, service, user) {
            // Write raw UTF-8 so `agy` / go-keyring can still read the same target.
            if entry.set_secret(value.as_bytes()).is_ok() {
                return Ok(());
            }
            if entry.set_password(value).is_ok() {
                return Ok(());
            }
        }
    }
    keyring::Entry::new(service, user)
        .map_err(|e| e.to_string())?
        .set_password(value)
        .map_err(|e| e.to_string())
}

#[cfg(target_os = "linux")]
fn dbus_session_bus_address() -> Option<String> {
    if let Ok(addr) = std::env::var("DBUS_SESSION_BUS_ADDRESS") {
        let trimmed = addr.trim();
        if !trimmed.is_empty() {
            return Some(trimmed.to_string());
        }
    }
    let uid = unsafe { libc::getuid() };
    let bus_path = format!("/run/user/{uid}/bus");
    if Path::new(&bus_path).exists() {
        return Some(format!("unix:path={bus_path}"));
    }
    None
}

#[cfg(target_os = "linux")]
fn read_linux_secret_tool_password(service: &str, account: Option<&str>) -> Result<String, String> {
    let secret_tool = ["secret-tool", "/usr/bin/secret-tool"]
        .into_iter()
        .find(|path| Path::new(path).is_file());
    let secret_tool = secret_tool.ok_or_else(|| {
        "secret-tool not installed (install libsecret-tools for Linux keyring access)".to_string()
    })?;

    let mut cmd = std::process::Command::new(secret_tool);
    cmd.arg("lookup").arg("service").arg(service);
    if let Some(user) = account.map(str::trim).filter(|a| !a.is_empty()) {
        cmd.arg("username").arg(user);
    }
    if let Some(addr) = dbus_session_bus_address() {
        cmd.env("DBUS_SESSION_BUS_ADDRESS", addr);
    }

    let output = cmd.output().map_err(|e| format!("secret-tool failed: {e}"))?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        let first_line = stderr.lines().next().unwrap_or("").trim();
        return Err(if first_line.is_empty() {
            "secret-tool lookup returned no entry".to_string()
        } else {
            first_line.to_string()
        });
    }
    let password = String::from_utf8_lossy(&output.stdout).trim().to_string();
    if password.is_empty() {
        return Err("secret-tool lookup returned empty secret".to_string());
    }
    Ok(password)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn foreign_targets_cover_go_keyring_keytar_and_gh_legacy() {
        assert_eq!(
            windows_foreign_keyring_targets("Factory CLI", "auth-encryption-key"),
            ["Factory CLI:auth-encryption-key", "Factory CLI/auth-encryption-key"]
        );
        assert!(windows_foreign_keyring_targets("Factory CLI", "").is_empty());
        assert_eq!(windows_foreign_keyring_targets("gh:github.com", ""), ["gh:github.com:"]);
        assert_eq!(
            windows_foreign_keyring_targets("gh:github.com", "alice"),
            ["gh:github.com:alice", "gh:github.com/alice"]
        );
    }

    #[test]
    fn credential_blobs_accept_go_keyring_utf8_then_keyring_utf16le() {
        let utf8 = br#"{"token":{"access_token":"from-agy"}}"#.to_vec();
        assert_eq!(
            decode_windows_credential_blob(utf8).expect("utf8"),
            r#"{"token":{"access_token":"from-agy"}}"#
        );
        let utf16 = "secret-value"
            .encode_utf16()
            .flat_map(u16::to_le_bytes)
            .collect::<Vec<_>>();
        assert_eq!(decode_windows_credential_blob(utf16).expect("utf16"), "secret-value");
    }
}
