use super::*;
use crate::{
    limits_export::probe_error_message,
    provider_accounts::{self, ProviderAccount, ProviderCredential},
};
use serial_test::serial;
use std::{cell::Cell, path::Path};

struct TestKey;
impl TestKey {
    fn new() -> Self {
        crate::provider_accounts_crypto::set_test_master_key(Some([38; 32]));
        Self
    }
}
impl Drop for TestKey {
    fn drop(&mut self) {
        crate::provider_accounts_crypto::set_test_master_key(None);
    }
}

fn saved(dir: &Path, instance: &str) -> ProviderAccountContext {
    let account = ProviderAccount {
        instance_id: instance.into(),
        base_provider_id: "mock".into(),
        label: "Work".into(),
        credential: ProviderCredential {
            access_token: Some("saved-fixture-key".into()),
            ..Default::default()
        },
        codex_home: None,
    };
    provider_accounts::upsert_account(dir, account.clone()).unwrap();
    ProviderAccountContext {
        instance_id: instance.into(),
        base_provider_id: "mock".into(),
        label: "Work".into(),
        credential: Some(account.credential),
        codex_home: None,
        store_path: Some(provider_accounts::store_path(dir)),
    }
}

fn plugin(rotate: bool) -> LoadedPlugin {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../plugins/mock");
    let mut plugin = super::super::manifest::load_single_plugin(&path).unwrap();
    let rotation = if rotate {
        r#"ctx.host.credentials.update(JSON.stringify({accessToken:"rotated-fixture-key"}));"#
    } else {
        ""
    };
    plugin.entry_script = format!(
        r#"globalThis.__openusage_plugin = {{ probe(ctx) {{
        {rotation}
        ctx.host.usageDaily.ingest({{daily:[{{date:"2026-07-15",totalTokens:123}}]}});
        return {{plan:"Selected Plan",lines:[{{type:"text",label:"Quota",value:"42"}}]}};
    }} }};"#
    );
    plugin
}

fn data() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(
        dir.path().join("settings.json"),
        r#"{"persistUsageHistory":true,"usageHistoryRetentionDays":0}"#,
    )
    .unwrap();
    dir
}

fn collect(dir: &Path, account: ProviderAccountContext, rotate: bool) -> CollectedProbe {
    CollectedProbe::collect(
        &plugin(rotate),
        &dir.to_path_buf(),
        "test",
        Some(account),
        false,
        None,
    )
}

#[test]
#[serial]
fn deletion_clearing_replacement_wrong_family_and_unreadable_store_reject_all_publication() {
    let _key = TestKey::new();
    for instance in ["mock", "mock:work"] {
        for mutation in ["delete", "clear", "replace", "family", "unreadable"] {
            let dir = data();
            let account = saved(dir.path(), instance);
            let collected = collect(dir.path(), account, false);
            assert!(probe_error_message(&collected.output).is_none());
            assert!(!crate::usage_history::usage_history_db_path(dir.path()).exists());
            let mut account = provider_accounts::get_account(dir.path(), instance)
                .unwrap()
                .unwrap();
            match mutation {
                "delete" => provider_accounts::delete_account(dir.path(), instance).unwrap(),
                "unreadable" => {
                    std::fs::write(provider_accounts::store_path(dir.path()), "broken").unwrap()
                }
                _ => {
                    match mutation {
                        "clear" => account.credential = ProviderCredential::default(),
                        "replace" => {
                            account.credential.access_token = Some("replacement-fixture-key".into())
                        }
                        "family" => account.base_provider_id = "other".into(),
                        _ => unreachable!(),
                    }
                    provider_accounts::upsert_account(dir.path(), account).unwrap();
                }
            }
            let published = Cell::new(false);
            let rejected = collected.accept(|_, _| published.set(true)).unwrap_err();
            assert!(!published.get(), "stale account quota/history callback ran");
            assert!(
                probe_error_message(&rejected)
                    .unwrap()
                    .contains("Account setup")
            );
            assert!(rejected.plan.is_none());
            assert!(
                !rejected
                    .lines
                    .iter()
                    .any(|line| matches!(line, MetricLine::Text {label, ..} if label == "Quota"))
            );
            let encoded = serde_json::to_string(&rejected).unwrap();
            assert!(
                !encoded.contains("fixture-key") && !encoded.contains(dir.path().to_str().unwrap())
            );
            assert!(!crate::usage_history::usage_history_db_path(dir.path()).exists());
        }
    }
}

