//! The engine's front door: provider registry, cancellation tracking, and JSON RPC protocol.
//!
//! Requests are `{"method": ..., "params": {...}}`; replies are `{"ok": <result>}` or
//! `{"error": "<message>"}`.

mod batch;
mod dispatch;

use crate::context::{CancelToken, RefreshContext};
use crate::model::ProviderSnapshot;
use crate::providers::{self, ProviderRuntime};
use crate::qlog;
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Instant;

pub struct Engine {
    providers: OnceLock<Vec<Arc<dyn ProviderRuntime>>>,
    in_flight: Mutex<HashMap<u64, CancelToken>>,
    batch_children: Mutex<HashMap<u64, Vec<CancelToken>>>,
}

impl Engine {
    pub fn new(providers: Vec<Arc<dyn ProviderRuntime>>) -> Self {
        Engine {
            providers: OnceLock::from(providers),
            in_flight: Mutex::new(HashMap::new()),
            batch_children: Mutex::new(HashMap::new()),
        }
    }

    /// Built-in providers are created on first use, after the host's startup configure RPC.
    pub fn global() -> &'static Engine {
        static ENGINE: OnceLock<Engine> = OnceLock::new();
        ENGINE.get_or_init(|| Engine {
            providers: OnceLock::new(),
            in_flight: Mutex::new(HashMap::new()),
            batch_children: Mutex::new(HashMap::new()),
        })
    }

    pub fn provider(&self, id: &str) -> Option<Arc<dyn ProviderRuntime>> {
        self.providers().iter().find(|p| p.info().id == id).cloned()
    }

    fn provider_for_card(
        &self,
        id: &str,
        config: Option<&Value>,
    ) -> Option<Arc<dyn ProviderRuntime>> {
        self.provider(id).or_else(|| {
            let (family, _) = id.split_once('@')?;
            if !matches!(family, "claude" | "codex") {
                return None;
            }
            let config = config?;
            let value = |key: &str| {
                config
                    .get(key)?
                    .as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            };
            if value("cardID").or_else(|| value("providerID"))? != id {
                return None;
            }
            // Subscription cards need their own identity to scope credential reads. Codex's
            // explicit history-only mode exits before all auth, quota, and pricing requests.
            let local_history = family == "codex"
                && config.get("historyOnly").and_then(Value::as_bool) == Some(true);
            if !local_history {
                value("expectedIdentityKey")?;
            }
            self.provider(family)
        })
    }

    pub fn providers(&self) -> &[Arc<dyn ProviderRuntime>] {
        self.providers.get_or_init(providers::all)
    }

    pub fn provider_ids(&self) -> Vec<String> {
        self.providers()
            .iter()
            .map(|p| p.info().id.clone())
            .collect()
    }

    pub(crate) fn register_token(&self, request_id: Option<u64>, token: &mut CancelToken) {
        let Some(request_id) = request_id else { return };
        let mut in_flight = self.in_flight.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(existing) = in_flight.get(&request_id) {
            *token = existing.clone();
        } else {
            in_flight.insert(request_id, token.clone());
        }
    }

    pub(crate) fn finish_token(&self, request_id: Option<u64>) {
        if let Some(request_id) = request_id {
            self.in_flight
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&request_id);
        }
    }

    pub(crate) fn register_batch_child(&self, batch_id: Option<u64>, child: &CancelToken) {
        let Some(batch_id) = batch_id else { return };
        self.batch_children
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .entry(batch_id)
            .or_default()
            .push(child.clone());
    }

    pub(crate) fn clear_batch_children(&self, batch_id: Option<u64>) {
        if let Some(batch_id) = batch_id {
            self.batch_children
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&batch_id);
        }
    }

    /// Refresh one provider and return both its snapshot and any observed identity key.
    pub fn refresh_with_identity(
        &self,
        id: &str,
        mut ctx: RefreshContext,
        request_id: Option<u64>,
    ) -> Option<(ProviderSnapshot, Option<String>)> {
        let provider = self.provider_for_card(id, ctx.config.as_ref())?;
        ctx.request_id = request_id;
        self.register_token(request_id, &mut ctx.cancel);
        ctx.cancel.background = ctx.paced;
        let started = Instant::now();
        let snapshot = provider.refresh(&ctx);
        // A provider may finish its last operation just as cancellation arrives. The shared
        // boundary must not publish its result as a completed refresh.
        let snapshot = if ctx.is_cancelled() {
            providers::cancelled_snapshot(provider.info(), &ctx)
        } else {
            snapshot
        };
        self.finish_token(request_id);
        if !ctx.is_cancelled() {
            if let Some(pricing) = crate::pricing::shared_if_initialized() {
                pricing.schedule_discovery_if_queued(ctx.skip_model_catalog_refresh);
            }
        }
        qlog!(
            Debug,
            "engine",
            "refresh {} scope={:?} {} in {}ms",
            id,
            ctx.scope,
            if snapshot.is_error() { "error" } else { "ok" },
            started.elapsed().as_millis()
        );
        let identity = ctx.observed_identity_key();
        Some((snapshot, identity))
    }

    /// Refresh one provider. `request_id` registers the call so [`Engine::cancel`] can stop it.
    pub fn refresh(
        &self,
        id: &str,
        ctx: RefreshContext,
        request_id: Option<u64>,
    ) -> Option<ProviderSnapshot> {
        self.refresh_with_identity(id, ctx, request_id)
            .map(|(snapshot, _)| snapshot)
    }

    /// Cancel an in-flight (or not yet started) refresh or batch. Returns whether it was in flight.
    pub fn cancel(&self, request_id: u64) -> bool {
        let was_present = {
            let mut in_flight = self.in_flight.lock().unwrap_or_else(|e| e.into_inner());
            match in_flight.get(&request_id) {
                Some(token) => {
                    token.cancel();
                    true
                }
                None => {
                    let token = CancelToken::new();
                    token.cancel();
                    in_flight.insert(request_id, token);
                    false
                }
            }
        };
        if let Some(children) = self
            .batch_children
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&request_id)
        {
            for child in children {
                child.cancel();
            }
        }
        was_present
    }

    /// Handle one JSON request and return the JSON reply.
    pub fn call(&self, request: &str) -> String {
        let reply = match serde_json::from_str::<Envelope>(request) {
            Ok(envelope) => dispatch::dispatch(self, &envelope.method, envelope.params),
            Err(error) => Err(format!("malformed request: {error}")),
        };
        match reply {
            Ok(value) => json!({ "ok": value }).to_string(),
            Err(message) => json!({ "error": message }).to_string(),
        }
    }
}

