use super::*;
use serial_test::serial;

#[test]
fn account_save_mode_matches_ipc_names_and_requires_an_explicit_intent() {
    for (input, expected) in [
        ("create", AccountSaveMode::Create),
        ("update", AccountSaveMode::Update),
        ("base", AccountSaveMode::Base),
    ] {
        assert_eq!(
            serde_json::from_str::<AccountSaveMode>(&format!("\"{input}\"")).unwrap(),
            expected
        );
    }
    assert!(serde_json::from_str::<AccountSaveMode>("null").is_err());
    assert!(serde_json::from_str::<AccountSaveMode>("\"upsert\"").is_err());
}

fn ui_account(id: &str, label: &str, credential: ProviderCredential) -> ProviderAccount {
    ProviderAccount {
        instance_id: id.into(),
        base_provider_id: "codex".into(),
        label: label.into(),
        credential,
        codex_home: None,
    }
}

#[test]
#[serial]
fn rename_and_rotation_commute_without_losing_the_latest_credentials() {
    provider_accounts_crypto::set_test_master_key(Some([7_u8; 32]));
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path();
    let id = "codex:fixture";
    let original = ProviderCredential {
        access_token: Some("fixture-old".into()),
        refresh_token: Some("fixture-refresh-old".into()),
        expires_at: Some(100),
        ..Default::default()
    };
    let rotated = ProviderCredential {
        access_token: Some("fixture-new".into()),
        refresh_token: Some("fixture-refresh-new".into()),
        expires_at: Some(200),
        ..Default::default()
    };
    let start = std::sync::Barrier::new(2);

    // Repeat with both operations starting concurrently. They are allowed
    // to commit in either order, but both changes must survive.
    for _ in 0..16 {
        upsert_account(dir, ui_account(id, "Before", original.clone())).unwrap();
        std::thread::scope(|scope| {
            scope.spawn(|| {
                start.wait();
                save_account(
                    dir,
                    ui_account(id, "After", ProviderCredential::default()),
                    AccountSaveMode::Update,
                )
                .unwrap();
            });
            scope.spawn(|| {
                start.wait();
                assert_eq!(
                    update_credential_at_path(&store_path(dir), id, &original, rotated.clone())
                        .unwrap(),
                    Some(rotated.clone())
                );
            });
        });
        assert_eq!(
            get_account(dir, id).unwrap(),
            Some(ui_account(id, "After", rotated.clone()))
        );
    }
    provider_accounts_crypto::set_test_master_key(None);
}

#[test]
#[serial]
fn delayed_update_fails_without_recreating_deleted_account() {
    provider_accounts_crypto::set_test_master_key(Some([7_u8; 32]));
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path();
    let id = "codex:fixture";
    upsert_account(dir, ui_account(id, "Before", ProviderCredential::default())).unwrap();
    delete_account(dir, id).unwrap();
    for credential in [
        ProviderCredential::default(),
        ProviderCredential {
            access_token: Some("fixture-token".into()),
            ..Default::default()
        },
    ] {
        let error = save_account(
            dir,
            ui_account(id, "After", credential),
            AccountSaveMode::Update,
        )
        .unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::NotFound);
        assert_eq!(get_account(dir, id).unwrap(), None);
    }
    provider_accounts_crypto::set_test_master_key(None);
}

#[test]
#[serial]
fn add_rejects_collision_and_base_login_can_still_be_created() {
    provider_accounts_crypto::set_test_master_key(Some([7_u8; 32]));
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path();
    let existing = ui_account(
        "codex:fixture",
        "Before",
        ProviderCredential {
            access_token: Some("fixture-old".into()),
            ..Default::default()
        },
    );
    save_account(dir, existing.clone(), AccountSaveMode::Create).unwrap();
    let replacement = ui_account(
        "codex:fixture",
        "After",
        ProviderCredential {
            access_token: Some("fixture-replacement".into()),
            ..Default::default()
        },
    );
    assert_eq!(
        save_account(dir, replacement.clone(), AccountSaveMode::Create)
            .unwrap_err()
            .kind(),
        io::ErrorKind::AlreadyExists
    );
    assert_eq!(get_account(dir, "codex:fixture").unwrap(), Some(existing));
    assert_eq!(
        save_account(dir, replacement.clone(), AccountSaveMode::Update).unwrap(),
        replacement
    );
    let base = ui_account("codex", "Base", ProviderCredential::default());
    assert_eq!(
        save_account(dir, base.clone(), AccountSaveMode::Base).unwrap(),
        base
    );
    provider_accounts_crypto::set_test_master_key(None);
}

#[test]
#[serial]
fn linked_home_rename_preserves_home_and_rejects_credential_replacement() {
    provider_accounts_crypto::set_test_master_key(Some([7_u8; 32]));
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path();
    let id = "codex:fixture";
    let mut linked = ui_account(id, "Before", ProviderCredential::default());
    linked.codex_home = Some(CodexHome {
        path: dir.join("fixture-home"),
        account_id: "fixture-account".into(),
    });
    upsert_account(dir, linked.clone()).unwrap();
    let new_label = "After";
    let saved = save_account(
        dir,
        ui_account(id, new_label, ProviderCredential::default()),
        AccountSaveMode::Update,
    )
    .unwrap();
    linked.label = new_label.into();
    assert_eq!(saved, linked);
    let error = save_account(
        dir,
        ui_account(
            id,
            "Replacement",
            ProviderCredential {
                access_token: Some("fixture-token".into()),
                ..Default::default()
            },
        ),
        AccountSaveMode::Update,
    )
    .unwrap_err();
    assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
    assert_eq!(get_account(dir, id).unwrap(), Some(linked));
    provider_accounts_crypto::set_test_master_key(None);
}

#[test]
#[serial]
fn corrupt_store_and_wrong_master_key_fail_closed() {
    provider_accounts_crypto::set_test_master_key(Some([13_u8; 32]));
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path();
    let path = store_path(dir);
    fs::write(&path, "{not valid json").unwrap();
    assert_eq!(
        load_store_path(&path).unwrap_err().kind(),
        io::ErrorKind::InvalidData
    );

    let store = ProviderAccountsStore {
        accounts: BTreeMap::from([(
            "cursor:work".into(),
            ui_account(
                "cursor:work",
                "Work",
                ProviderCredential {
                    access_token: Some("synthetic-secret".into()),
                    ..Default::default()
                },
            ),
        )]),
    };
    save_store_path(&path, &store).unwrap();
    let encrypted = fs::read_to_string(&path).unwrap();
    assert!(!encrypted.contains("synthetic-secret"));
    assert_eq!(load_store_path(&path).unwrap(), store);

    provider_accounts_crypto::set_test_master_key(Some([14_u8; 32]));
    let error = load_store_path(&path).unwrap_err();
    assert_eq!(error.kind(), io::ErrorKind::InvalidData);
    provider_accounts_crypto::set_test_master_key(None);
}