#[test]
#[serial]
fn unchanged_rename_and_valid_rotation_accept_quota_and_history() {
    let _key = TestKey::new();
    for behavior in ["unchanged", "rename", "rotate"] {
        let dir = data();
        let account = saved(dir.path(), "mock:work");
        let collected = collect(dir.path(), account, behavior == "rotate");
        assert!(probe_error_message(&collected.output).is_none());
        assert!(!crate::usage_history::usage_history_db_path(dir.path()).exists());
        let mut stored = provider_accounts::get_account(dir.path(), "mock:work")
            .unwrap()
            .unwrap();
        if behavior == "rename" {
            stored.label = "Renamed".into();
            provider_accounts::upsert_account(dir.path(), stored.clone()).unwrap();
        }
        if behavior == "rotate" {
            assert_eq!(
                stored.credential.access_token.as_deref(),
                Some("rotated-fixture-key")
            );
        }
        let count = collected
            .accept(|output, payloads| {
                assert_eq!(output.provider_id, "mock:work");
                assert_eq!(output.plan.as_deref(), Some("Selected Plan"));
                for payload in &payloads {
                    crate::usage_daily::ingest_json(dir.path(), &output.provider_id, payload)
                        .unwrap();
                }
                payloads.len()
            })
            .unwrap();
        assert_eq!(count, 1);
        let rows = crate::usage_daily::list_all(dir.path()).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].instance_id, "mock:work");
        assert_eq!(rows[0].total_tokens, Some(123));
    }
}

#[test]
#[serial]
fn replacements_after_legitimate_rotation_and_before_start_are_rejected() {
    let _key = TestKey::new();
    let dir = data();
    let original = saved(dir.path(), "mock:work");
    let collected = collect(dir.path(), original.clone(), true);
    let mut current = provider_accounts::get_account(dir.path(), "mock:work")
        .unwrap()
        .unwrap();
    current.credential.access_token = Some("replacement-fixture-key".into());
    provider_accounts::upsert_account(dir.path(), current).unwrap();
    assert!(
        collected
            .accept(|_, _| panic!("stale publication"))
            .is_err()
    );
    let rejected_before_start = collect(dir.path(), original, true);
    assert!(probe_error_message(&rejected_before_start.output).is_some());
    assert!(rejected_before_start.payloads.is_empty());
    assert_eq!(
        provider_accounts::get_account(dir.path(), "mock:work")
            .unwrap()
            .unwrap()
            .credential
            .access_token
            .as_deref(),
        Some("replacement-fixture-key")
    );
}

fn identity_collect(dir: &Path, key: &str, rotate: bool) -> CollectedProbe {
    let stored = provider_accounts::get_account(dir, "claude:work")
        .unwrap()
        .unwrap();
    let account = ProviderAccountContext {
        instance_id: stored.instance_id,
        base_provider_id: stored.base_provider_id,
        label: stored.label,
        credential: Some(stored.credential),
        codex_home: None,
        store_path: Some(provider_accounts::store_path(dir)),
    };
    let mut plugin = plugin(rotate);
    plugin.manifest.id = "claude".into();
    plugin.entry_script = plugin.entry_script.replace(
        "plan:",
        &format!(
            "verifiedHistoryIdentity:{},plan:",
            serde_json::to_string(key).unwrap()
        ),
    );
    CollectedProbe::collect(
        &plugin,
        &dir.to_path_buf(),
        "test",
        Some(account),
        false,
        None,
    )
}

fn save_identity_account(dir: &Path) {
    let context = saved(dir, "claude:work");
    let mut stored = provider_accounts::get_account(dir, &context.instance_id)
        .unwrap()
        .unwrap();
    stored.base_provider_id = "claude".into();
    provider_accounts::upsert_account(dir, stored).unwrap();
}