#[derive(Deserialize)]
struct Envelope {
    method: String,
    #[serde(default)]
    params: Value,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::context::Scope;
    use crate::model::{ErrorCategory, ProviderInfo};

    struct Slow {
        info: ProviderInfo,
    }

    impl ProviderRuntime for Slow {
        fn info(&self) -> &ProviderInfo {
            &self.info
        }
        fn has_local_credentials(&self) -> bool {
            true
        }
        fn refresh(&self, ctx: &RefreshContext) -> ProviderSnapshot {
            for _ in 0..200 {
                if ctx.is_cancelled() {
                    return providers::cancelled_snapshot(&self.info, ctx);
                }
                std::thread::sleep(std::time::Duration::from_millis(5));
            }
            ProviderSnapshot::new(&self.info, None, vec![], ctx.now)
        }
    }

    fn engine() -> Arc<Engine> {
        Arc::new(Engine::new(vec![Arc::new(Slow {
            info: ProviderInfo {
                id: "slow".into(),
                display_name: "Slow".into(),
            },
        })]))
    }

    #[test]
    fn cancellation_during_the_final_provider_operation_cannot_publish_success() {
        struct FinishesAfterCancellation(ProviderInfo);
        impl ProviderRuntime for FinishesAfterCancellation {
            fn info(&self) -> &ProviderInfo {
                &self.0
            }
            fn has_local_credentials(&self) -> bool {
                true
            }
            fn refresh(&self, ctx: &RefreshContext) -> ProviderSnapshot {
                ctx.cancel.cancel();
                ProviderSnapshot::new(&self.0, Some("partial".into()), vec![], ctx.now)
            }
        }
        let engine = Engine::new(vec![Arc::new(FinishesAfterCancellation(ProviderInfo {
            id: "finishes".into(),
            display_name: "Finishes".into(),
        }))]);
        let snapshot = engine
            .refresh("finishes", RefreshContext::new(Scope::Full), Some(1))
            .unwrap();
        assert_eq!(snapshot.error_category, Some(ErrorCategory::Cancelled));
        assert!(snapshot.usage_history.is_none());
        assert!(snapshot.plan.is_none());
        assert!(engine.in_flight.lock().unwrap().is_empty());
    }

