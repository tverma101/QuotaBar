//! Saved accounts -> ordinary runtime dispatch -> real Z.ai provider -> result acceptance.

use super::{test_runtime, zai_dispatch_support::*, *};
use crate::limits_export::probe_error_message;
use crate::provider_accounts::{self, ProviderCredential};
use quotabar_engine::http::{HttpError, Request, Response, mock::FnClient};
use quotabar_engine::providers::zai::{QUOTA_URL, SUBSCRIPTION_URL, auth, mapper};
use serde_json::{Value, json};
use serial_test::serial;

fn success() -> Arc<FnClient> {
    Arc::new(FnClient::new(|request| match request.url.as_str() {
        QUOTA_URL => ok(quota()),
        SUBSCRIPTION_URL => ok(json!({"data":[{"productName":"Selected Plan"}]})),
        _ => panic!("unexpected endpoint"),
    }))
}

fn assert_requests(requests: &[Request], expected: &[(&str, &str)]) {
    assert_eq!(requests.len(), expected.len());
    for (request, (url, key)) in requests.iter().zip(expected) {
        assert_eq!(&request.url, url);
        assert_eq!(request.method, "GET");
        assert!(request.body.is_none());
        assert_eq!(request.timeout, Duration::from_secs(15));
        assert!(
            request
                .headers
                .iter()
                .any(|(name, value)| name == "Authorization" && value == &format!("Bearer {key}"))
        );
        assert!(
            request
                .headers
                .iter()
                .any(|(name, value)| name == "Accept" && value == "application/json")
        );
    }
}

fn assert_base_history(output: &PluginOutput, payloads: &[String]) {
    assert!(output.lines.iter().any(
        |line| matches!(line, MetricLine::Progress { label, .. } if label == "Weekend Build")
    ));
    assert_eq!(payloads.len(), 1);
    let history: Value = serde_json::from_str(&payloads[0]).unwrap();
    assert_eq!(history["displayName"], output.display_name);
    assert_eq!(history["source"], "local_logs");
    assert_eq!(history["daily"].as_array().unwrap().len(), 1);
    assert_eq!(history["daily"][0]["totalTokens"], 120);
    assert_eq!(history["daily"][0]["costIncomplete"], true);
}

#[test]
#[serial]
fn saved_aliases_and_warm_machine_history_stay_with_their_selected_accounts() {
    assert_eq!(PROVIDERS, ["hermes", "openrouter", "copilot"]);
    assert!(!serves("zai"));
    let accounts = Accounts::new();
    // Cache admission requires settled filesystem revisions. Establish that state
    // before proving an extra account cannot inherit a base account's warm cache.
    std::thread::sleep(Duration::from_millis(2100));
    let base = accounts.save("zai", Some(BASE));
    let extra = accounts.save_credential(
        "zai:work",
        ProviderCredential {
            session_key: Some(format!(" {EXTRA} ")),
            ..Default::default()
        },
    );
    let http = Arc::new(FnClient::new(|request| {
        let header = &request
            .headers
            .iter()
            .find(|(name, _)| name == "Authorization")
            .unwrap()
            .1;
        match request.url.as_str() {
            QUOTA_URL => ok(quota()),
            SUBSCRIPTION_URL => ok(json!({"data":[{"productName":match header.as_str() {
                "Bearer base-fixture-key" => "Base Plan",
                "Bearer extra-fixture-key" => "Extra Plan",
                _ => panic!("unexpected key"),
            }}]})),
            _ => panic!("unexpected endpoint"),
        }
    }));
    test_runtime::with_engine("zai", accounts.engine(http.clone()), || {
        let mut base_scanned = false;
        for account in [&extra, &extra, &base, &extra, &base] {
            accounts
                .collect(account.clone())
                .accept(|output, payloads| {
                    assert_output(
                        &output,
                        &account.instance_id,
                        &account.label,
                        accounts.path(),
                    );
                    assert!(probe_error_message(&output).is_none());
                    assert!(output.lines.iter().any(
                        |line| matches!(line, MetricLine::Progress { label, used, limit, .. }
                    if label == "Session" && *used == 25.0 && *limit == 100.0)
                    ));
                    if account.instance_id == "zai" {
                        assert_eq!(output.plan.as_deref(), Some("Base Plan"));
                        assert_base_history(&output, &payloads);
                    } else {
                        assert_eq!(output.plan.as_deref(), Some("Extra Plan"));
                        assert_no_machine_data(&output, &payloads);
                    }
                })
                .unwrap();
            if account.instance_id == "zai" {
                base_scanned = true;
                assert!(
                    accounts
                        .path()
                        .join("scanner-cache/zcode-usage.json")
                        .is_file(),
                    "the base cache must be warm before the next extra-account probe"
                );
            } else if !base_scanned {
                assert!(!accounts.path().join("scanner-cache").exists());
            }
        }
    });
    assert!(!serves("zai"));
    assert_requests(
        &http.requests.lock().unwrap(),
        &[
            (QUOTA_URL, EXTRA),
            (SUBSCRIPTION_URL, EXTRA),
            (QUOTA_URL, EXTRA),
            (QUOTA_URL, BASE),
            (SUBSCRIPTION_URL, BASE),
            (QUOTA_URL, EXTRA),
            (SUBSCRIPTION_URL, EXTRA),
            (QUOTA_URL, BASE),
            (SUBSCRIPTION_URL, BASE),
        ],
    );
    accounts.assert_unchanged();
}

