//! Bind the selected Windows account without putting credentials in JSON or process environment.

use crate::provider_accounts::ProviderAccountContext;
use quotabar_engine::context::AccountCredentials;
use quotabar_engine::providers::openrouter::auth::MISSING_ACCOUNT_KEY_ERROR;

pub(super) fn credentials(
    provider_id: &str,
    instance_id: &str,
    account: Option<&ProviderAccountContext>,
) -> Result<Option<AccountCredentials>, &'static str> {
    if let Some(account) = account
        && (account.base_provider_id != provider_id || account.instance_id != instance_id)
    {
        return Err("Account setup changed. Select the account and refresh again.");
    }
    match provider_id {
        "hermes" if instance_id == provider_id => Ok(None),
        "hermes" => Err(
            "Extra Hermes accounts need a separate Hermes login. QuotaBar reads only this PC's local Hermes history.",
        ),
        "openrouter" => {
            let key = account
                .and_then(|account| account.credential.as_ref())
                .and_then(|credential| {
                    credential
                        .access_token
                        .as_deref()
                        .filter(|value| !value.is_empty())
                        .or(credential.session_key.as_deref())
                })
                .map(str::trim)
                .filter(|value| !value.is_empty());
            match key {
                Some(key) => Ok(Some(AccountCredentials::OpenRouterApiKey(key.to_string()))),
                None if instance_id == provider_id => Ok(None),
                None => Err(MISSING_ACCOUNT_KEY_ERROR),
            }
        }
        _ => Err("Account setup isn't available in the shared engine for this provider yet."),
    }
}

#[cfg(test)]
#[path = "accounts_tests.rs"]
mod tests;
