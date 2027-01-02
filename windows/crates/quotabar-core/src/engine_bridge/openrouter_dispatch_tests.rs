//! Exercise saved accounts -> runtime dispatch -> bridge -> real OpenRouter provider -> acceptance.

use super::{fixture_support::presentation, test_runtime, *};
use crate::limits_export::probe_error_message;
use crate::plugin_engine::{manifest::load_single_plugin, runtime::CollectedProbe};
use crate::provider_accounts::{self, ProviderAccount, ProviderCredential};
use quotabar_engine::http::{
    HttpClient, HttpError, Request,
    mock::{FnClient, MockClient},
};
use quotabar_engine::providers::openrouter::{
    CREDITS_URL, KEY_URL, OpenRouterProvider, auth, fixture_support as fixtures,
};
use serial_test::serial;
use std::sync::atomic::{AtomicUsize, Ordering};

const BASE_KEY: &str = "base-fixture-key";
const EXTRA_KEY: &str = "extra-fixture-key";
const LOCAL_KEY: &str = "local-fixture-key";
const SCRIPT_TRAP: &str = "unexpected OpenRouter JavaScript execution";

struct Accounts {
    dir: tempfile::TempDir,
}

impl Accounts {
    fn new() -> Self {
        crate::provider_accounts_crypto::set_test_master_key(Some([40; 32]));
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join("settings.json"),
            r#"{"persistUsageHistory":true}"#,
        )
        .unwrap();
        std::fs::write(
            dir.path().join("openrouter.json"),
            format!(r#"{{"apiKey":"{LOCAL_KEY}"}}"#),
        )
        .unwrap();
        Self { dir }
    }

    fn save(&self, instance: &str, key: Option<&str>) -> ProviderAccountContext {
        provider_accounts::upsert_account(
            self.path(),
            ProviderAccount {
                instance_id: instance.into(),
                base_provider_id: "openrouter".into(),
                label: if instance == "openrouter" {
                    String::new()
                } else {
                    "Work".into()
                },
                credential: ProviderCredential {
                    access_token: key.map(str::to_owned),
                    ..Default::default()
                },
                codex_home: None,
            },
        )
        .unwrap();
        self.context(instance)
    }

    fn context(&self, instance: &str) -> ProviderAccountContext {
        let stored = provider_accounts::get_account(self.path(), instance)
            .unwrap()
            .unwrap();
        ProviderAccountContext {
            instance_id: stored.instance_id,
            base_provider_id: stored.base_provider_id,
            label: stored.label,
            credential: (!stored.credential.is_empty()).then_some(stored.credential),
            codex_home: stored.codex_home,
            store_path: Some(provider_accounts::store_path(self.path())),
        }
    }

    fn path(&self) -> &Path {
        self.dir.path()
    }

    fn engine(&self, http: Arc<dyn HttpClient>) -> Arc<Engine> {
        let mut spec = auth::spec_with_paths(vec![self.path().join("openrouter.json")]);
        // Never inspect the test runner's real environment, even if a binding regresses.
        spec.env_names = &[];
        Arc::new(Engine::new(vec![Arc::new(OpenRouterProvider::new(
            spec, http,
        ))]))
    }

    fn collect(&self, account: ProviderAccountContext) -> CollectedProbe {
        CollectedProbe::collect(
            &plugin(),
            &self.path().to_path_buf(),
            "test",
            Some(account),
            false,
            None,
        )
    }