#[test]
#[serial]
fn missing_extra_and_wrong_family_make_no_requests_but_base_can_discover_its_local_key() {
    let accounts = Accounts::new();
    let http = success();
    test_runtime::with_engine("zai", accounts.engine(http.clone()), || {
        for credential in [
            ProviderCredential::default(),
            ProviderCredential {
                access_token: Some("   ".into()),
                ..Default::default()
            },
        ] {
            let account = accounts.save_credential("zai:work", credential);
            accounts
                .collect(account.clone())
                .accept(|output, payloads| {
                    assert_eq!(
                        probe_error_message(&output),
                        Some(auth::MISSING_ACCOUNT_KEY_ERROR)
                    );
                    assert_output(&output, "zai:work", "Work", accounts.path());
                    assert_no_machine_data(&output, &payloads);
                })
                .unwrap();
            let mut wrong = account;
            wrong.base_provider_id = "openrouter".into();
            assert!(
                accounts
                    .collect(wrong)
                    .accept(|_, _| panic!("wrong family published"))
                    .is_err()
            );
        }
        assert!(http.requests.lock().unwrap().is_empty());
        assert!(!accounts.path().join("scanner-cache").exists());
        let base = accounts.save("zai", None);
        accounts
            .collect(base)
            .accept(|output, payloads| {
                assert!(probe_error_message(&output).is_none());
                assert_output(&output, "zai", "", accounts.path());
                assert_base_history(&output, &payloads);
            })
            .unwrap();
    });
    assert_requests(
        &http.requests.lock().unwrap(),
        &[(QUOTA_URL, LOCAL), (SUBSCRIPTION_URL, LOCAL)],
    );
    accounts.assert_unchanged();
}

#[test]
#[serial]
fn quota_errors_do_not_borrow_local_credentials_history_or_subscription_cache() {
    for (status, body, expected, sends) in [
        (401, "fixture-response-secret", auth::INVALID_KEY_ERROR, 1),
        (403, "fixture-response-secret", auth::INVALID_KEY_ERROR, 1),
        (
            429,
            "fixture-response-secret",
            "Usage request failed (HTTP 429). Try again later.",
            1,
        ),
        (
            503,
            "fixture-response-secret",
            "Usage request failed (HTTP 503). Try again later.",
            1,
        ),
        (
            200,
            r#"{"success":false,"msg":"No coding plan"}"#,
            mapper::NO_CODING_PLAN_ERROR,
            1,
        ),
        (200, "malformed", mapper::INVALID_RESPONSE_ERROR, 1),
    ] {
        let accounts = Accounts::new();
        let base = accounts.save("zai", Some(BASE));
        let extra = accounts.save("zai:work", Some(EXTRA));
        let http = Arc::new(FnClient::new(move |request| {
            if request
                .headers
                .iter()
                .any(|(_, value)| value == &format!("Bearer {BASE}"))
            {
                return if request.url == QUOTA_URL {
                    ok(quota())
                } else {
                    ok(json!({"data":[{"productName":"Base Plan"}]}))
                };
            }
            Ok(Response {
                status,
                headers: vec![],
                body: body.as_bytes().to_vec(),
            })
        }));
        test_runtime::with_engine("zai", accounts.engine(http.clone()), || {
            accounts
                .collect(base)
                .accept(|output, payloads| assert_base_history(&output, &payloads))
                .unwrap();
            accounts
                .collect(extra)
                .accept(|output, payloads| {
                    assert_eq!(probe_error_message(&output), Some(expected));
                    assert_output(&output, "zai:work", "Work", accounts.path());
                    assert!(output.plan.is_none());
                    assert_eq!(output.lines.len(), 1);
                    assert_no_machine_data(&output, &payloads);
                })
                .unwrap();
        });
        assert_eq!(http.requests.lock().unwrap().len(), 2 + sends);
        accounts.assert_unchanged();
    }
}

