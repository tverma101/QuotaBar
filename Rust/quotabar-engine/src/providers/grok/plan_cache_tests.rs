use super::*;
use crate::context::Scope;
use crate::http::{mock::FnClient, Request, Response};
use serde_json::json;

#[test]
fn plan_cache_does_not_cross_logins_in_the_same_auth_entry() {
    for outcome in ["success", "http_failure", "transport_failure"] {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("auth.json");
        let save_login = |token: &str| {
            std::fs::write(
                &path,
                serde_json::to_vec(&json!({
                    "https://auth.x.ai::client": {
                        "key": token,
                        "expires_at": "2030-01-01T00:00:00.000Z",
                        // Optional ID tokens can survive access-token rotation. Neither
                        // an absent subject nor an unchanged ID token proves ownership.
                        "id_token": "retained-opaque-id-token"
                    }
                }))
                .unwrap(),
            )
            .unwrap();
        };
        save_login("account-a-token");
        let requests = Arc::new(Mutex::new(Vec::new()));
        let recorded = requests.clone();
        let http = Arc::new(FnClient::new(move |request: &Request| {
            let authorization = request
                .headers
                .iter()
                .find(|(name, _)| name == "Authorization")
                .map(|(_, value)| value.clone())
                .unwrap();
            recorded
                .lock()
                .unwrap()
                .push((request.url.clone(), authorization.clone()));
            let body = if request.url == client::CREDITS_CONFIG_URL {
                json!({"config": {
                    "creditUsagePercent": 12,
                    "currentPeriod": {
                        "type": mapper::WEEKLY_PERIOD_TYPE,
                        "start": "2026-02-01T00:00:00Z",
                        "end": "2026-02-08T00:00:00Z"
                    }
                }})
            } else {
                assert_eq!(request.url, client::SETTINGS_URL);
                if authorization == "Bearer account-b-token" {
                    match outcome {
                        "http_failure" => {
                            return Ok(Response {
                                status: 500,
                                headers: vec![],
                                body: vec![],
                            });
                        }
                        "transport_failure" => {
                            return Err(HttpError::Transport("synthetic failure".into()));
                        }
                        _ => {}
                    }
                    json!({"subscription_tier_display": "Account B Plan"})
                } else {
                    assert_eq!(authorization, "Bearer account-a-token");
                    json!({"subscription_tier_display": "Account A Plan"})
                }
            };
            Ok(Response {
                status: 200,
                headers: vec![],
                body: serde_json::to_vec(&body).unwrap(),
            })
        }));
        let provider = GrokProvider::new(
            GrokAuthStore::at(path.clone()),
            http,
            GrokLogUsageScanner::new(root.path().to_path_buf(), Arc::new(|_| None), None),
        );
        let mut context = RefreshContext::new(Scope::PanelMeters);
        context.now = time::parse_iso8601("2026-02-02T01:00:00Z").unwrap();
        let first = provider.refresh(&context);
        assert_eq!(first.error_category, None);
        assert_eq!(first.plan.as_deref(), Some("Account A Plan"));
        context.now += 60.0;
        assert_eq!(provider.refresh(&context).plan, first.plan);
        assert_eq!(
            requests.lock().unwrap().len(),
            3,
            "same login reuses its plan"
        );

        save_login("account-b-token");
        context.now += 60.0;
        let second = provider.refresh(&context);
        assert_eq!(second.error_category, None);
        assert_eq!(
            second.plan.as_deref(),
            (outcome == "success").then_some("Account B Plan"),
            "{outcome}: a replacement login must never inherit the old plan"
        );
        let requests = requests.lock().unwrap();
        assert_eq!(requests.len(), 5);
        assert_eq!(requests[4].0, client::SETTINGS_URL);
        assert_eq!(requests[4].1, "Bearer account-b-token");
    }
}
