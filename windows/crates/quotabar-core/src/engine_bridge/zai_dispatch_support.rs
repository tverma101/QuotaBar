//! Isolated saved accounts, ZCode sources, pricing and clock for real Z.ai dispatch.

use super::*;
use crate::plugin_engine::{manifest::load_single_plugin, runtime::CollectedProbe};
use crate::provider_accounts::{self, ProviderAccount, ProviderCredential};
use quotabar_engine::http::{HttpClient, HttpError, Response, mock::FnClient};
use quotabar_engine::model::ProviderInfo;
use quotabar_engine::pricing::{PricingStore, StoreConfig};
use quotabar_engine::providers::{
    ProviderRuntime,
    zai::{ZAIProvider, auth, zcode::ZCodeUsageScanner},
};
use serde_json::{Value, json};

pub const BASE: &str = "base-fixture-key";
pub const EXTRA: &str = "extra-fixture-key";
pub const LOCAL: &str = "local-fixture-key";
pub const TRAP: &str = "unexpected Z.ai JavaScript execution";
const NOW: f64 = 1_794_163_892.0;

pub struct Accounts {
    pub dir: tempfile::TempDir,
}

impl Accounts {
    pub fn new() -> Self {
        crate::provider_accounts_crypto::set_test_master_key(Some([41; 32]));
        let dir = tempfile::tempdir().unwrap();
        let data = dir.path();
        std::fs::write(
            data.join("settings.json"),
            r#"{"persistUsageHistory":true}"#,
        )
        .unwrap();
        std::fs::write(data.join("zai.json"), format!(r#"{{"apiKey":"{LOCAL}"}}"#)).unwrap();
        quotabar_engine::sqlite::execute(&data.join("history.sqlite"),
            "CREATE TABLE model_usage (input_tokens INTEGER, output_tokens INTEGER, provider_id TEXT, started_at INTEGER);
             INSERT INTO model_usage VALUES (100, 20, 'account:zai-start-plan', 1794160000000);").unwrap();
        let leveldb = data.join("leveldb");
        std::fs::create_dir(&leveldb).unwrap();
        std::fs::write(leveldb.join("000001.log"),
            "zcode:usage-entitlement:subscription-v2:account:zai-start-plan:[\"hash\",{}]:auth:1\u{0001}{\"cachedAt\":1794163892440,\"snapshot\":{\"quota\":{\"level\":\"Start\",\"limits\":[{\"planId\":\"zcode-v3-start-plan-1106-wk\",\"period\":\"one_time\",\"unit\":500000000,\"usage\":100000000,\"remaining\":400000000,\"nextResetTime\":1794186000000}]}}}").unwrap();
        Self { dir }
    }

    pub fn path(&self) -> &Path {
        self.dir.path()
    }

    pub fn save(&self, instance: &str, key: Option<&str>) -> ProviderAccountContext {
        self.save_credential(
            instance,
            ProviderCredential {
                access_token: key.map(str::to_owned),
                ..Default::default()
            },
        )
    }

    pub fn save_credential(
        &self,
        instance: &str,
        credential: ProviderCredential,
    ) -> ProviderAccountContext {
        provider_accounts::upsert_account(
            self.path(),
            ProviderAccount {
                instance_id: instance.into(),
                base_provider_id: "zai".into(),
                label: if instance == "zai" {
                    String::new()
                } else {
                    "Work".into()
                },
                credential,
                codex_home: None,
            },
        )
        .unwrap();
        self.context(instance)
    }

    pub fn context(&self, instance: &str) -> ProviderAccountContext {
        let saved = provider_accounts::get_account(self.path(), instance)
            .unwrap()
            .unwrap();
        ProviderAccountContext {
            instance_id: saved.instance_id,
            base_provider_id: saved.base_provider_id,
            label: saved.label,
            credential: (!saved.credential.is_empty()).then_some(saved.credential),
            codex_home: saved.codex_home,
            store_path: Some(provider_accounts::store_path(self.path())),
        }
    }

    pub fn engine(&self, http: Arc<dyn HttpClient>) -> Arc<Engine> {
        let mut spec = auth::spec_with_paths(vec![self.path().join("zai.json")]);
        spec.env_names = &[];
        let scanner = ZCodeUsageScanner::new(
            self.path().join("history.sqlite"),
            self.path().join("leveldb"),
        )
        .with_cache_dir(self.path().join("scanner-cache"));
        let pricing = PricingStore::new(StoreConfig {
            http: Arc::new(FnClient::new(|_| panic!("unexpected catalog request"))),
            cache_dir: Some(self.path().join("pricing")),
            now: Arc::new(|| NOW),
            source_urls: HashMap::new(),
            bundled: Arc::new(|_| None),
        });
        let provider = ZAIProvider::new(spec, http, scanner).with_fixture_pricing_store(pricing);
        Arc::new(Engine::new(vec![Arc::new(FixedClock(provider))]))
    }

    pub fn collect(&self, account: ProviderAccountContext) -> CollectedProbe {
        CollectedProbe::collect(
            &plugin(),
            &self.path().to_path_buf(),
            "test",
            Some(account),
            false,
            None,
        )
    }

    pub fn assert_unchanged(&self) {
        assert!(!crate::usage_history::usage_history_db_path(self.path()).exists());
        assert_eq!(
            std::fs::read_to_string(self.path().join("zai.json")).unwrap(),
            format!(r#"{{"apiKey":"{LOCAL}"}}"#)
        );
        assert!(!self.path().join("pricing").exists());
    }
}

impl Drop for Accounts {
    fn drop(&mut self) {
        crate::provider_accounts_crypto::set_test_master_key(None);
    }
}

// Change only the fixture clock; the ordinary runtime still constructs every account/scope field
// and the real provider performs credential resolution, HTTP, caching, mapping and local scanning.
struct FixedClock(ZAIProvider);
impl ProviderRuntime for FixedClock {
    fn info(&self) -> &ProviderInfo {
        self.0.info()
    }
    fn has_local_credentials(&self) -> bool {
        self.0.has_local_credentials()
    }
    fn refresh(&self, context: &RefreshContext) -> ProviderSnapshot {
        let mut context = context.clone();
        context.now = NOW;
        self.0.refresh(&context)
    }
}

pub fn plugin() -> LoadedPlugin {
    let mut plugin =
        load_single_plugin(&Path::new(env!("CARGO_MANIFEST_DIR")).join("../../plugins/zai"))
            .unwrap();
    plugin.entry_script =
        format!(r#"globalThis.__openusage_plugin={{probe(){{throw "{TRAP}";}}}};"#);
    plugin
}

pub fn ok(body: Value) -> Result<Response, HttpError> {
    Ok(Response {
        status: 200,
        headers: vec![],
        body: serde_json::to_vec(&body).unwrap(),
    })
}

pub fn quota() -> Value {
    json!({"data":{"limits":[{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":25}]}})
}

pub fn assert_output(output: &PluginOutput, instance: &str, label: &str, data: &Path) {
    assert_eq!(output.provider_id, instance);
    assert_eq!(
        output.display_name,
        if label.is_empty() {
            "Z.ai".into()
        } else {
            format!("Z.ai ({label})")
        }
    );
    assert_eq!(output.icon_url, plugin().icon_data_url);
    fn contains(value: &Value, text: &str) -> bool {
        match value {
            Value::String(value) => value.contains(text),
            Value::Array(values) => values.iter().any(|value| contains(value, text)),
            Value::Object(values) => values.values().any(|value| contains(value, text)),
            _ => false,
        }
    }
    let value = serde_json::to_value(output).unwrap();
    for forbidden in [
        BASE,
        EXTRA,
        LOCAL,
        "fixture-response-secret",
        TRAP,
        data.to_str().unwrap(),
    ] {
        assert!(
            !contains(&value, forbidden),
            "dispatch output contains a forbidden fixture value"
        );
    }
}

pub fn assert_no_machine_data(output: &PluginOutput, payloads: &[String]) {
    assert!(payloads.is_empty(), "extra account emitted machine history");
    assert_ne!(output.plan.as_deref(), Some("Start Plan"));
    for line in &output.lines {
        let label = match line {
            MetricLine::Text { label, .. }
            | MetricLine::Progress { label, .. }
            | MetricLine::Badge { label, .. }
            | MetricLine::BarChart { label, .. } => label,
        };
        assert!(
            ![
                "Today",
                "Yesterday",
                "Last 30 Days",
                "This Week",
                "This Month",
                "Weekend Build",
            ]
            .contains(&label.as_str())
        );
    }
}
