use super::*;
use tempfile::TempDir;

const NOW: i64 = 1_795_262_400_000;

fn setup(path: &Path, provider: &str, subscription: &str, name: Option<&str>) -> Value {
    execute_at(
        path,
        Command::Add {
            provider_id: provider.into(),
            subscription_id: subscription.into(),
            name: name.map(str::to_owned),
        },
        NOW,
    )
    .unwrap()
}

fn receipt(id: &str, model: &str, finished_ms: i64, duration: i64, output: i64) -> Receipt {
    Receipt {
        response_id: id.into(),
        model: Some(model.into()),
        first_output_ms: finished_ms - duration,
        finished_ms,
        output_tokens: output,
    }
}

fn intake(
    path: &Path,
    provider: &str,
    subscription: &str,
    records: Vec<Receipt>,
) -> Result<Value, String> {
    execute_at(
        path,
        Command::Receive {
            provider_id: provider.into(),
            subscription_id: subscription.into(),
            records,
        },
        NOW,
    )
}

fn window() -> ScanWindow {
    ScanWindow {
        now_ms: NOW,
        today_ms: NOW - 30_000,
        yesterday_ms: NOW - 86_430_000,
        week_ms: NOW - 604_830_000,
        history_ms: None,
    }
}

#[test]
fn subscriptions_bundle_rates_with_provider_and_model_isolation() {
    let tmp = TempDir::new().unwrap();
    let path = location(tmp.path());
    setup(&path, "example", "personal", Some("Example Inference"));
    setup(&path, "example", "team", None);
    setup(&path, "second", "personal", None);
    assert_eq!(setup(&path, "example", "personal", None)["created"], false);
    let listed = execute_at(&path, Command::List, NOW).unwrap();
    assert_eq!(
        listed[0],
        json!({
            "id": "example", "name": "Example Inference", "subscriptions": ["personal", "team"]
        })
    );

    intake(
        &path,
        "example",
        "personal",
        vec![
            receipt("shared-id", "shared-model", NOW, 2_000, 60),
            receipt("previous-day", "second-model", NOW - 60_000, 2_000, 20),
        ],
    )
    .unwrap();
    intake(
        &path,
        "example",
        "team",
        vec![receipt("shared-id", "shared-model", NOW, 4_000, 300)],
    )
    .unwrap();
    intake(
        &path,
        "second",
        "personal",
        vec![receipt("shared-id", "shared-model", NOW, 2_000, 10)],
    )
    .unwrap();

    let rows = scan(&path, window(), &CancelToken::new()).unwrap().unwrap();
    let example = &rows[0];
    let reading = serde_json::to_value(&example.reading).unwrap();
    assert_eq!(
        reading["today"],
        json!({"samples":2,"seconds":6.0,"tokens":360.0})
    );
    assert_eq!(reading["models"]["today"]["shared-model"], reading["today"]);
    assert_eq!(
        reading["models"]["yesterday"]["second-model"]["tokens"],
        20.0
    );
    assert_eq!(reading["models"]["week"]["second-model"]["samples"], 1);
    assert_eq!(
        serde_json::to_value(&example.subscription_readings["team"]).unwrap()["today"]["tokens"],
        300.0
    );
    assert_eq!(
        serde_json::to_value(&rows[1].reading).unwrap()["models"]["today"]["shared-model"]
            ["tokens"],
        10.0
    );
}

#[test]
fn duplicate_receipts_are_idempotent_and_conflicts_roll_back_the_batch() {
    let tmp = TempDir::new().unwrap();
    let path = location(tmp.path());
    assert!(intake(
        &path,
        "example",
        "personal",
        vec![receipt("one", "m", NOW, 1_000, 10)]
    )
    .is_err());
    assert!(!path.exists());
    setup(&path, "example", "personal", None);
    assert!(intake(
        &path,
        "example",
        "unknown",
        vec![receipt("one", "m", NOW, 1_000, 10)]
    )
    .is_err());
    let record = || receipt("one", "m", NOW, 1_000, 10);
    assert_eq!(
        intake(&path, "example", "personal", vec![record(), record()]).unwrap(),
        json!({"recorded": 1, "duplicates": 1})
    );
    let conflict = intake(
        &path,
        "example",
        "personal",
        vec![
            receipt("two", "m", NOW, 1_000, 10),
            receipt("one", "m", NOW, 1_000, 99),
        ],
    );
    assert!(conflict.unwrap_err().contains("different usage"));
    let rows = scan(&path, window(), &CancelToken::new()).unwrap().unwrap();
    assert_eq!(
        serde_json::to_value(&rows[0].reading).unwrap()["today"]["samples"],
        1
    );
}

#[test]
fn intake_rejects_future_and_unsupported_timings_and_payload_fields() {
    assert!(serde_json::from_value::<Receipt>(json!({
        "responseId": "one", "firstOutputMs": 1, "finishedMs": 1000, "outputTokens": 1,
        "prompt": "uncounted"
    }))
    .is_err());
    let tmp = TempDir::new().unwrap();
    let path = location(tmp.path());
    setup(&path, "example", "personal", None);
    for record in [
        receipt("pending", "m", NOW + 1, 1_000, 10),
        receipt("zero-time", "m", NOW, 0, 10),
        receipt("zero-output", "m", NOW, 1_000, 0),
    ] {
        assert!(intake(&path, "example", "personal", vec![record]).is_err());
    }
    let rows = scan(&path, window(), &CancelToken::new()).unwrap().unwrap();
    assert_eq!(
        serde_json::to_value(&rows[0].reading).unwrap()["today"]["samples"],
        0
    );
}

#[test]
fn concurrent_receivers_commit_one_copy_per_subscription() {
    let tmp = TempDir::new().unwrap();
    let path = location(tmp.path());
    setup(&path, "example", "personal", None);
    let results: Vec<_> = std::thread::scope(|scope| {
        (0..4)
            .map(|_| {
                let path = &path;
                scope.spawn(move || {
                    intake(
                        path,
                        "example",
                        "personal",
                        vec![receipt("retry", "m", NOW, 1_000, 99)],
                    )
                    .unwrap()
                })
            })
            .collect::<Vec<_>>()
            .into_iter()
            .map(|worker| worker.join().unwrap())
            .collect()
    });
    assert_eq!(
        results
            .iter()
            .map(|value| value["recorded"].as_u64().unwrap())
            .sum::<u64>(),
        1
    );
    assert_eq!(
        results
            .iter()
            .map(|value| value["duplicates"].as_u64().unwrap())
            .sum::<u64>(),
        3
    );
}
