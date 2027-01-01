//! Keep a probe bound to its selected saved account through publication and valid rotation.

use super::*;
use std::sync::Arc;

#[derive(Clone)]
pub struct AccountProbe {
    account: Option<ProviderAccountContext>,
    credential: Arc<Mutex<Option<ProviderCredential>>>,
    history_identity: Arc<Mutex<Option<PendingHistoryIdentity>>>,
}

struct PendingHistoryIdentity {
    app_data: PathBuf,
    instance_id: String,
    generation: u64,
    family: String,
    key: String,
}

impl std::fmt::Debug for AccountProbe {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("AccountProbe([REDACTED])")
    }
}

impl AccountProbe {
    pub fn new(account: Option<&ProviderAccountContext>) -> Self {
        Self {
            account: account.cloned(),
            credential: Arc::new(Mutex::new(
                account.and_then(|account| account.credential.clone()),
            )),
            history_identity: Arc::new(Mutex::new(None)),
        }
    }

    /// Hold the same cross-process lock as account saves until publication finishes.
    /// `None` rejects a stale account; an unreadable store is an error, never approval.
    /// The callback must not mutate the provider account store.
    pub fn with_current<T>(&self, publish: impl FnOnce() -> T) -> io::Result<Option<T>> {
        let Some(account) = self
            .account
            .as_ref()
            .filter(|account| account.store_path.is_some())
        else {
            return Ok(Some(publish()));
        };
        let path = account.store_path.as_ref().unwrap();
        let credential = self
            .credential
            .lock()
            .map_err(|_| io::Error::other("probe account unavailable"))?;
        let _lock = lock_store(path)?;
        let store = load_store_locked(path)?;
        if !matches_account(&store, account, credential.as_ref()) {
            return Ok(None);
        }
        Ok(Some(publish()))
    }

    pub(crate) fn defer_history_identity(
        &self,
        app_data: &Path,
        instance_id: &str,
        generation: u64,
        family: &str,
        key: String,
    ) {
        match self.history_identity.lock() {
            Ok(mut pending) => {
                *pending = Some(PendingHistoryIdentity {
                    app_data: app_data.to_path_buf(),
                    instance_id: instance_id.into(),
                    generation,
                    family: family.into(),
                    key,
                })
            }
            Err(_) => log::warn!("[probe:{instance_id}] history identity could not be staged"),
        }
    }

    /// Call only inside accepted publication, while the account lock is held.
    pub(crate) fn publish_history_identity(&self) {
        match self.history_identity.lock() {
            Ok(mut pending) => {
                if let Some(identity) = pending.take() {
                    finish_history_identity_probe(
                        &identity.app_data,
                        &identity.instance_id,
                        identity.generation,
                        &identity.family,
                        &identity.key,
                    );
                }
            }
            Err(_) => log::warn!("accepted history identity could not be published"),
        }
    }

    pub(crate) fn update_credential(
        &self,
        expected: &ProviderCredential,
        update: ProviderCredential,
    ) -> io::Result<Option<ProviderCredential>> {
        let Some(account) = self
            .account
            .as_ref()
            .filter(|account| account.store_path.is_some())
        else {
            return Ok(None);
        };
        let path = account.store_path.as_ref().unwrap();
        let mut credential = self
            .credential
            .lock()
            .map_err(|_| io::Error::other("probe account unavailable"))?;
        if credential.as_ref() != Some(expected) {
            return Ok(None);
        }
        let _mutation = STORE_MUTATION
            .lock()
            .map_err(|_| io::Error::other("provider account store unavailable"))?;
        let _lock = lock_store(path)?;
        let mut store = load_store_locked(path)?;
        if !matches_account(&store, account, credential.as_ref()) {
            return Ok(None);
        }
        let updated =
            update_credential_locked(path, &mut store, &account.instance_id, expected, update)?;
        if let Some(updated) = &updated {
            *credential = Some(updated.clone());
        }
        Ok(updated)
    }
}

fn matches_account(
    store: &ProviderAccountsStore,
    expected: &ProviderAccountContext,
    credential: Option<&ProviderCredential>,
) -> bool {
    let credential = credential.filter(|credential| !credential.is_empty());
    match store.accounts.get(&expected.instance_id) {
        Some(current) => {
            current.instance_id == expected.instance_id
                && current.base_provider_id == expected.base_provider_id
                && Some(&current.credential).filter(|credential| !credential.is_empty())
                    == credential
                && current.codex_home == expected.codex_home
        }
        None => {
            expected.instance_id == expected.base_provider_id
                && credential.is_none()
                && expected.codex_home.is_none()
        }
    }
}

#[cfg(test)]
#[path = "probe_tests.rs"]
mod tests;
