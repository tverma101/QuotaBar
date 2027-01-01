//! What the shared engine asks of this app: one log, environment values, and saved credentials.
//!
//! Credential access goes through the same OS-store adapter as the plugin host and the encrypted
//! account store. Windows Credential Manager never prompts, so background and manual reads are
//! both silent there. On other hosts (tests and the CLI) a background read never opens a prompt.

use crate::google_terms;
use crate::log_redaction::redact_absolute_paths;
use crate::platform_credentials::{self, KeyringError};
use log::LevelFilter;
use quotabar_engine::host::{
    Host, LogLevel, SecureAccount, SecureDeleteOutcome, SecureDeleteRequest, SecureReadOutcome,
    SecureReadRequest, SecureWriteOutcome, SecureWriteRequest,
};
use std::collections::VecDeque;
use std::sync::{LazyLock, Mutex};

pub struct EngineHost;

/// Request IDs cancelled while a refresh was in flight. The engine remembers cancels for the
/// life of the process, so this keeps a bounded copy for host reads that already started.
const MAX_CANCELLED_REQUESTS: usize = 256;
static CANCELLED_REQUESTS: LazyLock<Mutex<VecDeque<u64>>> =
    LazyLock::new(|| Mutex::new(VecDeque::new()));

/// Remember that a refresh was cancelled before the host answers its next credential read.
pub(crate) fn cancel_request(request_id: u64) {
    let mut cancelled = CANCELLED_REQUESTS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    if cancelled.contains(&request_id) {
        return;
    }
    while cancelled.len() >= MAX_CANCELLED_REQUESTS {
        cancelled.pop_front();
    }
    cancelled.push_back(request_id);
}

fn request_cancelled(request_id: Option<u64>) -> bool {
    let Some(request_id) = request_id else {
        return false;
    };
    CANCELLED_REQUESTS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .contains(&request_id)
}

/// The small set of OS-store operations the engine needs. A fake backend in tests exercises
/// every outcome, including prompt and deferral states Windows Credential Manager never returns.
trait CredentialBackend: Send + Sync {
    fn read(&self, service: &str, account: Option<&str>) -> SecureReadOutcome;
    fn write(&self, service: &str, account: Option<&str>, value: &str) -> SecureWriteOutcome;
    fn delete(&self, service: &str, account: Option<&str>) -> SecureDeleteOutcome;
    fn exists(&self, service: &str) -> Option<bool>;
}

struct SystemBackend;

impl CredentialBackend for SystemBackend {
    fn read(&self, service: &str, account: Option<&str>) -> SecureReadOutcome {
        read_outcome(platform_credentials::read_platform_keyring_password(service, account))
    }

    fn write(&self, service: &str, account: Option<&str>, value: &str) -> SecureWriteOutcome {
        match platform_credentials::write_platform_keyring_password(service, account, value) {
            Ok(()) => SecureWriteOutcome::Written,
            Err(message) => SecureWriteOutcome::Failed { message: redact_absolute_paths(&message) },
        }
    }

    fn delete(&self, service: &str, account: Option<&str>) -> SecureDeleteOutcome {
        delete_outcome(platform_credentials::delete_platform_keyring_password(service, account))
    }

    fn exists(&self, service: &str) -> Option<bool> {
        platform_credentials::platform_keyring_item_exists(service)
    }
}

impl Host for EngineHost {
    /// The engine already removed secrets and home paths. This also masks every other absolute path.
    fn log(&self, level: LogLevel, tag: &str, message: &str) {
        let level = match level {
            LogLevel::Error => log::Level::Error,
            LogLevel::Warn => log::Level::Warn,
            LogLevel::Info => log::Level::Info,
            LogLevel::Debug => log::Level::Debug,
        };
        log::log!(target: "quotabar_engine", level, "[{tag}] {}", redact_absolute_paths(message));
    }

    fn log_level(&self) -> LogLevel {
        engine_level(log::max_level())
    }

    fn secure_read(&self, request: &SecureReadRequest) -> SecureReadOutcome {
        read_request(&SystemBackend, request, !cfg!(windows))
    }

    fn secure_write(&self, request: &SecureWriteRequest) -> SecureWriteOutcome {
        write_request(&SystemBackend, request)
    }

    fn secure_delete(&self, request: &SecureDeleteRequest) -> SecureDeleteOutcome {
        delete_request(&SystemBackend, request)
    }

    fn secure_exists(&self, service: &str) -> Option<bool> {
        SystemBackend.exists(service)
    }