#[test]
#[serial]
fn malformed_quota_cannot_seed_the_subscription_cache_for_the_next_refresh() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let accounts = Accounts::new();
    let account = accounts.save("zai:work", Some(EXTRA));
    let quota_sends = AtomicUsize::new(0);
    let http = Arc::new(FnClient::new(move |request| {
        if request.url == QUOTA_URL {
            return if quota_sends.fetch_add(1, Ordering::Relaxed) == 0 {
                Ok(Response {
                    status: 200,
                    headers: vec![],
                    body: b"malformed".to_vec(),
                })
            } else {
                ok(quota())
            };
        }
        let plan = if quota_sends.load(Ordering::Relaxed) == 1 {
            "Poisoned Plan"
        } else {
            "Original Plan"
        };
        ok(json!({"data":[{"productName":plan}]}))
    }));
    test_runtime::with_engine("zai", accounts.engine(http.clone()), || {
        for pass in 0..2 {
            accounts
                .collect(account.clone())
                .accept(|output, payloads| {
                    assert_output(&output, "zai:work", "Work", accounts.path());
                    assert_no_machine_data(&output, &payloads);
                    if pass == 0 {
                        assert_eq!(
                            probe_error_message(&output),
                            Some(mapper::INVALID_RESPONSE_ERROR)
                        );
                        assert!(output.plan.is_none());
                    } else {
                        assert!(probe_error_message(&output).is_none());
                        assert_eq!(output.plan.as_deref(), Some("Original Plan"));
                    }
                })
                .unwrap();
        }
    });
    assert_requests(
        &http.requests.lock().unwrap(),
        &[
            (QUOTA_URL, EXTRA),
            (QUOTA_URL, EXTRA),
            (SUBSCRIPTION_URL, EXTRA),
        ],
    );
    accounts.assert_unchanged();
}

