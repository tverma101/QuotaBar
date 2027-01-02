//! Windows Copilot account binding and saved-token isolation.

use super::*;
use crate::provider_accounts::ProviderCredential;
use quotabar_engine::Engine;
use quotabar_engine::context::{RefreshContext, Scope};
use quotabar_engine::http::{Response, mock::FnClient};
use quotabar_engine::providers::copilot::CopilotProvider;
use quotabar_engine::providers::copilot::auth::{CopilotAuthStore, SAVED_TOKEN_MISSING_MSG};
use quotabar_engine::providers::copilot::org::FileOrgStateStore;
use std::sync::{Arc, Mutex};

fn account(instance: &str, token: Option<&str>) -> ProviderAccountContext {
    ProviderAccountContext {
        instance_id: instance.into(),
        base_provider_id: "copilot".into(),
        label: "Work".into(),
        credential: token.map(|token| ProviderCredential {
            access_token: Some(token.into()),
            ..Default::default()
        }),
        codex_home: None,
        store_path: None,
    }
}

fn token(binding: Option<AccountCredentials>) -> Option<String> {
    binding.map(|binding| match binding {
        AccountCredentials::CopilotToken(value) => value,
        _ => panic!("wrong provider binding"),
    })
}

#[test]
fn saved_tokens_bind_base_and_extra_without_local_discovery() {
    for instance in ["copilot", "copilot:work"] {
        let mut account = account(instance, Some(" saved-fixture-token "));
        for _ in 0..2 {
            let binding = credentials("copilot", instance, Some(&account)).unwrap();
            assert!(!format!("{binding:?}").contains("fixture-token"));
            assert_eq!(token(binding).as_deref(), Some("saved-fixture-token"));
            account.label = "Renamed".into();
            account.credential = Some(ProviderCredential {
                session_key: Some(" saved-fixture-token ".into()),
                ..Default::default()
            });
        }
    }
    assert!(credentials("copilot", "copilot", None).unwrap().is_none());
    for value in [None, Some(""), Some("   ")] {
        assert!(
            credentials("copilot", "copilot", Some(&account("copilot", value)))
                .unwrap()
                .is_none()
        );
        assert_eq!(
            credentials(
                "copilot",
                "copilot:work",
                Some(&account("copilot:work", value))
            )
            .unwrap_err(),
            SAVED_TOKEN_MISSING_MSG
        );
    }
    assert_eq!(
        credentials("copilot", "copilot:removed", None).unwrap_err(),
        SAVED_TOKEN_MISSING_MSG
    );
    assert_eq!(
        credentials(
            "copilot",
            "copilot:other",
            Some(&account("copilot:work", Some("secret")))
        )
        .unwrap_err(),
        ACCOUNT_SETUP_CHANGED_ERROR
    );
    let mut wrong = account("copilot:work", Some("secret"));
    wrong.base_provider_id = "openrouter".into();
    assert_eq!(
        credentials("copilot", "copilot:work", Some(&wrong)).unwrap_err(),
        ACCOUNT_SETUP_CHANGED_ERROR
    );
    assert_eq!(
        crate::engine_bridge::PROVIDERS,
        ["hermes", "openrouter", "copilot", "zai"]
    );
    assert!(crate::engine_bridge::selects("copilot", "copilot"));
    assert!(!crate::engine_bridge::selects(
        "hermes,openrouter",
        "copilot"
    ));
    assert!(!crate::engine_bridge::selects("", "copilot"));
    assert!(!crate::engine_bridge::serves_setting(None, "copilot"));
}

#[test]
fn blank_access_tokens_use_the_session_key_alias() {
    for instance in ["copilot", "copilot:work"] {
        let mut account = account(instance, Some("   "));
        account.credential.as_mut().unwrap().session_key = Some(" alias-fixture-token ".into());
        assert_eq!(
            token(credentials("copilot", instance, Some(&account)).unwrap()).as_deref(),
            Some("alias-fixture-token")
        );
    }
}

#[test]
fn two_copilot_accounts_keep_tokens_and_cards_separate_in_one_engine() {
    let dir = tempfile::tempdir().unwrap();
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
        let remaining = match authorization.as_str() {
            "token first-fixture-token" => 120,
            "token second-fixture-token" => 240,
            _ => panic!("request used a different account"),
        };
        let body = serde_json::json!({
            "copilot_plan": "pro",
            "quota_snapshots": {
                "premium_interactions": {
                    "entitlement": 300,
                    "remaining": remaining,
                    "percent_remaining": remaining as f64 / 300.0 * 100.0
                }
            }
        });
        Ok(Response {
            status: 200,
            headers: vec![],
            body: serde_json::to_vec(&body).unwrap(),
        })
    }));
    let store = CopilotAuthStore {
        editor_paths: Vec::new(),
        gh_hosts_paths: Vec::new(),
        require_gh_account: false,
        windows_discovery: true,
        state_path: None,
    };
    let engine = Engine::new(vec![Arc::new(CopilotProvider::new(
        store,
        http,
        Arc::new(FileOrgStateStore::at(dir.path().join("org_state.json"))),
    ))]);
    for (index, instance) in ["copilot", "copilot:work"].into_iter().enumerate() {
        let account = account(
            instance,
            Some(if index == 0 {
                "first-fixture-token"
            } else {
                "second-fixture-token"
            }),
        );
        let mut context = RefreshContext::new(Scope::Full);
        context.account_credentials = credentials("copilot", instance, Some(&account)).unwrap();
        assert!(context.config.is_none());
        assert!(!format!("{context:?}").contains("fixture-token"));
        let snapshot = engine
            .refresh("copilot", context, Some(800 + index as u64))
            .unwrap();
        assert!(!snapshot.is_error());
        assert_eq!(snapshot.plan.as_deref(), Some("Pro"));
        let output =
            crate::engine_bridge::plugin_output(snapshot, instance, "Copilot (Work)", "icon");
        assert_eq!(output.provider_id, instance);
        assert_eq!(output.display_name, "Copilot (Work)");
        assert!(
            !serde_json::to_string(&output)
                .unwrap()
                .contains("fixture-token")
        );
    }
    assert_eq!(
        *seen.lock().unwrap(),
        [
            "token first-fixture-token".to_string(),
            "token second-fixture-token".to_string()
        ]
    );
    assert!(
        !String::from_utf8_lossy(
            &std::fs::read(dir.path().join("org_state.json")).unwrap_or_default()
        )
        .contains("fixture-token")
    );
}