    fn env_var(&self, name: &str) -> Option<String> {
        env_value(std::env::var(name).ok(), || {
            #[cfg(windows)]
            return quotabar_engine::windows_environment::persisted_path(name);
            #[cfg(not(windows))]
            None
        })
    }

    fn save_saved_credential(
        &self,
        update: &quotabar_engine::host::SavedCredentialUpdate,
    ) -> quotabar_engine::host::SavedCredentialSaveOutcome {
        use quotabar_engine::host::SavedCredentialSaveOutcome;
        let path = crate::provider_accounts::store_path(&quotabar_engine::paths::app_data());
        let store = match crate::provider_accounts::load_store_path(&path) {
            Ok(store) => store,
            Err(error) => {
                log::warn!("[engine] could not read saved accounts for token rotation: {error}");
                return SavedCredentialSaveOutcome::Failed;
            }
        };
        let Some(current) = store.accounts.get(&update.instance_id) else {
            return SavedCredentialSaveOutcome::Stale;
        };
        let credential = &current.credential;
        if credential.access_token != update.expected.access_token
            || credential.refresh_token != update.expected.refresh_token
            || credential.session_key != update.expected.session_key
        {
            return SavedCredentialSaveOutcome::Stale;
        }
        let next = crate::provider_accounts::ProviderCredential {
            access_token: update.update.access_token.clone(),
            refresh_token: update.update.refresh_token.clone(),
            session_key: update.update.session_key.clone(),
            expires_at: update.update.expires_at,
        };
        match crate::provider_accounts::update_credential_at_path(
            &path,
            &update.instance_id,
            credential,
            next,
        ) {
            Ok(Some(_)) => SavedCredentialSaveOutcome::Saved,
            Ok(None) => SavedCredentialSaveOutcome::Stale,
            Err(error) => {
                log::warn!("[engine] could not save rotated account credential: {error}");
                SavedCredentialSaveOutcome::Failed
            }
        }
    }
}

fn engine_level(filter: LevelFilter) -> LogLevel {
    match filter {
        LevelFilter::Off | LevelFilter::Error => LogLevel::Error,
        LevelFilter::Warn => LogLevel::Warn,
        LevelFilter::Info => LogLevel::Info,
        LevelFilter::Debug | LevelFilter::Trace => LogLevel::Debug,
    }
}

/// A value set for this process wins over a folder saved in Windows Settings after sign-in.
fn env_value(process: Option<String>, persisted: impl FnOnce() -> Option<String>) -> Option<String> {
    process.filter(|value| !value.trim().is_empty()).or_else(persisted)
}

/// The plugin host refuses the same logins, so moving a provider here cannot open them.
fn google_blocked(provider: &str) -> bool {
    let blocked = google_terms::blocks(google_terms::is_antigravity_plugin(provider));
    if blocked {
        log::warn!("[auth:{provider}] refused saved login: {}", google_terms::BLOCKED_MESSAGE);
    }
    blocked
}

fn account_name(account: &SecureAccount) -> Option<String> {
    match account {
        SecureAccount::Any => None,
        SecureAccount::CurrentUser => Some(platform_credentials::current_platform_keychain_account()),
        SecureAccount::Named(name) => Some(name.clone()),
    }
}

/// Applies host policy around a credential store. A prompt-capable store is never asked to read
/// in the background; a cancelled refresh stops before touching the store.
fn read_request(
    backend: &dyn CredentialBackend,
    request: &SecureReadRequest,
    store_can_prompt: bool,
) -> SecureReadOutcome {
    if google_blocked(&request.provider) {
        return SecureReadOutcome::Denied;
    }
    if request_cancelled(request.request_id) {
        return SecureReadOutcome::Cancelled;
    }
    if store_can_prompt && !request.allow_interaction {
        return SecureReadOutcome::InteractionRequired;
    }
    let account = account_name(&request.account);
    match backend.read(&request.service, account.as_deref()) {
        SecureReadOutcome::Failed { message } => {
            SecureReadOutcome::Failed { message: redact_absolute_paths(&message) }
        }
        other => other,
    }
}

fn write_request(
    backend: &dyn CredentialBackend,
    request: &SecureWriteRequest,
) -> SecureWriteOutcome {
    if google_blocked(&request.provider) {
        return SecureWriteOutcome::Failed { message: google_terms::BLOCKED_MESSAGE.into() };
    }
    let account = account_name(&request.account);
    match backend.write(&request.service, account.as_deref(), &request.value) {
        SecureWriteOutcome::Failed { message } => {
            SecureWriteOutcome::Failed { message: redact_absolute_paths(&message) }
        }
        other => other,
    }
}