#[test]
#[serial]
fn cancellation_transport_and_subscription_failure_preserve_isolation_and_cleanup() {
    for cancel_after in [Some(1), Some(2), None] {
        let accounts = Accounts::new();
        let account = accounts.save("zai:work", Some(EXTRA));
        let http = Arc::new(FnClient::new(move |request| {
            let sent = if request.url == QUOTA_URL { 1 } else { 2 };
            if cancel_after == Some(sent) {
                assert!(cancel("zai:work"));
            }
            if cancel_after.is_none() {
                Err(HttpError::Transport("fixture-response-secret".into()))
            } else if sent == 1 {
                ok(quota())
            } else {
                ok(json!({"data":[{"productName":"Extra Plan"}]}))
            }
        }));
        test_runtime::with_engine("zai", accounts.engine(http.clone()), || {
            accounts
                .collect(account)
                .accept(|output, payloads| {
                    assert_eq!(
                        probe_error_message(&output),
                        Some(if cancel_after.is_some() {
                            "Refresh cancelled."
                        } else {
                            "Usage request failed. Check your connection."
                        })
                    );
                    assert_output(&output, "zai:work", "Work", accounts.path());
                    assert_no_machine_data(&output, &payloads);
                })
                .unwrap();
        });
        assert_eq!(
            http.requests.lock().unwrap().len(),
            cancel_after.unwrap_or(1)
        );
        assert!(!cancel("zai:work"));
        assert!(!accounts.path().join("scanner-cache").exists());
        accounts.assert_unchanged();
    }

    let accounts = Accounts::new();
    let base = accounts.save("zai", Some(BASE));
    let extra = accounts.save("zai:work", Some(EXTRA));
    let http = Arc::new(FnClient::new(|request| {
        if request.url == QUOTA_URL {
            ok(quota())
        } else if request
            .headers
            .iter()
            .any(|(_, value)| value == &format!("Bearer {BASE}"))
        {
            ok(json!({"data":[{"productName":"Base Plan"}]}))
        } else {
            Err(HttpError::Transport("fixture-response-secret".into()))
        }
    }));
    test_runtime::with_engine("zai", accounts.engine(http.clone()), || {
        accounts
            .collect(base)
            .accept(|output, payloads| assert_base_history(&output, &payloads))
            .unwrap();
        accounts
            .collect(extra)
            .accept(|output, payloads| {
                assert!(probe_error_message(&output).is_none());
                assert!(output.plan.is_none());
                assert_output(&output, "zai:work", "Work", accounts.path());
                assert_no_machine_data(&output, &payloads);
            })
            .unwrap();
    });
    assert_requests(
        &http.requests.lock().unwrap(),
        &[
            (QUOTA_URL, BASE),
            (SUBSCRIPTION_URL, BASE),
            (QUOTA_URL, EXTRA),
            (SUBSCRIPTION_URL, EXTRA),
        ],
    );
    accounts.assert_unchanged();
}

#[test]
#[serial]
fn account_edits_gate_publication_of_both_quota_and_deferred_base_history() {
    for instance in ["zai", "zai:work"] {
        for mutation in ["rename", "replace", "clear", "delete", "unreadable"] {
            let accounts = Accounts::new();
            let account = accounts.save(instance, Some(EXTRA));
            let http = success();
            let pending = test_runtime::with_engine("zai", accounts.engine(http.clone()), || {
                accounts.collect(account)
            });
            let mut saved = provider_accounts::get_account(accounts.path(), instance)
                .unwrap()
                .unwrap();
            match mutation {
                "delete" => {
                    provider_accounts::delete_account(accounts.path(), instance).unwrap();
                }
                "unreadable" => {
                    std::fs::write(provider_accounts::store_path(accounts.path()), "broken")
                        .unwrap();
                }
                _ => {
                    match mutation {
                        "rename" => saved.label = "Renamed".into(),
                        "replace" => {
                            saved.credential.access_token = Some("replacement-fixture-key".into())
                        }
                        "clear" => saved.credential = ProviderCredential::default(),
                        _ => unreachable!(),
                    }
                    provider_accounts::upsert_account(accounts.path(), saved).unwrap();
                }
            }
            let result = pending.accept(|output, payloads| {
                assert_eq!(mutation, "rename", "stale account reached publication");
                assert!(probe_error_message(&output).is_none());
                if instance == "zai" {
                    assert_base_history(&output, &payloads);
                } else {
                    assert_no_machine_data(&output, &payloads);
                }
            });
            assert_eq!(result.is_ok(), mutation == "rename");
            if let Err(output) = result {
                assert!(
                    probe_error_message(&output)
                        .unwrap()
                        .contains("Account setup changed")
                );
                assert!(output.plan.is_none());
                assert_eq!(output.lines.len(), 1);
            }
            assert_requests(
                &http.requests.lock().unwrap(),
                &[(QUOTA_URL, EXTRA), (SUBSCRIPTION_URL, EXTRA)],
            );
            accounts.assert_unchanged();
        }
    }
    // Positive control: absent engine injection, ordinary dispatch actually executes the trap.
    let accounts = Accounts::new();
    let account = accounts.save("zai:work", Some(EXTRA));
    assert!(!serves("zai"));
    accounts
        .collect(account)
        .accept(|output, payloads| {
            assert_eq!(probe_error_message(&output), Some(TRAP));
            assert!(payloads.is_empty());
        })
        .unwrap();
}
