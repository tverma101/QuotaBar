//! Synthetic saved base accounts for every legacy CLI probe path.
use super::{
    tests::{account_test_key, history_plugin, TestData},
    PendingProbe,
};
use quotabar_core::codex_accounts::CodexHome;
use quotabar_core::limits_export::probe_error_message;
use quotabar_core::plugin_engine::{manifest::LoadedPlugin, runtime::PluginOutput};
use quotabar_core::provider_accounts::{
    self, ProviderAccount, ProviderAccountsStore, ProviderCredential,
};

pub(crate) fn saved(id: &str) -> ProviderAccount {
    ProviderAccount {
        instance_id: id.into(),
        base_provider_id: id.into(),
        label: "Saved".into(),
        credential: ProviderCredential {
            access_token: Some("saved-cli-fixture-key".into()),
            refresh_token: Some("refresh-cli-fixture-key".into()),
            session_key: Some("session-cli-fixture-key".into()),
            expires_at: Some(2_000_000_000),
        },
        codex_home: None,
    }
}

pub(crate) fn checking_plugin() -> LoadedPlugin {
    let mut plugin = history_plugin();
    plugin.entry_script.push_str(r#";const originalProbe = globalThis.__openusage_plugin.probe;
        globalThis.__openusage_plugin.probe = ctx => {
            const saved = JSON.parse(ctx.host.credentials.get() || "null");
            if (!saved || saved.accessToken !== "saved-cli-fixture-key" ||
                saved.refreshToken !== "refresh-cli-fixture-key" ||
                saved.sessionKey !== "session-cli-fixture-key" || saved.expiresAt !== 2000000000)
                throw "Expected the saved credential; machine discovery must not run.";
            if (ctx.account.instanceId !== ctx.account.baseProviderId || ctx.account.label !== "Saved")
                throw "Expected the saved base account identity and label.";
            return originalProbe(ctx);
        };"#);
    plugin
}

fn assert_redacted(output: &PluginOutput) {
    assert!(!serde_json::to_string(output)
        .unwrap()
        .contains("cli-fixture-key"));
}

#[test]
fn implicit_base_probe_uses_all_saved_credential_fields_and_reloads_after_edits() {
    let _key = account_test_key();
    let data = TestData::new();
    let mut account = saved("mock");
    provider_accounts::upsert_account(&data.0, account.clone()).unwrap();
    let plugin = checking_plugin();
    let output = PendingProbe::collect(&plugin, &data.0, "test", None).accept(&data.0, "mock");
    assert!(probe_error_message(&output).is_none(), "{output:?}");
    assert_eq!(output.provider_id, "mock");
    assert_eq!(
        output.display_name,
        format!("{} (Saved)", plugin.manifest.name)
    );
    assert_redacted(&output);
    assert_eq!(
        quotabar_core::usage_daily::list_all(&data.0).unwrap().len(),
        1
    );

    account.credential = ProviderCredential::default();
    provider_accounts::upsert_account(&data.0, account).unwrap();
    let mut local = history_plugin();
    local.entry_script.push_str(
        r#";const originalProbe = globalThis.__openusage_plugin.probe;
        globalThis.__openusage_plugin.probe = ctx => {
            if (ctx.host.credentials.get() != null) throw "Cleared credentials were reused.";
            return originalProbe(ctx);
        };"#,
    );
    let output = PendingProbe::collect(&local, &data.0, "test", None).accept(&data.0, "mock");
    assert!(probe_error_message(&output).is_none(), "{output:?}");
}

#[test]
fn implicit_base_results_reject_changed_or_newly_configured_accounts() {
    let _key = account_test_key();
    for mutation in [
        "unchanged",
        "rename",
        "rotate",
        "delete",
        "replace",
        "clear",
        "family",
        "home",
        "unreadable",
        "new",
    ] {
        let data = TestData::new();
        let mut account = saved("mock");
        if mutation != "new" {
            provider_accounts::upsert_account(&data.0, account.clone()).unwrap();
        }
        let mut plugin = if mutation == "new" {
            history_plugin()
        } else {
            checking_plugin()
        };
        if mutation == "rotate" {
            plugin.entry_script.push_str(r#";const savedProbe = globalThis.__openusage_plugin.probe;
                globalThis.__openusage_plugin.probe = ctx => {
                    const output = savedProbe(ctx);
                    if (!ctx.host.credentials.update(JSON.stringify({accessToken:"rotated-cli-fixture-key"})))
                        throw "Saved credential rotation did not persist.";
                    return output;
                };"#);
        }
        let pending = PendingProbe::collect(&plugin, &data.0, "test", None);
        assert!(!data.exists());
        match mutation {
            "rename" => account.label = "Renamed".into(),
            "delete" => {
                provider_accounts::delete_account(&data.0, "mock").unwrap();
            }
            "replace" => {
                account.credential.access_token = Some("replacement-cli-fixture-key".into())
            }
            "clear" => account.credential = ProviderCredential::default(),
            "family" => account.base_provider_id = "other".into(),
            "home" => {
                account.codex_home = Some(CodexHome {
                    path: data.0.join("new-home"),
                    account_id: "other".into(),
                })
            }
            "unreadable" => {
                std::fs::write(provider_accounts::store_path(&data.0), b"broken store").unwrap()
            }
            _ => {}
        }
        if matches!(
            mutation,
            "rename" | "replace" | "clear" | "family" | "home" | "new"
        ) {
            provider_accounts::upsert_account(&data.0, account).unwrap();
        }
        let output = pending.accept(&data.0, "mock");
        let accepted = matches!(mutation, "unchanged" | "rename" | "rotate");
        assert_eq!(
            probe_error_message(&output).is_none(),
            accepted,
            "{mutation}: {output:?}"
        );
        assert_eq!(data.exists(), accepted, "{mutation}");
        assert_redacted(&output);
        if mutation == "rotate" {
            assert_eq!(
                provider_accounts::get_account(&data.0, "mock")
                    .unwrap()
                    .unwrap()
                    .credential
                    .access_token
                    .as_deref(),
                Some("rotated-cli-fixture-key")
            );
        }
    }
}

#[test]
fn invalid_store_or_mismatched_base_identity_never_runs_the_provider() {
    let _key = account_test_key();
    for invalid in ["damaged", "unreadable", "instance", "family"] {
        let data = TestData::new();
        match invalid {
            "damaged" => std::fs::write(provider_accounts::store_path(&data.0), b"broken").unwrap(),
            "unreadable" => std::fs::create_dir(provider_accounts::store_path(&data.0)).unwrap(),
            _ => {
                let mut account = saved("mock");
                if invalid == "instance" {
                    account.instance_id = "mock:other".into();
                } else {
                    account.base_provider_id = "other".into();
                }
                let store = ProviderAccountsStore {
                    accounts: [("mock".into(), account)].into(),
                };
                provider_accounts::save_store(&data.0, &store).unwrap();
            }
        }
        let output =
            PendingProbe::collect(&history_plugin(), &data.0, "test", None).accept(&data.0, "mock");
        assert!(
            probe_error_message(&output)
                .unwrap()
                .contains("configured provider account"),
            "{invalid}: {output:?}"
        );
        assert!(!data.exists());
        assert_redacted(&output);
    }
}

#[test]
fn saved_codex_home_is_forwarded_without_falling_back_to_the_machine_home() {
    let _key = account_test_key();
    let data = TestData::new();
    let home = data.0.join("saved-home");
    std::fs::create_dir(&home).unwrap();
    std::fs::write(home.join("marker"), b"synthetic selected home").unwrap();
    let mut account = saved("codex");
    account.credential = ProviderCredential::default();
    account.codex_home = Some(CodexHome {
        path: home,
        account_id: "fixture-account".into(),
    });
    provider_accounts::upsert_account(&data.0, account).unwrap();
    let mut plugin = history_plugin();
    plugin.manifest.id = "codex".into();
    plugin.entry_script.push_str(
        r#";const originalProbe = globalThis.__openusage_plugin.probe;
        globalThis.__openusage_plugin.probe = ctx => {
            const home = ctx.account.codexHome;
            if (!home || home.accountId !== "fixture-account" ||
                ctx.host.fs.readText(home.path + "/marker") !== "synthetic selected home")
                throw "Expected the selected registered Codex home.";
            return originalProbe(ctx);
        };"#,
    );
    let output = PendingProbe::collect(&plugin, &data.0, "test", None).accept(&data.0, "codex");
    assert!(probe_error_message(&output).is_none(), "{output:?}");
    assert_eq!(output.provider_id, "codex");
    assert_redacted(&output);
}

#[test]
fn batch_commands_use_the_saved_base_account_inside_their_workers() {
    let _key = account_test_key();
    let data = TestData::new();
    provider_accounts::upsert_account(&data.0, saved("mock")).unwrap();
    let plugin = checking_plugin();
    let mut completed = 0;
    let outputs = crate::batch_probe::run_probes_parallel(
        &[&plugin],
        &data.0,
        "test",
        None,
        |done, total, _, output| {
            assert_eq!((done, total), (1, 1));
            assert!(probe_error_message(output).is_none(), "{output:?}");
            completed += 1;
        },
    );
    assert_eq!(completed, 1);
    assert_eq!(outputs.len(), 1);
    assert_eq!(outputs[0].provider_id, "mock");
    assert_redacted(&outputs[0]);
    assert_eq!(
        quotabar_core::usage_daily::list_all(&data.0).unwrap().len(),
        1
    );
}