fn delete_request(
    backend: &dyn CredentialBackend,
    request: &SecureDeleteRequest,
) -> SecureDeleteOutcome {
    if google_blocked(&request.provider) {
        return SecureDeleteOutcome::Failed { message: google_terms::BLOCKED_MESSAGE.into() };
    }
    let account = account_name(&request.account);
    match backend.delete(&request.service, account.as_deref()) {
        SecureDeleteOutcome::Failed { message } => {
            SecureDeleteOutcome::Failed { message: redact_absolute_paths(&message) }
        }
        other => other,
    }
}

fn read_outcome(result: Result<String, KeyringError>) -> SecureReadOutcome {
    match result {
        Ok(value) => SecureReadOutcome::Found { value },
        Err(error) if error.missing => SecureReadOutcome::NotFound,
        Err(error) => SecureReadOutcome::Failed { message: error.message },
    }
}

fn delete_outcome(result: Result<(), KeyringError>) -> SecureDeleteOutcome {
    match result {
        Ok(()) => SecureDeleteOutcome::Deleted,
        Err(error) if error.missing => SecureDeleteOutcome::NotFound,
        Err(error) => SecureDeleteOutcome::Failed { message: error.message },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct FakeBackend {
        read: SecureReadOutcome,
        write: SecureWriteOutcome,
        delete: SecureDeleteOutcome,
        exists: Option<bool>,
        reads: std::sync::atomic::AtomicUsize,
    }

    impl FakeBackend {
        fn new() -> Self {
            Self {
                read: SecureReadOutcome::NotFound,
                write: SecureWriteOutcome::Written,
                delete: SecureDeleteOutcome::Deleted,
                exists: Some(false),
                reads: std::sync::atomic::AtomicUsize::new(0),
            }
        }
    }

    impl CredentialBackend for FakeBackend {
        fn read(&self, _service: &str, _account: Option<&str>) -> SecureReadOutcome {
            self.reads.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            self.read.clone()
        }
        fn write(&self, _service: &str, _account: Option<&str>, _value: &str) -> SecureWriteOutcome {
            self.write.clone()
        }
        fn delete(&self, _service: &str, _account: Option<&str>) -> SecureDeleteOutcome {
            self.delete.clone()
        }
        fn exists(&self, _service: &str) -> Option<bool> {
            self.exists
        }
    }

    fn failure(missing: bool) -> KeyringError {
        KeyringError { missing, message: "store locked".into() }
    }

    #[test]
    fn a_missing_login_is_not_reported_as_a_failed_store() {
        assert_eq!(read_outcome(Ok("value".into())), SecureReadOutcome::Found { value: "value".into() });
        assert_eq!(read_outcome(Err(failure(true))), SecureReadOutcome::NotFound);
        assert_eq!(
            read_outcome(Err(failure(false))),
            SecureReadOutcome::Failed { message: "store locked".into() }
        );
        assert_eq!(delete_outcome(Ok(())), SecureDeleteOutcome::Deleted);
        assert_eq!(delete_outcome(Err(failure(true))), SecureDeleteOutcome::NotFound);
        assert_eq!(
            delete_outcome(Err(failure(false))),
            SecureDeleteOutcome::Failed { message: "store locked".into() }
        );
    }

    #[test]
    fn every_credential_outcome_survives_the_host_policy() {
        let mut request = SecureReadRequest::silent("service", SecureAccount::Any, "cursor");
        request.allow_interaction = true;
        for outcome in [
            SecureReadOutcome::Found { value: "token".into() },
            SecureReadOutcome::NotFound,
            SecureReadOutcome::InteractionRequired,
            SecureReadOutcome::Denied,
            SecureReadOutcome::Deferred,
            SecureReadOutcome::Cancelled,
            SecureReadOutcome::Failed { message: "store unavailable".into() },
        ] {
            let mut backend = FakeBackend::new();
            backend.read = outcome.clone();
            assert_eq!(read_request(&backend, &request, false), outcome);
        }
    }

    #[test]
    fn background_reads_do_not_prompt_a_store_that_can_prompt() {
        let mut backend = FakeBackend::new();
        backend.read = SecureReadOutcome::Found { value: "token".into() };
        let request = SecureReadRequest::silent("service", SecureAccount::Any, "cursor");
        assert_eq!(read_request(&backend, &request, true), SecureReadOutcome::InteractionRequired);
        assert_eq!(backend.reads.load(std::sync::atomic::Ordering::SeqCst), 0);

        let mut manual = request.clone();
        manual.allow_interaction = true;
        assert_eq!(
            read_request(&backend, &manual, true),
            SecureReadOutcome::Found { value: "token".into() }
        );
        assert_eq!(backend.reads.load(std::sync::atomic::Ordering::SeqCst), 1);
    }

    #[test]
    fn cancelled_requests_never_touch_the_store() {
        let mut backend = FakeBackend::new();
        backend.read = SecureReadOutcome::Found { value: "token".into() };
        let mut request = SecureReadRequest::silent("service", SecureAccount::Any, "cursor");
        request.allow_interaction = true;
        request.request_id = Some(9_000_001);
        cancel_request(9_000_001);
        assert_eq!(read_request(&backend, &request, false), SecureReadOutcome::Cancelled);
        assert_eq!(backend.reads.load(std::sync::atomic::Ordering::SeqCst), 0);
    }

    #[test]
    fn writes_deletes_and_exists_pass_through() {
        let mut backend = FakeBackend::new();
        let write = SecureWriteRequest {
            service: "service".into(),
            account: SecureAccount::Any,
            provider: "cursor".into(),
            value: "value".into(),
        };
        assert_eq!(write_request(&backend, &write), SecureWriteOutcome::Written);
        backend.write = SecureWriteOutcome::Failed { message: "store locked".into() };
        assert_eq!(
            write_request(&backend, &write),
            SecureWriteOutcome::Failed { message: "store locked".into() }
        );

        let delete = SecureDeleteRequest {
            service: "service".into(),
            account: SecureAccount::Any,
            provider: "cursor".into(),
        };
        assert_eq!(delete_request(&backend, &delete), SecureDeleteOutcome::Deleted);
        backend.delete = SecureDeleteOutcome::NotFound;
        assert_eq!(delete_request(&backend, &delete), SecureDeleteOutcome::NotFound);
        backend.exists = Some(true);
        assert_eq!(backend.exists("service"), Some(true));
    }

    #[test]
    fn google_logins_stay_blocked() {
        let mut read = SecureReadRequest::silent("service", SecureAccount::Any, "antigravity");
        read.allow_interaction = true;
        assert_eq!(EngineHost.secure_read(&read), SecureReadOutcome::Denied);
        let write = SecureWriteRequest {
            service: "service".into(),
            account: SecureAccount::Any,
            provider: "antigravity".into(),
            value: "value".into(),
        };
        assert!(matches!(EngineHost.secure_write(&write), SecureWriteOutcome::Failed { .. }));
    }

    #[test]
    fn process_values_win_over_saved_folders() {
        let saved = || Some("saved".to_string());
        assert_eq!(env_value(Some("process".into()), saved).as_deref(), Some("process"));
        assert_eq!(env_value(Some("  ".into()), saved).as_deref(), Some("saved"));
        assert_eq!(env_value(None, saved).as_deref(), Some("saved"));
        assert_eq!(env_value(None, || None), None);
    }

    #[test]
    fn log_level_follows_the_app_setting() {
        for (filter, level) in [
            (LevelFilter::Off, LogLevel::Error),
            (LevelFilter::Error, LogLevel::Error),
            (LevelFilter::Warn, LogLevel::Warn),
            (LevelFilter::Info, LogLevel::Info),
            (LevelFilter::Debug, LogLevel::Debug),
            (LevelFilter::Trace, LogLevel::Debug),
        ] {
            assert_eq!(engine_level(filter), level, "{filter}");
        }
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn credential_manager_round_trip() {
        let service = format!("QuotaBar Engine Test {}", std::process::id());
        for account in [SecureAccount::Named("Jane Doe".into()), SecureAccount::CurrentUser] {
            let read = SecureReadRequest::silent(&service, account.clone(), "test");
            let write = SecureWriteRequest {
                service: service.clone(),
                account: account.clone(),
                provider: "test".into(),
                value: "fixture-value".into(),
            };
            let delete = SecureDeleteRequest { service: service.clone(), account, provider: "test".into() };
            assert_eq!(EngineHost.secure_read(&read), SecureReadOutcome::NotFound);
            assert_eq!(EngineHost.secure_write(&write), SecureWriteOutcome::Written);
            let found = EngineHost.secure_read(&read);
            assert_eq!(EngineHost.secure_delete(&delete), SecureDeleteOutcome::Deleted);
            assert_eq!(found, SecureReadOutcome::Found { value: "fixture-value".into() });
            assert_eq!(EngineHost.secure_read(&read), SecureReadOutcome::NotFound);
            assert_eq!(EngineHost.secure_delete(&delete), SecureDeleteOutcome::NotFound);
        }
    }
}
