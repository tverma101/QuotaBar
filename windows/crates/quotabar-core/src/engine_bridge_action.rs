//! Legacy Codex reset-credit actions routed through the shared engine.

use super::{config_for_account, engine_provider_id};
use crate::plugin_engine::manifest::LoadedPlugin;
use crate::provider_accounts::ProviderAccountContext;
use quotabar_engine::Engine;
use serde_json::{Value, json};

/// Run one legacy Codex reset-credit action through the shared engine.
pub(crate) fn run_action(
    plugin: &LoadedPlugin,
    plugin_id: &str,
    action: &str,
    args_json: &str,
    account: Option<&ProviderAccountContext>,
    can_redeem: impl Fn() -> bool + 'static,
) -> Result<String, String> {
    if !matches!(
        action,
        "listAutomaticResets" | "claimResetCredit" | "claimAutomaticReset"
    ) {
        return Err(format!("{action} isn't available in the shared engine."));
    }
    let base_provider_id = account
        .map(|account| account.base_provider_id.trim())
        .filter(|base| !base.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| engine_provider_id(plugin_id).to_string());
    if base_provider_id != "codex" {
        return Err("reset credit claim is only supported for Codex".to_string());
    }
    let args: Value = serde_json::from_str(args_json)
        .map_err(|error| format!("invalid action args json: {error}"))?;
    if !args.is_object() {
        return Err("invalid action args json".to_string());
    }
    let owned_account;
    let account = match account {
        Some(account) => account,
        None => {
            owned_account = ProviderAccountContext {
                instance_id: plugin_id.to_string(),
                base_provider_id: "codex".to_string(),
                label: plugin.manifest.name.clone(),
                credential: None,
                codex_home: None,
                store_path: None,
            };
            &owned_account
        }
    };
    let display_name = if account.label.trim().is_empty() {
        plugin.manifest.name.clone()
    } else {
        format!("{} ({})", plugin.manifest.name, account.label.trim())
    };
    let mut config = config_for_account(account, &display_name);
    let owner = args
        .get("accountId")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_string);
    if let Some(owner) = &owner {
        config["expectedIdentityKey"] = json!(owner);
        config["initialAccountIdentityKey"] = json!(owner);
    }
    match action {
        "listAutomaticResets" => {
            let reply = call_engine(json!({
                "method": "codexResetCredits",
                "params": {
                    "providerId": plugin_id,
                    "config": config,
                    "isManual": false,
                }
            }))?;
            let Some(reply) = reply.as_object() else {
                return Err("Codex reset credit lookup failed".to_string());
            };
            if reply.get("authRejected").and_then(Value::as_bool) == Some(true)
                || reply.get("credentialAccessFailed").and_then(Value::as_bool) == Some(true)
            {
                return Err("Codex reset credit lookup failed".to_string());
            }
            let Some(credits) = reply.get("credits").and_then(Value::as_array) else {
                return Err("Codex reset credit lookup failed".to_string());
            };
            let items: Vec<Value> = credits
                .iter()
                .filter_map(|credit| {
                    let id = credit.get("id").and_then(Value::as_str)?.trim();
                    if id.is_empty() {
                        return None;
                    }
                    let expires_at = credit.get("expiresAt").and_then(Value::as_f64)?;
                    if !expires_at.is_finite() {
                        return None;
                    }
                    Some(json!({
                        "id": id,
                        "expiryMs": (expires_at * 1000.0).round() as i64,
                    }))
                })
                .collect();
            serde_json::to_string(&items).map_err(|error| error.to_string())
        }
        "claimResetCredit" | "claimAutomaticReset" => {
            let automatic = action == "claimAutomaticReset";
            let (expiry, redeem_request_id, credit_id, owner_identity, is_retry) = if automatic {
                let credit_id = args
                    .get("id")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|value| !value.is_empty())
                    .map(str::to_string)
                    .ok_or_else(|| "missing reset credit id".to_string())?;
                let expiry_ms = args
                    .get("expiryMs")
                    .and_then(Value::as_f64)
                    .filter(|value| value.is_finite())
                    .ok_or_else(|| "missing reset expiry".to_string())?;
                let request_id = args
                    .get("requestId")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|value| !value.is_empty())
                    .map(str::to_string)
                    .ok_or_else(|| "missing redeem request id".to_string())?;
                let retry = args.get("retry").and_then(Value::as_bool).unwrap_or(false);
                let owner = owner
                    .clone()
                    .ok_or_else(|| "missing verified account identity".to_string())?;
                (
                    expiry_ms / 1000.0,
                    request_id,
                    Some(credit_id),
                    Some(owner),
                    retry,
                )
            } else {
                let expires_at = args
                    .get("expiresAtIso")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|value| !value.is_empty())
                    .ok_or_else(|| "missing reset expiry".to_string())?;
                let expiry = chrono::DateTime::parse_from_rfc3339(expires_at)
                    .map(|time| time.timestamp_millis() as f64 / 1000.0)
                    .map_err(|_| "invalid reset expiry".to_string())?;
                let request_id = args
                    .get("redeemRequestId")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|value| !value.is_empty())
                    .map(str::to_string)
                    .ok_or_else(|| "missing redeem request id".to_string())?;
                (expiry, request_id, None, owner.clone(), false)
            };
            if automatic && !can_redeem() {
                return Ok("cancelled".to_string());
            }
            let reply = call_engine(json!({
                "method": "codexResetClaim",
                "params": {
                    "providerId": plugin_id,
                    "config": config,
                    "expiry": expiry,
                    "redeemRequestId": redeem_request_id,
                    "creditId": credit_id,
                    "ownerIdentity": owner_identity,
                    "isRetry": is_retry,
                    "automatic": automatic,
                    "isManual": !automatic,
                }
            }))?;
            let outcome = reply
                .get("outcome")
                .and_then(Value::as_str)
                .unwrap_or("failed");
            let mapped = match outcome {
                "success" => "success",
                "nothingToReset" => "nothing_to_reset",
                "noCredit" => "no_credit",
                "cancelled" if automatic => "cancelled",
                _ => "failed",
            };
            Ok(mapped.to_string())
        }
        _ => unreachable!(),
    }
}

fn call_engine(request: Value) -> Result<Value, String> {
    let raw = Engine::global().call(&request.to_string());
    let reply: Value = serde_json::from_str(&raw)
        .map_err(|error| format!("invalid engine reply: {error}"))?;
    if let Some(error) = reply.get("error").and_then(Value::as_str) {
        return Err(error.to_string());
    }
    Ok(reply.get("ok").cloned().unwrap_or(Value::Null))
}
