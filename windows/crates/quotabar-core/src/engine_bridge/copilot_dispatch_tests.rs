//! Saved accounts -> ordinary runtime dispatch -> real Copilot provider -> result acceptance.

use super::{fixture_support::presentation, test_runtime, *};
use crate::limits_export::probe_error_message;
use crate::plugin_engine::{manifest::load_single_plugin, runtime::CollectedProbe};
use crate::provider_accounts::{self, ProviderAccount, ProviderCredential};
use quotabar_engine::http::{HttpClient, HttpError, Request, Response, mock::FnClient};
use quotabar_engine::providers::copilot::{
    CopilotProvider,
    auth::{self, CopilotAuthStore},
    client::USAGE_URL,
    fixture_support as fixtures,
    org::FileOrgStateStore,
};

use serial_test::serial;
use std::collections::HashMap;
use std::sync::atomic::{AtomicUsize, Ordering};

const BASE_TOKEN: &str = "base-fixture-token";
const EXTRA_TOKEN: &str = "extra-fixture-token";
const SCRIPT_TRAP: &str = "unexpected Copilot JavaScript execution";

struct Accounts {
    dir: tempfile::TempDir,
}

impl Accounts {
    fn new() -> Self {
        crate::provider_accounts_crypto::set_test_master_key(Some([42; 32]));
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join("settings.json"),
            r#"{"persistUsageHistory":true}"#,
        )
        .unwrap();
        Self { dir }
    }

    fn save(&self, instance: &str, token: Option<&str>) -> ProviderAccountContext {
        provider_accounts::upsert_account(
            self.path(),
            ProviderAccount {
                instance_id: instance.into(),
                base_provider_id: "copilot".into(),
                label: if instance == "copilot" {
                    String::new()
                } else {
                    "Work".into()
                },
                credential: ProviderCredential {
                    access_token: token.map(str::to_owned),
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
        self.engine_with_org_state(http, "org_state.json")
    }

    fn engine_with_org_state(&self, http: Arc<dyn HttpClient>, state: &str) -> Arc<Engine> {
        let store = CopilotAuthStore {
            editor_paths: Vec::new(),
            gh_hosts_paths: Vec::new(),
            require_gh_account: false,
            windows_discovery: false,
            state_path: None,
        };
        Arc::new(Engine::new(vec![Arc::new(CopilotProvider::new(
            store,
            http,
            Arc::new(FileOrgStateStore::at(self.path().join(state))),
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

    fn assert_no_history_or_store_changes(&self) {
        assert!(!crate::usage_history::usage_history_db_path(self.path()).exists());
        for token in [BASE_TOKEN, EXTRA_TOKEN] {
            assert!(
                !String::from_utf8_lossy(
                    &std::fs::read(provider_accounts::store_path(self.path())).unwrap_or_default()
                )
                .contains(token)
            );
        }
    }
}

impl Drop for Accounts {
    fn drop(&mut self) {
        crate::provider_accounts_crypto::set_test_master_key(None);
    }
}

fn plugin() -> LoadedPlugin {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../plugins/copilot");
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
    let value = serde_json::to_value(output).unwrap();
    for forbidden in [
        "base-fixture-token",
        "extra-fixture-token",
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

fn scripted_http(case: &fixtures::Case, seen: Arc<Mutex<Vec<(String, String)>>>) -> Arc<FnClient> {
    let map: HashMap<String, fixtures::FixtureResponse> = case
        .responses
        .iter()
        .map(|response| (response.url.clone(), response.clone()))
        .collect();
    Arc::new(FnClient::new(move |request: &Request| {
        let headers = request
            .headers
            .iter()
            .find(|(name, _)| name == "Authorization")
            .map(|(_, value)| value.clone())
            .unwrap_or_default();
        seen.lock().unwrap().push((request.url.clone(), headers));
        let Some(fixture) = map.get(&request.url) else {
            panic!("unexpected fixture URL {}", request.url);
        };
        Ok(Response {
            status: fixture.status,
            headers: fixture
                .headers
                .iter()
                .map(|(name, value)| (name.clone(), value.clone()))
                .collect(),
            body: fixture.body_text.as_bytes().to_vec(),
        })
    }))
}

#[test]
#[serial]
fn every_fixture_runs_through_saved_account_runtime_dispatch_twice() {
    assert_eq!(PROVIDERS, ["hermes", "openrouter", "copilot", "zai"]);
    assert!(!serves("copilot"));
    let accounts = Accounts::new();
    let base = accounts.save("copilot", Some(BASE_TOKEN));
    let extra = accounts.save("copilot:work", Some(EXTRA_TOKEN));
    for case in fixtures::cases() {
        let seen = Arc::new(Mutex::new(Vec::new()));
        let http = scripted_http(&case, seen.clone());
        let engine = accounts
            .engine_with_org_state(http, &format!("org-state-{}/org_state.json", case.name));
        test_runtime::with_engine("copilot", engine, || {
            for _ in 0..2 {
                for (account, name) in [(&base, "Copilot"), (&extra, "Copilot (Work)")] {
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
                            assert!(payloads.is_empty(), "Copilot emitted machine history");
                        })
                        .unwrap();
                }
            }
        });
        assert!(!serves("copilot"));
        let requests = seen.lock().unwrap().clone();
        for (key, expected) in [
            (BASE_TOKEN, "token base-fixture-token"),
            (EXTRA_TOKEN, "token extra-fixture-token"),
        ] {
            assert_eq!(
                requests
                    .iter()
                    .filter(|(url, auth)| url == USAGE_URL && auth == expected)
                    .count(),
                2,
                "{} {key} usage requests",
                case.name
            );
        }
        assert!(
            requests.iter().all(|(_, auth)| {
                auth == "token base-fixture-token" || auth == "token extra-fixture-token"
            }),
            "{} request used another key",
            case.name
        );
        accounts.assert_no_history_or_store_changes();
    }
}

#[test]
#[serial]
fn missing_extra_and_wrong_family_make_no_requests() {
    let accounts = Accounts::new();
    let extra = accounts.save("copilot:work", None);
    let seen = Arc::new(Mutex::new(Vec::new()));
    let seen_c = seen.clone();
    let http = Arc::new(FnClient::new(move |_: &Request| {
        seen_c.lock().unwrap().push("request".to_string());
        Ok(Response {
            status: 200,
            headers: Vec::new(),
            body: vec![],
        })
    }));
    test_runtime::with_engine("copilot", accounts.engine(http), || {
        accounts
            .collect(extra.clone())
            .accept(|output, payloads| {
                assert_eq!(
                    probe_error_message(&output),
                    Some(auth::SAVED_TOKEN_MISSING_MSG)
                );
                assert_identity_and_redaction(
                    &output,
                    "copilot:work",
                    "Copilot (Work)",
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
    assert!(seen.lock().unwrap().is_empty());
    accounts.assert_no_history_or_store_changes();
}

#[test]
#[serial]
fn cancellation_and_transport_failure_stay_engine_errors_without_history() {
    let accounts = Accounts::new();
    let account = accounts.save("copilot:work", Some(EXTRA_TOKEN));
    for cancel_after in [Some(1), None] {
        let sends = Arc::new(AtomicUsize::new(0));
        let sends_c = sends.clone();
        let http = Arc::new(FnClient::new(move |_| {
            let sent = sends_c.fetch_add(1, Ordering::Relaxed) + 1;
            if cancel_after == Some(sent) {
                assert!(cancel("copilot:work"));
            }
            if cancel_after.is_some() {
                Ok(Response {
                    status: 200,
                    headers: Vec::new(),
                    body: br#"{"copilot_plan":"pro","quota_snapshots":{"premium_interactions":{"entitlement":100,"remaining":50,"percent_remaining":50}}}"#.to_vec(),
                })
            } else {
                Err(HttpError::Transport("fixture-response-secret".into()))
            }
        }));
        test_runtime::with_engine("copilot", accounts.engine(http), || {
            accounts
                .collect(account.clone())
                .accept(|output, payloads| {
                    assert_eq!(
                        probe_error_message(&output),
                        Some(if cancel_after.is_some() {
                            "Refresh cancelled."
                        } else {
                            "Couldn't reach GitHub. Check your connection."
                        })
                    );
                    assert_identity_and_redaction(
                        &output,
                        "copilot:work",
                        "Copilot (Work)",
                        accounts.path(),
                    );
                    assert!(output.plan.is_none());
                    assert_eq!(output.lines.len(), 1);
                    assert!(payloads.is_empty());
                })
                .unwrap();
        });
        assert_eq!(sends.load(Ordering::Relaxed), 1);
        assert!(!cancel("copilot:work"));
        accounts.assert_no_history_or_store_changes();
    }
}

#[test]
#[serial]
fn engine_results_still_require_account_acceptance_and_the_script_trap_is_effective() {
    let accounts = Accounts::new();
    let case = fixtures::cases().remove(0);
    for mutation in ["rename", "replace", "clear", "delete", "unreadable"] {
        let account = accounts.save("copilot:work", Some(EXTRA_TOKEN));
        let seen = Arc::new(Mutex::new(Vec::new()));
        let collected = test_runtime::with_engine(
            "copilot",
            accounts.engine(scripted_http(&case, seen)),
            || accounts.collect(account),
        );
        let mut stored = provider_accounts::get_account(accounts.path(), "copilot:work")
            .unwrap()
            .unwrap();
        match mutation {
            "delete" => provider_accounts::delete_account(accounts.path(), "copilot:work").unwrap(),
            "unreadable" => {
                std::fs::write(provider_accounts::store_path(accounts.path()), "broken").unwrap()
            }
            _ => {
                match mutation {
                    "rename" => stored.label = "Renamed".into(),
                    "replace" => {
                        stored.credential.access_token = Some("replacement-fixture-token".into())
                    }
                    "clear" => stored.credential = ProviderCredential::default(),
                    _ => unreachable!(),
                }
                provider_accounts::upsert_account(accounts.path(), stored).unwrap();
            }
        }
        let result = collected.accept(|output, payloads| {
            assert!(probe_error_message(&output).is_none());
            assert!(payloads.is_empty());
        });
        assert_eq!(result.is_ok(), mutation == "rename", "{mutation}");
        if let Err(output) = result {
            assert!(
                probe_error_message(&output)
                    .unwrap()
                    .contains("Account setup changed")
            );
            assert!(output.plan.is_none());
            assert_eq!(output.lines.len(), 1);
        }
        accounts.assert_no_history_or_store_changes();
    }
    // Positive control: absent engine injection, ordinary dispatch runs the JS trap.
    std::fs::remove_file(provider_accounts::store_path(accounts.path())).unwrap();
    let account = accounts.save("copilot:work", Some(EXTRA_TOKEN));
    assert!(!serves("copilot"));
    accounts
        .collect(account)
        .accept(|output, payloads| {
            assert_eq!(probe_error_message(&output), Some(SCRIPT_TRAP));
            assert!(payloads.is_empty());
        })
        .unwrap();
}
