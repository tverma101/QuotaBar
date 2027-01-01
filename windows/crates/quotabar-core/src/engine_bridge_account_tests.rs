use super::*;

fn account(
    base: &str,
    instance: &str,
    label: &str,
    credential: Option<ProviderCredential>,
) -> ProviderAccountContext {
    ProviderAccountContext {
        instance_id: instance.into(),
        base_provider_id: base.into(),
        label: label.into(),
        credential,
        codex_home: None,
        store_path: None,
    }
}

fn saved_credential() -> ProviderCredential {
    ProviderCredential {
        access_token: Some("synthetic-access".into()),
        refresh_token: Some("synthetic-refresh".into()),
        session_key: Some("synthetic-session".into()),
        expires_at: Some(1_784_115_000),
    }
}

#[test]
fn base_accounts_keep_local_login_until_saved_credentials_scope_them() {
    for base in ["claude", "codex"] {
        let config = config_for_account(&account(base, base, base, None), "Claude");
        assert_eq!(config["providerID"], base);
        assert_eq!(config["baseProviderID"], base);
        assert_eq!(config["credentialSource"], "local");
        assert!(config.get("credential").is_none());
        assert!(config.get("cardID").is_none(), "plain {base} keeps its shared local login");
    }
    let cursor = config_for_account(&account("cursor", "cursor", "Cursor", None), "Cursor");
    assert_eq!(cursor["cardID"], "cursor");
    assert_eq!(cursor["credentialSource"], "local");
    assert!(cursor.get("credential").is_none());
    assert!(cursor.get("accessToken").is_none());
}

#[test]
fn every_shared_provider_maps_base_accounts_with_and_without_saved_credentials() {
    for base in [
        "antigravity",
        "claude",
        "codex",
        "copilot",
        "cursor",
        "devin",
        "grok",
        "hermes",
        "opencode",
        "openrouter",
        "zai",
    ] {
        let local = config_for_account(&account(base, base, base, None), "Provider");
        assert_eq!(local["providerID"], base);
        assert_eq!(local["baseProviderID"], base);
        assert_eq!(local["credentialSource"], "local");
        assert_eq!(local["displayName"], "Provider");
        assert!(local.get("credential").is_none(), "{base}");
        assert!(local.get("allowsUnattributedSessions").is_none(), "{base}");
        let expects_card = !matches!(base, "claude" | "codex");
        assert_eq!(local.get("cardID").is_some(), expects_card, "{base}");

        let saved = config_for_account(
            &account(base, base, "Main", Some(saved_credential())),
            "Provider",
        );
        assert_eq!(saved["providerID"], base);
        assert_eq!(saved["cardID"], base, "saved credentials scope {base}");
        assert_eq!(saved["credentialSource"], "saved");
        assert_eq!(saved["credential"]["accessToken"], "synthetic-access");
        assert!(saved.get("allowsUnattributedSessions").is_none(), "{base}");
    }
}

#[test]
fn every_shared_provider_maps_saved_credentials_and_identity() {
    for base in [
        "antigravity",
        "claude",
        "codex",
        "copilot",
        "cursor",
        "devin",
        "grok",
        "hermes",
        "opencode",
        "openrouter",
        "zai",
    ] {
        let instance = format!("{base}:work");
        let config = config_for_account(
            &account(base, &instance, "Work", Some(saved_credential())),
            &format!("{base} (Work)"),
        );
        assert_eq!(config["providerID"], instance);
        assert_eq!(config["baseProviderID"], base);
        assert_eq!(config["cardID"], instance);
        assert_eq!(config["accountLabel"], "Work");
        assert_eq!(config["displayName"], format!("{base} (Work)"));
        assert_eq!(config["credentialSource"], "saved");
        assert_eq!(config["credential"]["accessToken"], "synthetic-access");
        assert_eq!(config["credential"]["refreshToken"], "synthetic-refresh");
        assert_eq!(config["credential"]["sessionKey"], "synthetic-session");
        assert_eq!(config["credential"]["expiresAt"], 1_784_115_000_i64);
        assert_eq!(config["accessToken"], "synthetic-access");
        assert_eq!(config["refreshToken"], "synthetic-refresh");
        assert_eq!(config["sessionKey"], "synthetic-session");
        assert_eq!(config["effectiveAccessToken"], "synthetic-access");
        assert_eq!(config["expiresAt"], 1_784_115_000_i64);
        let expects_api_key = matches!(
            base,
            "copilot" | "opencode" | "openrouter" | "zai"
        );
        assert_eq!(config.get("apiKey").is_some(), expects_api_key, "{base}");
        if expects_api_key {
            assert_eq!(config["apiKey"], "synthetic-access");
        }
    }
}