    fn assert_no_history_or_local_key_changes(&self) {
        assert!(!crate::usage_history::usage_history_db_path(self.path()).exists());
        assert_eq!(
            std::fs::read_to_string(self.path().join("openrouter.json")).unwrap(),
            format!(r#"{{"apiKey":"{LOCAL_KEY}"}}"#)
        );
    }
}

impl Drop for Accounts {
    fn drop(&mut self) {
        crate::provider_accounts_crypto::set_test_master_key(None);
    }
}

fn plugin() -> LoadedPlugin {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../plugins/openrouter");
    let mut plugin = load_single_plugin(&path).unwrap();
    plugin.entry_script =
        format!(r#"globalThis.__openusage_plugin={{probe(){{throw "{SCRIPT_TRAP}";}}}};"#);
    plugin
}

fn assert_identity_and_redaction(output: &PluginOutput, instance: &str, name: &str, data: &Path) {
    assert_eq!(output.provider_id, instance);
    assert_eq!(output.display_name, name);
    assert_eq!(output.icon_url, plugin().icon_data_url);
    fn contains(value: &serde_json::Value, text: &str) -> bool {
        match value {
            serde_json::Value::String(value) => value.contains(text),
            serde_json::Value::Array(values) => values.iter().any(|value| contains(value, text)),
            serde_json::Value::Object(values) => values.values().any(|value| contains(value, text)),
            _ => false,
        }
    }
    // Inspect decoded strings so Windows path separators cannot evade the assertion as JSON escapes.
    let value = serde_json::to_value(output).unwrap();
    for forbidden in [
        BASE_KEY,
        EXTRA_KEY,
        LOCAL_KEY,
        "fixture-response-secret",
        SCRIPT_TRAP,
        data.to_str().unwrap(),
    ] {
        assert!(
            !contains(&value, forbidden),
            "dispatch output contains a forbidden fixture value"
        );
    }
}

fn assert_requests(requests: &[Request], keys: &[&str]) {
    assert_eq!(requests.len(), keys.len() * 2);
    for (index, request) in requests.iter().enumerate() {
        assert_eq!(
            request.url,
            if index % 2 == 0 { CREDITS_URL } else { KEY_URL }
        );
        assert_eq!(request.method, "GET");
        assert!(request.body.is_none());
        assert_eq!(request.timeout, Duration::from_secs(15));
        assert!(
            request
                .headers
                .iter()
                .any(|(name, value)| name == "Authorization"
                    && value == &format!("Bearer {}", keys[index / 2]))
        );
    }
}

#[test]
#[serial]
fn every_fixture_runs_through_saved_account_runtime_dispatch_twice() {
    assert_eq!(PROVIDERS, ["hermes", "openrouter", "copilot", "zai"]);
    assert!(!serves("openrouter"));
    let accounts = Accounts::new();
    let base = accounts.save("openrouter", Some(BASE_KEY));
    let extra = accounts.save("openrouter:work", Some(EXTRA_KEY));
    for case in fixtures::cases() {
        let http = MockClient::new(
            (0..4)
                .flat_map(|_| [&case.credits, &case.key])
                .map(|endpoint| MockClient::json(endpoint.status, &endpoint.body_text))
                .collect(),
        );
        test_runtime::with_engine("openrouter", accounts.engine(http.clone()), || {
            for _ in 0..2 {
                for (account, name) in [(&base, "OpenRouter"), (&extra, "OpenRouter (Work)")] {
                    accounts
                        .collect(account.clone())
                        .accept(|output, payloads| {
                            assert_identity_and_redaction(
                                &output,
                                &account.instance_id,
                                name,
                                accounts.path(),
                            );
                            fixtures::assert_matches(
                                &case.name,
                                "saved account runtime dispatch",
                                &presentation(&output),
                                &case.presentation,
                            );
                            assert!(payloads.is_empty(), "OpenRouter emitted machine history");
                        })
                        .unwrap();
                }
            }
        });
        assert!(!serves("openrouter"));
        assert_requests(
            &http.requests.lock().unwrap(),
            &[BASE_KEY, EXTRA_KEY, BASE_KEY, EXTRA_KEY],
        );
        assert!(http.responses.lock().unwrap().is_empty());
        accounts.assert_no_history_or_local_key_changes();
    }
}

#[test]
#[serial]
fn missing_extra_and_wrong_family_cannot_borrow_local_key_but_unconfigured_base_can() {
    let accounts = Accounts::new();
    let extra = accounts.save("openrouter:work", None);
    let http = MockClient::new(vec![]);
    test_runtime::with_engine("openrouter", accounts.engine(http.clone()), || {
        accounts
            .collect(extra.clone())
            .accept(|output, payloads| {
                assert_eq!(
                    probe_error_message(&output),
                    Some(auth::MISSING_ACCOUNT_KEY_ERROR)
                );
                assert_identity_and_redaction(
                    &output,
                    "openrouter:work",
                    "OpenRouter (Work)",
                    accounts.path(),
                );
                assert!(payloads.is_empty());
            })
            .unwrap();
        let mut wrong_family = extra;
        wrong_family.base_provider_id = "zai".into();
        assert!(
            accounts
                .collect(wrong_family)
                .accept(|_, _| panic!("wrong family accepted"))
                .is_err()
        );
    });
    assert!(http.requests.lock().unwrap().is_empty());

    let case = fixtures::cases().remove(0);
    let http = MockClient::new(vec![
        MockClient::json(case.credits.status, &case.credits.body_text),
        MockClient::json(case.key.status, &case.key.body_text),
    ]);
    let base = accounts.save("openrouter", None);
    test_runtime::with_engine("openrouter", accounts.engine(http.clone()), || {
        accounts
            .collect(base)
            .accept(|output, payloads| {
                assert!(probe_error_message(&output).is_none());
                assert_identity_and_redaction(&output, "openrouter", "OpenRouter", accounts.path());
                assert!(payloads.is_empty());
            })
            .unwrap();
    });
    assert_requests(&http.requests.lock().unwrap(), &[LOCAL_KEY]);
    accounts.assert_no_history_or_local_key_changes();
}

#[test]
#[serial]
fn cancellation_and_transport_failure_stay_errors_without_plugin_fallback_or_history() {
    let accounts = Accounts::new();
    let account = accounts.save("openrouter:work", Some(EXTRA_KEY));
    for cancel_after in [Some(1), Some(2), None] {
        let sends = AtomicUsize::new(0);
        let http = Arc::new(FnClient::new(move |_| {
            let sent = sends.fetch_add(1, Ordering::Relaxed) + 1;
            if cancel_after == Some(sent) {
                assert!(cancel("openrouter:work"));
            }
            if cancel_after.is_some() {
                MockClient::json(200, r#"{"data":{"total_credits":100,"total_usage":25}}"#)
            } else {
                Err(HttpError::Transport("fixture-response-secret".into()))
            }
        }));
        test_runtime::with_engine("openrouter", accounts.engine(http.clone()), || {
            accounts
                .collect(account.clone())
                .accept(|output, payloads| {
                    assert_eq!(
                        probe_error_message(&output),
                        Some(if cancel_after.is_some() {
                            "Refresh cancelled."
                        } else {
                            "Couldn't reach OpenRouter. Check your connection."
                        })
                    );
                    assert_identity_and_redaction(
                        &output,
                        "openrouter:work",
                        "OpenRouter (Work)",
                        accounts.path(),
                    );
                    assert!(output.plan.is_none());
                    assert_eq!(output.lines.len(), 1);
                    assert!(payloads.is_empty());
                })
                .unwrap();
        });
        assert_eq!(
            http.requests.lock().unwrap().len(),
            cancel_after.unwrap_or(2)
        );
        assert!(
            !cancel("openrouter:work"),
            "completed request retained cancellation state"
        );
        accounts.assert_no_history_or_local_key_changes();
    }
}

#[test]
#[serial]
fn engine_results_still_require_account_acceptance_and_the_script_trap_is_effective() {
    let accounts = Accounts::new();
    for mutation in ["rename", "replace", "delete", "unreadable"] {
        let account = accounts.save("openrouter:work", Some(EXTRA_KEY));
        let case = fixtures::cases().remove(0);
        let http = MockClient::new(vec![
            MockClient::json(case.credits.status, &case.credits.body_text),
            MockClient::json(case.key.status, &case.key.body_text),
        ]);
        let collected =
            test_runtime::with_engine("openrouter", accounts.engine(http.clone()), || {
                accounts.collect(account)
            });
        let mut stored = provider_accounts::get_account(accounts.path(), "openrouter:work")
            .unwrap()
            .unwrap();
        match mutation {
            "delete" => {
                provider_accounts::delete_account(accounts.path(), "openrouter:work").unwrap()
            }
            "unreadable" => {
                std::fs::write(provider_accounts::store_path(accounts.path()), "broken").unwrap()
            }
            _ => {
                if mutation == "rename" {
                    stored.label = "Renamed".into();
                } else {
                    stored.credential.access_token = Some("replacement-fixture-key".into());
                }
                provider_accounts::upsert_account(accounts.path(), stored).unwrap();
            }
        }
        let result = collected.accept(|output, payloads| {
            assert!(probe_error_message(&output).is_none());
            assert!(payloads.is_empty());
        });
        assert_eq!(result.is_ok(), mutation == "rename", "{mutation}");
        assert_requests(&http.requests.lock().unwrap(), &[EXTRA_KEY]);
        accounts.assert_no_history_or_local_key_changes();
    }
    // Positive control: the same plugin runs, and visibly fails, without engine injection.
    std::fs::remove_file(provider_accounts::store_path(accounts.path())).unwrap();
    let account = accounts.save("openrouter:work", Some(EXTRA_KEY));
    assert!(!serves("openrouter"));
    accounts
        .collect(account)
        .accept(|output, payloads| {
            assert_eq!(probe_error_message(&output), Some(SCRIPT_TRAP));
            assert!(payloads.is_empty());
        })
        .unwrap();
}
