use super::*;
use serial_test::serial;
use std::process::Command;

struct TestKey;
impl TestKey {
    fn new() -> Self {
        provider_accounts_crypto::set_test_master_key(Some([37; 32]));
        Self
    }
}
impl Drop for TestKey {
    fn drop(&mut self) {
        provider_accounts_crypto::set_test_master_key(None);
    }
}

fn credential(token: &str) -> ProviderCredential {
    ProviderCredential {
        access_token: Some(token.into()),
        ..Default::default()
    }
}

fn account() -> ProviderAccount {
    ProviderAccount {
        instance_id: "openrouter:work".into(),
        base_provider_id: "openrouter".into(),
        label: "Work".into(),
        credential: credential("saved-fixture-key"),
        codex_home: None,
    }
}

fn probe(dir: &Path, account: &ProviderAccount) -> AccountProbe {
    AccountProbe::new(Some(&ProviderAccountContext {
        instance_id: account.instance_id.clone(),
        base_provider_id: account.base_provider_id.clone(),
        label: account.label.clone(),
        credential: (!account.credential.is_empty()).then(|| account.credential.clone()),
        codex_home: account.codex_home.clone(),
        store_path: Some(store_path(dir)),
    }))
}

#[test]
#[serial]
fn unchanged_and_renamed_accounts_accept_but_replaced_cleared_deleted_or_moved_accounts_do_not() {
    let _key = TestKey::new();
    let dir = tempfile::tempdir().unwrap();
    let original = account();
    upsert_account(dir.path(), original.clone()).unwrap();
    let probe = probe(dir.path(), &original);
    assert_eq!(probe.with_current(|| 7).unwrap(), Some(7));
    assert!(!format!("{probe:?}").contains("fixture-key"));
    let mut changed = original.clone();
    changed.label = "Renamed".into();
    upsert_account(dir.path(), changed.clone()).unwrap();
    assert_eq!(probe.with_current(|| 8).unwrap(), Some(8));
    changed.credential = credential("replacement-fixture-key");
    upsert_account(dir.path(), changed).unwrap();
    assert!(
        probe
            .with_current(|| panic!("stale publication"))
            .unwrap()
            .is_none()
    );
    let mut changed = original.clone();
    changed.credential = ProviderCredential::default();
    upsert_account(dir.path(), changed).unwrap();
    assert!(
        probe
            .with_current(|| panic!("cleared publication"))
            .unwrap()
            .is_none()
    );
    let mut changed = original.clone();
    changed.codex_home = Some(CodexHome {
        path: dir.path().join("another-home"),
        account_id: "other-account".into(),
    });
    upsert_account(dir.path(), changed).unwrap();
    assert!(
        probe
            .with_current(|| panic!("different home"))
            .unwrap()
            .is_none()
    );
    let mut changed = original.clone();
    changed.base_provider_id = "zai".into();
    upsert_account(dir.path(), changed).unwrap();
    assert!(
        probe
            .with_current(|| panic!("wrong family"))
            .unwrap()
            .is_none()
    );
    delete_account(dir.path(), &original.instance_id).unwrap();
    assert!(
        probe
            .with_current(|| panic!("removed publication"))
            .unwrap()
            .is_none()
    );
    fs::write(store_path(dir.path()), "corrupt").unwrap();
    assert!(
        probe
            .with_current(|| panic!("unreadable publication"))
            .is_err()
    );
}

#[test]
#[serial]
fn valid_rotation_advances_all_probe_clones_without_accepting_unrelated_replacements() {
    let _key = TestKey::new();
    let dir = tempfile::tempdir().unwrap();
    let original = account();
    upsert_account(dir.path(), original.clone()).unwrap();
    let probe = probe(dir.path(), &original);
    let publisher = probe.clone();
    let rotated = probe
        .update_credential(&original.credential, credential("rotated-fixture-key"))
        .unwrap()
        .unwrap();
    assert_eq!(publisher.with_current(|| ()).unwrap(), Some(()));
    assert_eq!(rotated, credential("rotated-fixture-key"));
    assert!(
        probe
            .update_credential(&original.credential, credential("late-fixture-key"))
            .unwrap()
            .is_none()
    );
    let mut replacement = original;
    replacement.credential = credential("replacement-fixture-key");
    upsert_account(dir.path(), replacement.clone()).unwrap();
    assert!(
        probe
            .update_credential(&rotated, credential("late-fixture-key"))
            .unwrap()
            .is_none()
    );
    assert!(
        publisher
            .with_current(|| panic!("replaced publication"))
            .unwrap()
            .is_none()
    );
    assert_eq!(
        get_account(dir.path(), &replacement.instance_id)
            .unwrap()
            .unwrap()
            .credential,
        replacement.credential
    );
    delete_account(dir.path(), &replacement.instance_id).unwrap();
    assert!(
        probe
            .update_credential(&rotated, credential("late-fixture-key"))
            .unwrap()
            .is_none()
    );
    assert!(
        get_account(dir.path(), &replacement.instance_id)
            .unwrap()
            .is_none()
    );
}

#[test]
#[serial]
fn only_unconfigured_base_can_accept_a_missing_saved_account() {
    let _key = TestKey::new();
    let dir = tempfile::tempdir().unwrap();
    let mut base = account();
    base.instance_id = base.base_provider_id.clone();
    base.credential = ProviderCredential::default();
    let base_probe = probe(dir.path(), &base);
    assert_eq!(base_probe.with_current(|| ()).unwrap(), Some(()));
    base.credential = credential("new-fixture-key");
    upsert_account(dir.path(), base).unwrap();
    assert!(
        base_probe
            .with_current(|| panic!("new login publication"))
            .unwrap()
            .is_none()
    );
    let mut extra = account();
    extra.credential = ProviderCredential::default();
    assert!(
        probe(dir.path(), &extra)
            .with_current(|| panic!("removed extra"))
            .unwrap()
            .is_none()
    );
}

#[test]
fn account_lock_child() {
    let Some(path) = std::env::var_os("QUOTABAR_PROBE_LOCK_TEST") else {
        return;
    };
    let lock = OpenOptions::new()
        .read(true)
        .write(true)
        .open(path)
        .unwrap();
    let held = std::env::var("QUOTABAR_PROBE_LOCK_HELD").unwrap() == "true";
    match lock.try_lock() {
        Ok(()) => assert!(!held, "publication allowed an account mutation"),
        Err(std::fs::TryLockError::WouldBlock) => assert!(held),
        Err(error) => panic!("unexpected lock failure: {error}"),
    }
}

#[test]
#[serial]
fn publication_holds_the_account_lock_in_another_process() {
    let _key = TestKey::new();
    let dir = tempfile::tempdir().unwrap();
    let original = account();
    upsert_account(dir.path(), original.clone()).unwrap();
    let probe = probe(dir.path(), &original);
    let check = |held: bool| {
        let output = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "provider_accounts::probe::tests::account_lock_child",
            ])
            .env(
                "QUOTABAR_PROBE_LOCK_TEST",
                store_path(dir.path()).with_extension("lock"),
            )
            .env("QUOTABAR_PROBE_LOCK_HELD", held.to_string())
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "child lock check failed: {}",
            String::from_utf8_lossy(&output.stderr)
        );
    };
    check(false);
    assert_eq!(probe.with_current(|| check(true)).unwrap(), Some(()));
    check(false);
}