    #[test]
    fn dispatches_json_requests() {
        let engine = engine();
        let reply: Value = serde_json::from_str(&engine.call(r#"{"method":"providers"}"#)).unwrap();
        assert_eq!(reply["ok"][0]["id"], "slow");
        let reply: Value = serde_json::from_str(
            &engine.call(r#"{"method":"hasLocalCredentials","params":{"providerId":"slow"}}"#),
        )
        .unwrap();
        assert_eq!(reply["ok"], true);
        let reply: Value = serde_json::from_str(
            &engine.call(r#"{"method":"refresh","params":{"providerId":"nope"}}"#),
        )
        .unwrap();
        assert_eq!(reply["error"], "unknown provider: nope");
        let reply: Value = serde_json::from_str(&engine.call("not json")).unwrap();
        assert!(reply["error"]
            .as_str()
            .unwrap()
            .starts_with("malformed request"));
    }

    #[test]
    fn individual_account_requests_use_the_configured_card() {
        struct AccountProvider(ProviderInfo);

        impl ProviderRuntime for AccountProvider {
            fn info(&self) -> &ProviderInfo {
                &self.0
            }

            fn has_local_credentials(&self) -> bool {
                false
            }

            fn has_local_credentials_with_config(&self, config: Option<&Value>) -> bool {
                config
                    .and_then(|value| value.get("expectedIdentityKey"))
                    .and_then(Value::as_str)
                    == Some("work")
            }

            fn refresh(&self, ctx: &RefreshContext) -> ProviderSnapshot {
                let config = ctx.config.as_ref().unwrap();
                ctx.set_observed_identity_key(config["expectedIdentityKey"].as_str().unwrap());
                let info = ProviderInfo {
                    id: config["cardID"].as_str().unwrap().into(),
                    display_name: self.0.display_name.clone(),
                };
                ProviderSnapshot::new(&info, None, vec![], ctx.now)
            }
        }

        let engine = Engine::new(vec![
            Arc::new(AccountProvider(ProviderInfo {
                id: "claude".into(),
                display_name: "Claude".into(),
            })),
            Arc::new(AccountProvider(ProviderInfo {
                id: "codex".into(),
                display_name: "Codex".into(),
            })),
        ]);
        let call = |method: &str, params: Value| -> Value {
            let request = json!({ "method": method, "params": params });
            serde_json::from_str(&engine.call(&request.to_string())).unwrap()
        };

        for (id, display_name) in [("claude@12345678", "Claude"), ("codex@12345678", "Codex")] {
            let params = json!({
                "providerId": id,
                "includeIdentity": true,
                "config": { "cardID": id, "expectedIdentityKey": "work" }
            });
            assert_eq!(call("hasLocalCredentials", params.clone())["ok"], true);
            let reply = call("refresh", params);
            let snapshot: ProviderSnapshot =
                serde_json::from_value(reply["ok"]["snapshot"].clone()).unwrap();
            assert_eq!(snapshot.provider_id, id);
            assert_eq!(snapshot.display_name, display_name);
            assert_eq!(reply["ok"]["identityKey"], "work");

            for config in [
                Value::Null,
                json!({ "cardID": id }),
                json!({ "cardID": "another@12345678", "expectedIdentityKey": "work" }),
            ] {
                let params = json!({ "providerId": id, "config": config });
                let expected = format!("unknown provider: {id}");
                assert_eq!(call("refresh", params.clone())["error"], expected);
                assert_eq!(call("hasLocalCredentials", params)["error"], expected);
            }
        }
    }

    #[test]
    fn codex_history_cards_route_without_a_subscription_identity() {
        let temp = tempfile::tempdir().unwrap();
        let sessions = temp.path().join("history/sessions");
        std::fs::create_dir_all(&sessions).unwrap();
        let http = crate::http::mock::MockClient::new(Vec::new());
        let engine = Engine::new(vec![Arc::new(providers::codex::CodexProvider::new(
            http.clone(),
            temp.path().to_owned(),
        ))]);
        let id = "codex@1234abcd";
        let config =
            json!({"cardID":id,"historyOnly":true,"logHomes":[temp.path().join("history")]});
        let call = |method: &str, config: Value| -> Value {
            serde_json::from_str(
                &engine.call(
                    &json!({"method":method,"params":{
                        "providerId":id,"includeIdentity":true,"config":config
                    }})
                    .to_string(),
                ),
            )
            .unwrap()
        };
        assert_eq!(call("hasLocalCredentials", config.clone())["ok"], true);
        let reply = call("refresh", config.clone());
        assert_eq!(reply["ok"]["snapshot"]["providerID"], id);
        assert!(reply["ok"]["identityKey"].is_null());
        assert!(reply["ok"]["snapshot"]["usageHistory"].is_object());
        assert!(http.requests.lock().unwrap().is_empty());
        for invalid in [
            json!({"cardID":id,"historyOnly":false}),
            json!({"cardID":id,"historyOnly":"true"}),
            json!({"cardID":"codex@other","historyOnly":true}),
        ] {
            assert_eq!(
                call("refresh", invalid)["error"],
                format!("unknown provider: {id}")
            );
        }
    }

    #[test]
    fn cancel_stops_an_in_flight_refresh() {
        let engine = engine();
        let worker = {
            let engine = engine.clone();
            std::thread::spawn(move || {
                engine.call(
                    r#"{"method":"refresh","params":{"providerId":"slow","requestId":7,"now":5}}"#,
                )
            })
        };
        std::thread::sleep(std::time::Duration::from_millis(30));
        assert!(engine.cancel(7));
        let reply: Value = serde_json::from_str(&worker.join().unwrap()).unwrap();
        assert_eq!(reply["ok"]["errorCategory"], "cancelled");
        assert_eq!(reply["ok"]["refreshedAt"], 5.0);
    }

    #[test]
    fn cancel_before_start_still_cancels() {
        let engine = engine();
        assert!(!engine.cancel(9));
        let ctx = RefreshContext::new(Scope::Full);
        let snapshot = engine.refresh("slow", ctx, Some(9)).unwrap();
        assert_eq!(snapshot.error_category, Some(ErrorCategory::Cancelled));
    }
}