#[test]
fn cursor_session_key_is_the_effective_token_when_access_token_is_absent() {
    let credential = ProviderCredential {
        access_token: None,
        refresh_token: Some("synthetic-refresh".into()),
        session_key: Some("synthetic-session".into()),
        expires_at: None,
    };
    let config = config_for_account(
        &account("cursor", "cursor:work", "Work", Some(credential)),
        "Cursor (Work)",
    );
    assert_eq!(config["effectiveAccessToken"], "synthetic-session");
    assert_eq!(config["sessionKey"], "synthetic-session");
    assert_eq!(config["refreshToken"], "synthetic-refresh");
    assert!(config.get("accessToken").is_none());
    assert!(config.get("apiKey").is_none());
}

#[test]
fn claude_and_codex_extra_accounts_never_claim_shared_history() {
    let claude = config_for_account(
        &account("claude", "claude:work", "Work", Some(saved_credential())),
        "Claude (Work)",
    );
    assert_eq!(claude["cardID"], "claude:work");
    assert_eq!(claude["allowsUnattributedSessions"], false);
    assert_eq!(claude["allowsUnattributedPiUsage"], false);

    let codex = config_for_account(
        &account("codex", "codex:work", "Work", Some(saved_credential())),
        "Codex (Work)",
    );
    assert_eq!(codex["cardID"], "codex:work");
    assert_eq!(codex["allowsUnattributedPiUsage"], false);
    assert_eq!(codex["allowsKeychainFallback"], false);
}

#[test]
fn codex_home_maps_identity_keychain_and_log_homes() {
    let dir = tempfile::tempdir().unwrap();
    let home_path = dir.path().join("work-codex");
    std::fs::create_dir_all(&home_path).unwrap();
    let mut codex = account("codex", "codex:work", "Work", None);
    codex.codex_home = Some(crate::codex_accounts::CodexHome {
        path: home_path.clone(),
        account_id: "ACCOUNT-WORK".into(),
    });
    let config = config_for_account(&codex, "Codex (Work)");
    let path = home_path.to_string_lossy().to_string();
    assert_eq!(config["cardID"], "codex:work");
    assert_eq!(config["credentialSource"], "local");
    assert_eq!(config["expectedIdentityKey"], "ACCOUNT-WORK");
    assert_eq!(config["initialAccountIdentityKey"], "ACCOUNT-WORK");
    assert_eq!(config["candidateAuthHomes"], json!([path]));
    assert_eq!(config["keychainAuthHomes"], json!([path]));
    assert_eq!(config["logHomes"], json!([path]));
    assert_eq!(config["allowsKeychainFallback"], false);
    let default_home = paths::home().join(".codex");
    if default_home != home_path {
        let fallback = config["additionalAuthHomes"].as_array().expect("fallback homes");
        assert!(fallback.iter().any(|value| {
            value.as_str() == Some(default_home.to_string_lossy().as_ref())
        }));
    }
    let engine_keychain = quotabar_engine::providers::codex::auth::keychain_account_for_codex_home(
        &home_path,
    );
    assert_eq!(
        crate::plugin_engine::host_api::windows_codex_account(
            "codex",
            Some(&path),
            None,
        ),
        Some(engine_keychain)
    );
}

