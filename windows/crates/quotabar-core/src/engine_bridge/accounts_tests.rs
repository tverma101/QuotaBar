use super::*;
use crate::provider_accounts::ProviderCredential;
use quotabar_engine::Engine;
use quotabar_engine::context::{RefreshContext, Scope};
use quotabar_engine::http::{Response, mock::FnClient};
use quotabar_engine::providers::openrouter::{OpenRouterProvider, auth};
use std::sync::{Arc, Mutex};

fn account(instance: &str, key: Option<&str>) -> ProviderAccountContext {
    ProviderAccountContext {
        instance_id: instance.into(),
        base_provider_id: "openrouter".into(),
        label: "Work".into(),
        credential: key.map(|key| ProviderCredential {
            access_token: Some(key.into()),
            ..Default::default()
        }),
        codex_home: None,
        store_path: None,
    }
}

fn key(binding: Option<AccountCredentials>) -> Option<String> {
    binding.map(|binding| match binding {
        AccountCredentials::OpenRouterApiKey(value) => value,
        _ => panic!("wrong provider binding"),
    })
}

#[test]
fn saved_keys_bind_base_and_extra_without_generic_configuration() {
    for instance in ["openrouter", "openrouter:work"] {
        let mut account = account(instance, Some(" saved-fixture-key "));
        assert_eq!(
            key(credentials("openrouter", instance, Some(&account)).unwrap()).as_deref(),
            Some("saved-fixture-key")
        );
        account.label = "Renamed".into();
        assert_eq!(
            key(credentials("openrouter", instance, Some(&account)).unwrap()).as_deref(),
            Some("saved-fixture-key")
        );
        account.credential = Some(ProviderCredential {
            session_key: Some("session-fixture-key".into()),
            ..Default::default()
        });
        assert_eq!(
            key(credentials("openrouter", instance, Some(&account)).unwrap()).as_deref(),
            Some("session-fixture-key")
        );
    }
}

#[test]
fn blank_access_tokens_do_not_hide_a_usable_session_key() {
    for instance in ["openrouter", "openrouter:work"] {
        for access in [None, Some(""), Some("   ")] {
            let mut account = account(instance, None);
            account.credential = Some(ProviderCredential {
                access_token: access.map(str::to_owned),
                session_key: Some(" session-fixture-key ".into()),
                ..Default::default()
            });
            assert_eq!(
                key(credentials("openrouter", instance, Some(&account)).unwrap()).as_deref(),
                Some("session-fixture-key")
            );
        }
    }
}

#[test]
fn only_base_without_a_usable_saved_key_can_discover_local_credentials() {
    assert!(
        credentials("openrouter", "openrouter", None)
            .unwrap()
            .is_none()
    );
    for value in [None, Some(""), Some("   ")] {
        assert!(
            credentials(
                "openrouter",
                "openrouter",
                Some(&account("openrouter", value))
            )
            .unwrap()
            .is_none()
        );
        assert_eq!(
            credentials(
                "openrouter",
                "openrouter:work",
                Some(&account("openrouter:work", value))
            )
            .unwrap_err(),
            MISSING_ACCOUNT_KEY_ERROR
        );
    }
    assert_eq!(
        credentials("openrouter", "openrouter:removed", None).unwrap_err(),
        MISSING_ACCOUNT_KEY_ERROR
    );
}

#[test]
fn mismatched_account_context_is_rejected_before_refresh() {
    let mut account = account("openrouter:work", Some("key-must-not-leak"));
    assert!(credentials("openrouter", "openrouter:other", Some(&account)).is_err());
    account.base_provider_id = "zai".into();
    assert!(credentials("openrouter", "openrouter:work", Some(&account)).is_err());
    assert!(credentials("cursor", "cursor", None).is_err());
}

#[test]
fn hermes_still_rejects_extras_and_openrouter_requires_explicit_opt_in() {
    assert!(credentials("hermes", "hermes", None).unwrap().is_none());
    assert!(credentials("hermes", "hermes:work", None).is_err());
    assert_eq!(
        crate::engine_bridge::PROVIDERS,
        ["hermes", "openrouter", "copilot", "zai"]
    );
    assert!(crate::engine_bridge::selects(
        "openrouter,hermes",
        "openrouter"
    ));
    assert!(!crate::engine_bridge::selects("hermes", "openrouter"));
    assert!(!crate::engine_bridge::selects("", "openrouter"));
}

#[test]
fn two_accounts_refresh_in_one_engine_without_borrowing_the_local_key() {
    let dir = tempfile::tempdir().unwrap();
    let local = dir.path().join("openrouter.json");
    let local_text = r#"{"apiKey":"local-fixture-key"}"#;
    std::fs::write(&local, local_text).unwrap();
    let seen = Arc::new(Mutex::new(Vec::new()));
    let captured = seen.clone();
    let http = Arc::new(FnClient::new(move |request| {
        let authorization = request
            .headers
            .iter()
            .find(|(name, _)| name == "Authorization")
            .unwrap()
            .1
            .clone();
        captured.lock().unwrap().push(authorization.clone());
        let usage = match authorization.as_str() {
            "Bearer first-fixture-key" => 1,
            "Bearer second-fixture-key" => 2,
            _ => panic!("request used a different account"),
        };
        Ok(Response {
            status: 200,
            headers: vec![],
            body: serde_json::to_vec(&serde_json::json!({"data":{"total_credits":10,"total_usage":usage,"usage_daily":usage}})).unwrap(),
        })
    }));
    let engine = Engine::new(vec![Arc::new(OpenRouterProvider::new(
        auth::spec_with_paths(vec![local.clone()]),
        http,
    ))]);
    for (index, instance) in ["openrouter", "openrouter:work"].into_iter().enumerate() {
        let account = account(
            instance,
            Some(if index == 0 {
                "first-fixture-key"
            } else {
                "second-fixture-key"
            }),
        );
        let mut context = RefreshContext::new(Scope::Full);
        context.account_credentials = credentials("openrouter", instance, Some(&account)).unwrap();
        assert!(context.config.is_none());
        let debug = format!("{context:?}");
        assert!(!debug.contains("fixture-key"));
        let snapshot = engine
            .refresh("openrouter", context, Some(700 + index as u64))
            .unwrap();
        assert!(!snapshot.is_error());
        let output = crate::engine_bridge::plugin_output(
            snapshot,
            instance,
            &format!("OpenRouter ({})", account.label),
            "icon",
        );
        assert_eq!(output.provider_id, instance);
        assert_eq!(output.display_name, "OpenRouter (Work)");
        assert!(
            !serde_json::to_string(&output)
                .unwrap()
                .contains("fixture-key")
        );
    }
    assert_eq!(
        *seen.lock().unwrap(),
        [
            "Bearer first-fixture-key",
            "Bearer first-fixture-key",
            "Bearer second-fixture-key",
            "Bearer second-fixture-key"
        ]
    );
    assert_eq!(std::fs::read_to_string(local).unwrap(), local_text);
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
}
