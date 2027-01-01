use super::*;
use crate::config::CliConfig;
use crate::probe_history::{
    account_tests::{checking_plugin, saved},
    tests::{account_test_key, history_plugin, TestData},
};
use quotabar_core::{limits_export::probe_error_message, provider_accounts};
use std::{
    fs::{File, OpenOptions},
    thread,
    time::Duration,
};

fn measured_plugin() -> LoadedPlugin {
    let mut plugin = checking_plugin();
    plugin.entry_script.push_str(r#";const savedProbe = globalThis.__openusage_plugin.probe;
        globalThis.__openusage_plugin.probe = ctx => {
            const output = savedProbe(ctx);
            output.lines.push({type:"progress",label:"Quota",used:37,limit:100,format:{kind:"percent"}});
            return output;
        };"#);
    plugin
}

fn dashboard(data: &TestData, persist: bool) -> AppState {
    let mut config = CliConfig::default();
    config.persist_history = persist;
    let mut state = AppState::new(
        data.0.join("cli.toml"),
        config,
        vec![probe_error_output(&history_plugin(), "Waiting".into())],
    );
    state.last_probe[0] = None;
    state
}

fn account_lock(data: &TestData) -> File {
    OpenOptions::new()
        .read(true)
        .write(true)
        .open(provider_accounts::store_path(&data.0).with_extension("lock"))
        .unwrap()
}

fn assert_locked(lock: &File) {
    assert!(
        matches!(lock.try_lock(), Err(std::fs::TryLockError::WouldBlock)),
        "the saved account can change while its metrics wait for dashboard publication"
    );
}

fn spawn(
    pending: PendingProbe,
    data: &TestData,
) -> (thread::JoinHandle<bool>, mpsc::Receiver<Publication>) {
    let path = data.0.clone();
    let (tx, rx) = mpsc::channel();
    let worker =
        thread::spawn(move || send(pending, &path, "mock", |message| tx.send(message).is_ok()));
    (worker, rx)
}

#[test]
fn the_account_lock_covers_the_queued_dashboard_publication() {
    let _key = account_test_key();
    let data = TestData::new();
    provider_accounts::upsert_account(&data.0, saved("mock")).unwrap();
    let pending = PendingProbe::collect(&measured_plugin(), &data.0, "test", None);
    let (worker, rx) = spawn(pending, &data);
    let message = rx.recv_timeout(Duration::from_secs(10)).unwrap();
    let lock = account_lock(&data);
    assert_locked(&lock);
    let path = data.0.join("snapshots.jsonl");
    let mut state = dashboard(&data, true);
    apply(message, &mut state, 0, |record| {
        assert_locked(&lock);
        history::append_jsonl_at(&path, record)
    });
    assert!(worker.join().unwrap());
    lock.try_lock().unwrap();
    lock.unlock().unwrap();
    assert!(probe_error_message(&state.outputs[0]).is_none());
    assert_eq!(*state.rings[0].sparkline_values().last().unwrap(), 37);
    assert!(state.last_probe[0].is_some());
    let records = history::read_jsonl(&path).unwrap();
    assert_eq!(records.len(), 1);
    assert_eq!(records[0].provider_id, "mock");
    assert_eq!(records[0].primary_percent, 37.0);
    assert_eq!(
        quotabar_core::usage_daily::list_all(&data.0).unwrap().len(),
        1
    );
}

#[test]
fn an_account_edit_waits_until_the_queued_measurement_is_published() {
    let _key = account_test_key();
    let data = TestData::new();
    provider_accounts::upsert_account(&data.0, saved("mock")).unwrap();
    let (worker, rx) = spawn(
        PendingProbe::collect(&measured_plugin(), &data.0, "test", None),
        &data,
    );
    let message = rx.recv_timeout(Duration::from_secs(10)).unwrap();
    let (started, attempted) = mpsc::channel();
    let path = data.0.clone();
    let edit = thread::spawn(move || {
        let mut account = saved("mock");
        account.credential.access_token = Some("replacement-cli-fixture-key".into());
        started.send(()).unwrap();
        provider_accounts::upsert_account(&path, account).unwrap();
    });
    attempted.recv_timeout(Duration::from_secs(10)).unwrap();
    assert_locked(&account_lock(&data));
    let mut state = dashboard(&data, false);
    apply(message, &mut state, 0, |_| panic!("JSONL is disabled"));
    assert!(worker.join().unwrap());
    edit.join().unwrap();
    assert_eq!(
        provider_accounts::get_account(&data.0, "mock")
            .unwrap()
            .unwrap()
            .credential
            .access_token
            .as_deref(),
        Some("replacement-cli-fixture-key")
    );
    assert_eq!(*state.rings[0].sparkline_values().last().unwrap(), 37);
}

#[test]
fn edits_before_acceptance_reject_measurements_but_renames_and_rotation_accept() {
    let _key = account_test_key();
    for mutation in ["replace", "delete", "unreadable", "rename", "rotate"] {
        let data = TestData::new();
        let mut account = saved("mock");
        provider_accounts::upsert_account(&data.0, account.clone()).unwrap();
        let mut plugin = measured_plugin();
        if mutation == "rotate" {
            plugin.entry_script.push_str(r#";const rotateProbe = globalThis.__openusage_plugin.probe;
                globalThis.__openusage_plugin.probe = ctx => {
                    const output = rotateProbe(ctx);
                    if (!ctx.host.credentials.update(JSON.stringify({accessToken:"rotated-cli-fixture-key"})))
                        throw "Expected rotation";
                    return output;
                };"#);
        }
        let pending = PendingProbe::collect(&plugin, &data.0, "test", None);
        match mutation {
            "replace" => {
                account.credential.access_token = Some("replacement-cli-fixture-key".into());
                provider_accounts::upsert_account(&data.0, account).unwrap();
            }
            "rename" => {
                account.label = "Renamed".into();
                provider_accounts::upsert_account(&data.0, account).unwrap();
            }
            "delete" => {
                provider_accounts::delete_account(&data.0, "mock").unwrap();
            }
            "unreadable" => {
                std::fs::write(provider_accounts::store_path(&data.0), b"broken").unwrap()
            }
            _ => {}
        }
        let (worker, rx) = spawn(pending, &data);
        let message = rx.recv_timeout(Duration::from_secs(10)).unwrap();
        let mut state = dashboard(&data, true);
        let ring_before = state.rings[0].sparkline_values();
        let path = data.0.join("snapshots.jsonl");
        apply(message, &mut state, 0, |record| {
            history::append_jsonl_at(&path, record)
        });
        assert!(worker.join().unwrap());
        let accepted = matches!(mutation, "rename" | "rotate");
        assert_eq!(
            probe_error_message(&state.outputs[0]).is_none(),
            accepted,
            "{mutation}"
        );
        assert_eq!(data.exists(), accepted, "{mutation}");
        assert_eq!(path.exists(), accepted, "{mutation}");
        if accepted {
            assert_eq!(*state.rings[0].sparkline_values().last().unwrap(), 37);
        } else {
            assert_eq!(state.rings[0].sparkline_values(), ring_before);
            assert!(probe_error_message(&state.outputs[0])
                .unwrap()
                .contains("Account setup changed"));
        }
        assert!(!serde_json::to_string(&state.outputs[0])
            .unwrap()
            .contains("cli-fixture-key"));
    }
}

#[test]
fn provider_errors_do_not_append_snapshot_or_sparkline_measurements() {
    let data = TestData::new();
    let pending = PendingProbe::without_history(probe_error_output(
        &history_plugin(),
        "Fixture failure".into(),
    ));
    let (worker, rx) = spawn(pending, &data);
    let message = rx.recv_timeout(Duration::from_secs(10)).unwrap();
    let mut state = dashboard(&data, true);
    let ring_before = state.rings[0].sparkline_values();
    apply(message, &mut state, 0, |_| {
        panic!("errors must not add JSONL")
    });
    assert!(worker.join().unwrap());
    assert_eq!(state.rings[0].sparkline_values(), ring_before);
    assert_eq!(
        probe_error_message(&state.outputs[0]).as_deref(),
        Some("Fixture failure")
    );
    assert!(!data.exists());
}

#[test]
fn snapshot_write_failure_keeps_usage_and_shows_a_friendly_error() {
    let _key = account_test_key();
    let data = TestData::new();
    provider_accounts::upsert_account(&data.0, saved("mock")).unwrap();
    let (worker, rx) = spawn(
        PendingProbe::collect(&measured_plugin(), &data.0, "test", None),
        &data,
    );
    let message = rx.recv_timeout(Duration::from_secs(10)).unwrap();
    let mut state = dashboard(&data, true);
    apply(message, &mut state, 0, |record| {
        history::append_jsonl_at(&data.0, record)
    });
    assert!(worker.join().unwrap());
    assert!(probe_error_message(&state.outputs[0]).is_none());
    assert_eq!(*state.rings[0].sparkline_values().last().unwrap(), 37);
    assert!(state
        .status_msg
        .unwrap()
        .contains("snapshot history couldn't be saved"));
}

#[test]
fn dropping_or_discarding_or_unwinding_a_publication_releases_the_worker() {
    let _key = account_test_key();
    for outcome in ["drop", "receiver", "index", "panic"] {
        let data = TestData::new();
        provider_accounts::upsert_account(&data.0, saved("mock")).unwrap();
        let pending = PendingProbe::collect(&measured_plugin(), &data.0, "test", None);
        let path = data.0.clone();
        let (tx, rx) = mpsc::channel();
        let (queued, ready) = mpsc::channel();
        let (finished, complete) = mpsc::channel();
        let worker = thread::spawn(move || {
            let sent = send(pending, &path, "mock", |message| {
                let sent = tx.send(message).is_ok();
                queued.send(()).unwrap();
                sent
            });
            finished.send(sent).unwrap();
        });
        ready.recv_timeout(Duration::from_secs(10)).unwrap();
        let lock = account_lock(&data);
        assert_locked(&lock);
        if outcome == "receiver" {
            drop(rx);
        } else {
            let message = rx.recv_timeout(Duration::from_secs(10)).unwrap();
            match outcome {
                "index" => apply(message, &mut dashboard(&data, true), 10, |_| {
                    panic!("invalid index")
                }),
                "panic" => assert!(std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    message.publish(|_| panic!("consumer fixture panic"));
                }))
                .is_err()),
                _ => drop(message),
            }
        }
        assert!(complete.recv_timeout(Duration::from_secs(10)).unwrap());
        worker.join().unwrap();
        lock.try_lock().unwrap();
        lock.unlock().unwrap();
        assert!(data.exists(), "admission already saved daily history");
    }
}