#[test]
fn opencode_saved_keys_scope_the_active_key() {
    for base in ["opencode", "opencode-go"] {
        let config = config_for_account(
            &account(base, &format!("{base}:work"), "Work", Some(saved_credential())),
            "OpenCode Go (Work)",
        );
        assert_eq!(config["apiKey"], "synthetic-access");
        assert_eq!(config["activeKeyID"], format!("{base}:work"));
    }
    let local = config_for_account(&account("opencode", "opencode", "OpenCode", None), "OpenCode");
    assert!(local.get("activeKeyID").is_none());
    assert!(local.get("apiKey").is_none());
}

#[test]
#[serial_test::serial]
fn clearing_base_credentials_reverts_to_local_login() {
    crate::provider_accounts_crypto::set_test_master_key(Some([11_u8; 32]));
    let dir = tempfile::tempdir().unwrap();
    let base = account("cursor", "cursor", "Cursor", None);
    let saved = crate::provider_accounts::save_account(
        dir.path(),
        crate::provider_accounts::ProviderAccount {
            instance_id: "cursor".into(),
            base_provider_id: "cursor".into(),
            label: "Cursor".into(),
            credential: saved_credential(),
            codex_home: None,
        },
        crate::provider_accounts::AccountSaveMode::Base,
    )
    .unwrap();
    let mut stored = base.clone();
    stored.credential = Some(saved.credential.clone());
    let live = config_for_account(&stored, "Cursor");
    assert_eq!(live["credentialSource"], "saved");
    assert_eq!(live["accessToken"], "synthetic-access");

    crate::provider_accounts::delete_account(dir.path(), "cursor").unwrap();
    assert!(crate::provider_accounts::get_account(dir.path(), "cursor").unwrap().is_none());
    let cleared = config_for_account(&base, "Cursor");
    assert_eq!(cleared["credentialSource"], "local");
    assert!(cleared.get("credential").is_none());
    assert!(cleared.get("accessToken").is_none());
    crate::provider_accounts_crypto::set_test_master_key(None);
}

#[test]
#[serial_test::serial]
fn renamed_account_keeps_credentials_and_late_refresh_does_not_resurrect_removed_accounts() {
    crate::provider_accounts_crypto::set_test_master_key(Some([12_u8; 32]));
    let dir = tempfile::tempdir().unwrap();
    let id = "cursor:work";
    let original = saved_credential();
    crate::provider_accounts::save_account(
        dir.path(),
        crate::provider_accounts::ProviderAccount {
            instance_id: id.into(),
            base_provider_id: "cursor".into(),
            label: "Work".into(),
            credential: original.clone(),
            codex_home: None,
        },
        crate::provider_accounts::AccountSaveMode::Create,
    )
    .unwrap();
    let renamed = crate::provider_accounts::save_account(
        dir.path(),
        crate::provider_accounts::ProviderAccount {
            instance_id: id.into(),
            base_provider_id: "cursor".into(),
            label: "Renamed".into(),
            credential: ProviderCredential::default(),
            codex_home: None,
        },
        crate::provider_accounts::AccountSaveMode::Update,
    )
    .unwrap();
    assert_eq!(renamed.credential, original);
    let config = config_for_account(
        &account(
            "cursor",
            id,
            &renamed.label,
            Some(renamed.credential.clone()),
        ),
        "Cursor (Renamed)",
    );
    assert_eq!(config["accountLabel"], "Renamed");
    assert_eq!(config["accessToken"], "synthetic-access");

    crate::provider_accounts::delete_account(dir.path(), id).unwrap();
    let late = crate::provider_accounts::update_credential_at_path(
        &crate::provider_accounts::store_path(dir.path()),
        id,
        &original,
        ProviderCredential {
            access_token: Some("rotated-late".into()),
            ..Default::default()
        },
    )
    .unwrap();
    assert!(late.is_none());
    assert!(crate::provider_accounts::get_account(dir.path(), id).unwrap().is_none());
    crate::provider_accounts_crypto::set_test_master_key(None);
}
