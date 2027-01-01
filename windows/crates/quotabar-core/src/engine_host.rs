//! What the shared engine asks of this app: one log, environment values, and saved credentials.

use crate::google_terms;
use crate::log_redaction::redact_absolute_paths;
use crate::plugin_engine::host_api::{
    current_platform_keychain_account, delete_platform_keyring_password,
    read_platform_keyring_password, write_platform_keyring_password, KeyringError,
};
use log::LevelFilter;
use quotabar_engine::host::{
    Host, LogLevel, SecureAccount, SecureDeleteOutcome, SecureDeleteRequest, SecureReadOutcome,
    SecureReadRequest, SecureWriteOutcome, SecureWriteRequest,
};

pub struct EngineHost;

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

    /// Windows Credential Manager never prompts. Other stores can, so a background read stops first.
    fn secure_read(&self, request: &SecureReadRequest) -> SecureReadOutcome {
        if google_blocked(&request.provider) {
            return SecureReadOutcome::Denied;
        }
        if !cfg!(windows) && !request.allow_interaction {
            return SecureReadOutcome::InteractionRequired;
        }
        let account = account_name(&request.account);
        read_outcome(read_platform_keyring_password(
            &request.service,
            account.as_deref(),
        ))
    }

    fn secure_write(&self, request: &SecureWriteRequest) -> SecureWriteOutcome {
        if google_blocked(&request.provider) {
            return SecureWriteOutcome::Failed {
                message: google_terms::BLOCKED_MESSAGE.into(),
            };
        }
        let account = account_name(&request.account);
        match write_platform_keyring_password(&request.service, account.as_deref(), &request.value)
        {
            Ok(()) => SecureWriteOutcome::Written,
            Err(message) => SecureWriteOutcome::Failed { message },
        }
    }

    fn secure_delete(&self, request: &SecureDeleteRequest) -> SecureDeleteOutcome {
        if google_blocked(&request.provider) {
            return SecureDeleteOutcome::Failed {
                message: google_terms::BLOCKED_MESSAGE.into(),
            };
        }
        let account = account_name(&request.account);
        delete_outcome(delete_platform_keyring_password(
            &request.service,
            account.as_deref(),
        ))
    }

    fn env_var(&self, name: &str) -> Option<String> {
        env_value(std::env::var(name).ok(), || {
            #[cfg(windows)]
            return quotabar_engine::windows_environment::persisted_path(name);
            #[cfg(not(windows))]
            None
        })
    }

    #[cfg(windows)]
    fn roaming_app_data(&self) -> Option<std::path::PathBuf> {
        dirs::data_dir()
    }

    #[cfg(windows)]
    fn local_app_data(&self) -> Option<std::path::PathBuf> {
        dirs::data_local_dir()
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
fn env_value(
    process: Option<String>,
    persisted: impl FnOnce() -> Option<String>,
) -> Option<String> {
    process
        .filter(|value| !value.trim().is_empty())
        .or_else(persisted)
}

/// The plugin host refuses the same logins, so moving a provider here cannot open them.
fn google_blocked(provider: &str) -> bool {
    let blocked = google_terms::blocks(google_terms::is_antigravity_plugin(provider));
    if blocked {
        log::warn!(
            "[auth:{provider}] refused saved login: {}",
            google_terms::BLOCKED_MESSAGE
        );
    }
    blocked
}

fn account_name(account: &SecureAccount) -> Option<String> {
    match account {
        SecureAccount::Any => None,
        SecureAccount::CurrentUser => Some(current_platform_keychain_account()),
        SecureAccount::Named(name) => Some(name.clone()),
    }
}

fn read_outcome(result: Result<String, KeyringError>) -> SecureReadOutcome {
    match result {
        Ok(value) => SecureReadOutcome::Found { value },
        Err(error) if error.missing => SecureReadOutcome::NotFound,
        Err(error) => SecureReadOutcome::Failed {
            message: error.message,
        },
    }
}

fn delete_outcome(result: Result<(), KeyringError>) -> SecureDeleteOutcome {
    match result {
        Ok(()) => SecureDeleteOutcome::Deleted,
        Err(error) if error.missing => SecureDeleteOutcome::NotFound,
        Err(error) => SecureDeleteOutcome::Failed {
            message: error.message,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn failure(missing: bool) -> KeyringError {
        KeyringError {
            missing,
            message: "store locked".into(),
        }
    }

    #[test]
    fn a_missing_login_is_not_reported_as_a_failed_store() {
        assert_eq!(
            read_outcome(Ok("value".into())),
            SecureReadOutcome::Found {
                value: "value".into()
            }
        );
        assert_eq!(
            read_outcome(Err(failure(true))),
            SecureReadOutcome::NotFound
        );
        assert_eq!(
            read_outcome(Err(failure(false))),
            SecureReadOutcome::Failed {
                message: "store locked".into()
            }
        );
        assert_eq!(delete_outcome(Ok(())), SecureDeleteOutcome::Deleted);
        assert_eq!(
            delete_outcome(Err(failure(true))),
            SecureDeleteOutcome::NotFound
        );
        assert_eq!(
            delete_outcome(Err(failure(false))),
            SecureDeleteOutcome::Failed {
                message: "store locked".into()
            }
        );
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
        assert!(matches!(
            EngineHost.secure_write(&write),
            SecureWriteOutcome::Failed { .. }
        ));
    }

    #[test]
    fn process_values_win_over_saved_folders() {
        let saved = || Some("saved".to_string());
        assert_eq!(
            env_value(Some("process".into()), saved).as_deref(),
            Some("process")
        );
        assert_eq!(
            env_value(Some("  ".into()), saved).as_deref(),
            Some("saved")
        );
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

    #[cfg(windows)]
    #[test]
    fn engine_uses_the_same_known_folders_as_the_plugin_host() {
        assert_eq!(EngineHost.roaming_app_data(), dirs::data_dir());
        assert_eq!(EngineHost.local_app_data(), dirs::data_local_dir());
        assert!(EngineHost.roaming_app_data().unwrap().is_absolute());
    }

    #[cfg(windows)]
    #[test]
    fn credential_manager_round_trip() {
        let service = format!("QuotaBar Engine Test {}", std::process::id());
        for account in [
            SecureAccount::Named("Jane Doe".into()),
            SecureAccount::CurrentUser,
        ] {
            let read = SecureReadRequest::silent(&service, account.clone(), "test");
            let write = SecureWriteRequest {
                service: service.clone(),
                account: account.clone(),
                provider: "test".into(),
                value: "fixture-value".into(),
            };
            let delete = SecureDeleteRequest {
                service: service.clone(),
                account,
                provider: "test".into(),
            };
            assert_eq!(EngineHost.secure_read(&read), SecureReadOutcome::NotFound);
            assert_eq!(EngineHost.secure_write(&write), SecureWriteOutcome::Written);
            let found = EngineHost.secure_read(&read);
            assert_eq!(
                EngineHost.secure_delete(&delete),
                SecureDeleteOutcome::Deleted
            );
            assert_eq!(
                found,
                SecureReadOutcome::Found {
                    value: "fixture-value".into()
                }
            );
            assert_eq!(EngineHost.secure_read(&read), SecureReadOutcome::NotFound);
            assert_eq!(
                EngineHost.secure_delete(&delete),
                SecureDeleteOutcome::NotFound
            );
        }
    }
}