#[test]
#[serial]
fn verified_identity_is_published_only_with_accepted_success_including_rotation() {
    let _key = TestKey::new();
    let dir = data();
    save_identity_account(dir.path());
    let discarded = identity_collect(dir.path(), "discarded|org", false);
    assert!(probe_error_message(&discarded.output).is_none());
    assert!(
        provider_accounts::verified_history_identities(dir.path())
            .unwrap()
            .is_empty()
    );
    drop(discarded);
    assert!(
        provider_accounts::verified_history_identities(dir.path())
            .unwrap()
            .is_empty()
    );
    let accepted = identity_collect(dir.path(), "accepted|org", true);
    assert!(
        provider_accounts::verified_history_identities(dir.path())
            .unwrap()
            .is_empty()
    );
    accepted
        .accept(|output, _| {
            assert!(probe_error_message(&output).is_none());
            assert_eq!(
                provider_accounts::verified_history_identities(dir.path()).unwrap()["claude:work"],
                "accepted|org"
            );
        })
        .unwrap();
    let mut failed = identity_collect(dir.path(), "failed|org", false);
    failed.output.lines = vec![MetricLine::Badge {
        label: "Error".into(),
        text: "Synthetic failure".into(),
        color: None,
        subtitle: None,
    }];
    failed.accept(|_, _| ()).unwrap();
    assert!(
        provider_accounts::verified_history_identities(dir.path())
            .unwrap()
            .is_empty()
    );
    let rejected = identity_collect(dir.path(), "unreadable|org", false);
    std::fs::write(provider_accounts::store_path(dir.path()), "broken").unwrap();
    assert!(
        rejected
            .accept(|_, _| panic!("unreadable account publication"))
            .is_err()
    );
    assert!(
        provider_accounts::verified_history_identities(dir.path())
            .unwrap()
            .is_empty()
    );
}

#[test]
#[serial]
fn older_probes_neither_replace_nor_erase_a_newer_verified_identity() {
    let _key = TestKey::new();
    let dir = data();
    save_identity_account(dir.path());
    let older = identity_collect(dir.path(), "older|org", false);
    let newer = identity_collect(dir.path(), "newer|org", false);
    newer.accept(|_, _| ()).unwrap();
    older.accept(|_, _| ()).unwrap();
    assert_eq!(
        provider_accounts::verified_history_identities(dir.path()).unwrap()["claude:work"],
        "newer|org"
    );

    let stale = identity_collect(dir.path(), "stale|org", false);
    let mut stored = provider_accounts::get_account(dir.path(), "claude:work")
        .unwrap()
        .unwrap();
    stored.credential.access_token = Some("replacement-fixture-key".into());
    provider_accounts::upsert_account(dir.path(), stored).unwrap();
    identity_collect(dir.path(), "replacement|org", false)
        .accept(|_, _| ())
        .unwrap();
    assert!(
        stale
            .accept(|_, _| panic!("stale account publication"))
            .is_err()
    );
    assert_eq!(
        provider_accounts::verified_history_identities(dir.path()).unwrap()["claude:work"],
        "replacement|org"
    );
}

#[test]
#[serial]
fn a_store_replacement_during_execution_rejects_the_probe() {
    let _key = TestKey::new();
    let dir = data();
    let account = saved(dir.path(), "mock:work");
    let replacement_dir = data();
    let mut replacement = provider_accounts::get_account(dir.path(), "mock:work")
        .unwrap()
        .unwrap();
    replacement.credential.access_token = Some("replacement-fixture-key".into());
    provider_accounts::upsert_account(replacement_dir.path(), replacement).unwrap();
    let mut plugin = plugin(false);
    let store = serde_json::to_string(&provider_accounts::store_path(dir.path())).unwrap();
    let source =
        serde_json::to_string(&provider_accounts::store_path(replacement_dir.path())).unwrap();
    plugin.entry_script = plugin.entry_script.replace("ctx.host.usageDaily.ingest", &format!(
        "ctx.host.fs.writeText({store},ctx.host.fs.readText({source}));ctx.host.usageDaily.ingest"));
    let collected = CollectedProbe::collect(
        &plugin,
        &dir.path().to_path_buf(),
        "test",
        Some(account),
        false,
        None,
    );
    assert!(
        probe_error_message(&collected.output)
            .unwrap()
            .contains("Account setup")
    );
    assert!(
        collected
            .accept(|_, _| panic!("replaced account publication"))
            .is_err()
    );
    assert!(!crate::usage_history::usage_history_db_path(dir.path()).exists());
}
