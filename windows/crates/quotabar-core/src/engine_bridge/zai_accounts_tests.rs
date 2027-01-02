//! Windows Z.ai account binding and machine-history exclusion.

use super::*;
use crate::provider_accounts::ProviderCredential;
use quotabar_engine::Engine;
use quotabar_engine::context::{RefreshContext, Scope};
use quotabar_engine::http::{Response, mock::FnClient};
use quotabar_engine::providers::zai::{
    QUOTA_URL, SUBSCRIPTION_URL, ZAIProvider, auth, zcode::ZCodeUsageScanner,
};
use serde_json::json;
use std::sync::{Arc, Mutex};

fn account(instance: &str, key: Option<&str>) -> ProviderAccountContext {
    ProviderAccountContext {
        instance_id: instance.into(),
        base_provider_id: "zai".into(),
        label: "Work".into(),
        credential: key.map(|key| ProviderCredential {
            access_token: Some(key.into()),
            ..Default::default()
        }),
        codex_home: None,
        store_path: None,
    }
}

#[test]
fn saved_zai_keys_are_exclusive_and_only_the_base_card_can_use_machine_history() {
    for instance in ["zai", "zai:work"] {
        let mut account = account(instance, Some(" saved-fixture-key "));
        for _ in 0..2 {
            let binding = credentials("zai", instance, Some(&account))
                .unwrap()
                .unwrap();
            assert!(!format!("{binding:?}").contains("fixture-key"));
            let AccountCredentials::ZaiApiKey {
                key,
                include_machine_history,
            } = binding
            else {
                panic!("wrong family")
            };
            assert_eq!(key, "saved-fixture-key");
            assert_eq!(include_machine_history, instance == "zai");
            account.label = "Renamed".into();
            account.credential = Some(ProviderCredential {
                session_key: Some(" saved-fixture-key ".into()),
                ..Default::default()
            });
        }
    }
    assert!(credentials("zai", "zai", None).unwrap().is_none());
    for value in [None, Some(""), Some("   ")] {
        assert!(
            credentials("zai", "zai", Some(&account("zai", value)))
                .unwrap()
                .is_none()
        );
        assert_eq!(
            credentials("zai", "zai:work", Some(&account("zai:work", value))).unwrap_err(),
            auth::MISSING_ACCOUNT_KEY_ERROR
        );
    }
    assert_eq!(
        credentials("zai", "zai:removed", None).unwrap_err(),
        auth::MISSING_ACCOUNT_KEY_ERROR
    );
    assert_eq!(
        credentials(
            "zai",
            "zai:other",
            Some(&account("zai:work", Some("secret")))
        )
        .unwrap_err(),
        ACCOUNT_SETUP_CHANGED_ERROR
    );
    let mut wrong = account("zai:work", Some("secret"));
    wrong.base_provider_id = "openrouter".into();
    assert_eq!(
        credentials("zai", "zai:work", Some(&wrong)).unwrap_err(),
        ACCOUNT_SETUP_CHANGED_ERROR
    );
    assert_eq!(
        crate::engine_bridge::PROVIDERS,
        ["hermes", "openrouter", "copilot", "zai"]
    );
    assert!(crate::engine_bridge::selects("zai,hermes", "zai"));
    assert!(!crate::engine_bridge::selects("hermes,openrouter", "zai"));
    assert!(!crate::engine_bridge::serves_setting(None, "zai"));
}

#[test]
fn blank_access_tokens_preserve_zai_session_aliases_and_history_policy() {
    for instance in ["zai", "zai:work"] {
        let mut account = account(instance, Some("   "));
        account.credential.as_mut().unwrap().session_key = Some(" alias-fixture-key ".into());
        let Some(AccountCredentials::ZaiApiKey {
            key,
            include_machine_history,
        }) = credentials("zai", instance, Some(&account)).unwrap()
        else {
            panic!("missing Z.ai alias binding")
        };
        assert_eq!(key, "alias-fixture-key");
        assert_eq!(include_machine_history, instance == "zai");
    }
}

#[test]
fn two_zai_accounts_keep_keys_plans_and_card_identity_separate_in_one_engine() {
    let dir = tempfile::tempdir().unwrap();
    let local = dir.path().join("zai.json");
    let raw = r#"{"apiKey":"machine-fixture-key"}"#;
    std::fs::write(&local, raw).unwrap();
    let db = dir.path().join("history.sqlite");
    quotabar_engine::sqlite::execute(&db, "CREATE TABLE model_usage (input_tokens INTEGER, output_tokens INTEGER, provider_id TEXT, started_at INTEGER); INSERT INTO model_usage VALUES (1000, 200, 'account:zai-start-plan', 1794160000000);").unwrap();
    let seen = Arc::new(Mutex::new(Vec::new()));
    let captured = seen.clone();
    let http = Arc::new(FnClient::new(move |request| {
        let authorization = &request
            .headers
            .iter()
            .find(|(name, _)| name == "Authorization")
            .unwrap()
            .1;
        captured.lock().unwrap().push(authorization.clone());
        let (plan, percentage) = match authorization.as_str() {
            "Bearer first-fixture-key" => ("First Plan", 10),
            "Bearer second-fixture-key" => ("Second Plan", 20),
            _ => panic!("used another account"),
        };
        let body = match request.url.as_str() {
            QUOTA_URL => {
                json!({"data":{"limits":[{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":percentage}]}})
            }
            SUBSCRIPTION_URL => json!({"data":[{"productName":plan}]}),
            _ => panic!("unexpected endpoint"),
        };
        Ok(Response {
            status: 200,
            headers: vec![],
            body: serde_json::to_vec(&body).unwrap(),
        })
    }));
    let scanner = ZCodeUsageScanner::new(db, dir.path().join("leveldb"))
        .with_cache_dir(dir.path().join("cache"));
    let engine = Engine::new(vec![Arc::new(ZAIProvider::new(
        auth::spec_with_paths(vec![local.clone()]),
        http,
        scanner,
    ))]);
    for (index, (instance, key, plan)) in [
        ("zai", "first-fixture-key", "First Plan"),
        ("zai:work", "second-fixture-key", "Second Plan"),
    ]
    .into_iter()
    .enumerate()
    {
        let account = account(instance, Some(key));
        let mut context = RefreshContext::new(if instance == "zai" {
            Scope::MenuBar
        } else {
            Scope::Full
        });
        context.now = 1_794_160_000.0;
        context.account_credentials = credentials("zai", instance, Some(&account)).unwrap();
        assert!(context.config.is_none());
        assert!(!format!("{context:?}").contains("fixture-key"));
        let snapshot = engine
            .refresh("zai", context, Some(900 + index as u64))
            .unwrap();
        assert!(!snapshot.is_error());
        assert_eq!(snapshot.plan.as_deref(), Some(plan));
        assert!(snapshot.usage_history.is_none());
        assert!(snapshot.history_warning.is_none());
        let output = crate::engine_bridge::plugin_output(snapshot, instance, "Z.ai (Work)", "icon");
        assert_eq!(output.provider_id, instance);
        assert_eq!(output.display_name, "Z.ai (Work)");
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
    assert_eq!(std::fs::read_to_string(local).unwrap(), raw);
    assert!(!dir.path().join("cache").exists());
}