#[test]
fn a_failed_send_releases_the_saved_account_guard() {
    let _key = account_test_key();
    let data = TestData::new();
    provider_accounts::upsert_account(&data.0, saved("mock")).unwrap();
    let pending = PendingProbe::collect(&measured_plugin(), &data.0, "test", None);
    let (tx, rx) = mpsc::channel::<Publication>();
    drop(rx);
    assert!(!send(pending, &data.0, "mock", |message| tx
        .send(message)
        .is_ok()));
    account_lock(&data).try_lock().unwrap();
}

#[test]
fn a_publication_worker_panic_returns_a_friendly_error() {
    use std::sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    };
    let data = TestData::new();
    let plugin = history_plugin();
    let pending = PendingProbe::collect(&plugin, &data.0, "test", None);
    let rt = tokio::runtime::Runtime::new().unwrap();
    let (tx, rx) = mpsc::channel();
    let fail_once = Arc::new(AtomicBool::new(true));
    assert!(
        rt.block_on(enqueue(pending, data.0.clone(), plugin, move |message| {
            assert!(
                !fail_once.swap(false, Ordering::SeqCst),
                "publication worker fixture panic"
            );
            tx.send(message).is_ok()
        }))
    );
    let mut state = dashboard(&data, true);
    apply(
        rx.recv_timeout(Duration::from_secs(10)).unwrap(),
        &mut state,
        0,
        |_| panic!("failed publication must not add JSONL"),
    );
    assert!(probe_error_message(&state.outputs[0])
        .unwrap()
        .contains("Try refreshing again"));
    assert_eq!(*state.rings[0].sparkline_values().last().unwrap(), 0);
}

#[test]
fn waiting_for_dashboard_consumption_does_not_block_a_single_thread_executor() {
    let _key = account_test_key();
    let data = TestData::new();
    let plugin = measured_plugin();
    provider_accounts::upsert_account(&data.0, saved("mock")).unwrap();
    let pending = PendingProbe::collect(&plugin, &data.0, "test", None);
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    rt.block_on(async {
        let (tx, rx) = mpsc::channel();
        let task = tokio::spawn(enqueue(pending, data.0.clone(), plugin, move |message| {
            tx.send(message).is_ok()
        }));
        let message =
            tokio::task::spawn_blocking(move || rx.recv_timeout(Duration::from_secs(10)).unwrap())
                .await
                .unwrap();
        let started = Instant::now();
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(started.elapsed() < Duration::from_secs(2));
        assert!(
            !task.is_finished(),
            "the worker must wait for the queued result"
        );
        assert_locked(&account_lock(&data));
        apply(message, &mut dashboard(&data, false), 0, |_| {
            panic!("JSONL is disabled")
        });
        assert!(task.await.unwrap());
    });
}
