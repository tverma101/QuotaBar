use super::*;
use crate::limit_speed::t3::Turn;
use crate::pricing::{ModelRates, PricingCatalog, PricingSupplement};
use serde_json::json;

const NOW: f64 = 1_798_000_000.0;

fn pricing() -> ModelPricing {
    let models = [
        ("gpt-5.4".to_string(), ModelRates::new(3.0, 12.0, 0.0, 0.3)),
        ("gpt-5.5".to_string(), ModelRates::new(5.0, 25.0, 0.0, 0.5)),
    ];
    ModelPricing::new(
        PricingSupplement::default(),
        PricingCatalog::from_entries(models.into_iter().collect()),
        PricingCatalog::default(),
        PricingCatalog::default(),
        None,
    )
}

fn line(kind: &str, payload: serde_json::Value, at: f64) -> String {
    json!({
        "type": kind, "timestamp": crate::time::format_iso8601(at), "payload": payload
    })
    .to_string()
}

fn snapshot(turn: &str, model: &str, account: Option<&str>, at: f64, used: i64) -> Vec<String> {
    let mut context = json!({"turn_id":turn,"model":model,"effort":"high"});
    if let Some(account) = account {
        context["account_id"] = json!(account);
    }
    vec![
        line("turn_context", context, at - 1.0),
        line(
            "event_msg",
            json!({
                "type":"token_count",
                "info":{"last_token_usage":{
                    "input_tokens":100,"cached_input_tokens":40,"output_tokens":20,
                    "reasoning_output_tokens":5,"total_tokens":120
                }},
                "rate_limits":{
                    "limit_id":"codex","plan_type":"pro",
                    "primary":{"used_percent":used,"window_minutes":300,"resets_at":NOW + 7200.0},
                    "secondary":{"used_percent":used,"window_minutes":10080,"resets_at":NOW + 86400.0}
                }
            }),
            at,
        ),
    ]
}

fn events(owner: &str, with_switch: bool) -> Vec<Event> {
    let mut lines = vec![line(
        "session_meta",
        json!({
            "id":"test-session","creator_account_id":owner,"account_scoped":true,
            "model_provider":"openai","originator":"codex_cli"
        }),
        NOW,
    )];
    lines.extend(snapshot("turn-a", "gpt-5.4", None, NOW + 10.0, 7));
    if with_switch {
        lines.extend(snapshot(
            "turn-b",
            "gpt-5.5",
            Some("second-account"),
            NOW + 90.0,
            24,
        ));
    }
    super::super::rollout_parse::parse_rollout(lines.join("\n").as_bytes()).unwrap()
}

fn t3_turn() -> Turn {
    Turn {
        session: "test-session".into(),
        turn: "turn-a".into(),
        strong: true,
        at: NOW + 10.0,
        started: NOW,
        tokens: codex_tokens(100, 40, 20, 5),
        model: Some("gpt-5.4".into()),
        account: Some("first-account".into()),
        effort: Some("high".into()),
        tier: Some("default".into()),
        complete: true,
    }
}

#[test]
fn direct_native_tokens_are_priced_once_and_historical_samples_are_real() {
    let events = events("first-account", false);
    let data = workload("first-account", &events, &[], &[], &pricing());
    assert_eq!((data.direct, data.t3, data.unattributed), (120, 0, 0));
    assert_eq!(
        data.events[0].tokens,
        Tokens {
            input: 60,
            output: 15,
            cache_read: 40,
            cache_write: 0,
            reasoning: 5
        }
    );
    let weight = data.events[0].workload.as_ref().unwrap().weight;
    assert!((weight - (60.0 * 3.0 + 40.0 * 0.3 + 20.0 * 12.0) / 1e6).abs() < 1e-12);
    let limits = historical_readings("first-account", &events);
    assert_eq!(limits.len(), 2);
    assert_eq!(limits[0].used, 7.0);
    assert_eq!(limits[0].source, Source::Rollout);
    assert!(historical_readings("second-account", &events).is_empty());
}

#[test]
fn t3_turns_fill_verified_gaps_and_do_not_repeat_native_turns() {
    let events = events("first-account", false);
    let t3 = [t3_turn()];
    let duplicate = workload("first-account", &events, &[], &t3, &pricing());
    assert_eq!(
        (duplicate.direct, duplicate.t3, duplicate.events.len()),
        (0, 120, 1)
    );
    assert!(duplicate.events[0]
        .workload
        .as_ref()
        .unwrap()
        .mix
        .starts_with("native:"));

    let only = workload("first-account", &[], &[], &t3, &pricing());
    assert_eq!((only.t3, only.events.len()), (120, 1));
    assert!(only.events[0]
        .workload
        .as_ref()
        .unwrap()
        .mix
        .starts_with("t3:"));
    let other = workload("second-account", &[], &[], &t3, &pricing());
    assert!(other.events.is_empty());

    let unknown = [Turn {
        account: None,
        ..t3_turn()
    }];
    let unknown = workload("first-account", &[], &[], &unknown, &pricing());
    assert_eq!((unknown.t3, unknown.unattributed), (0, 120));
    assert!(unknown.events.iter().all(|event| event.workload.is_none()));
}

#[test]
fn a_turn_level_switch_uses_the_serving_account_and_model() {
    let events = events("first-account", true);
    let a = workload("first-account", &events, &[], &[], &pricing());
    let b = workload("second-account", &events, &[], &[], &pricing());
    assert_eq!((a.direct, b.direct), (120, 120));
    assert!(a.events[0]
        .workload
        .as_ref()
        .unwrap()
        .mix
        .contains("gpt-5.4"));
    assert!(b.events[0]
        .workload
        .as_ref()
        .unwrap()
        .mix
        .contains("gpt-5.5"));
    assert_eq!(historical_readings("second-account", &events)[0].used, 24.0);
}

#[test]
fn router_uses_receipt_identity_and_requires_effort_for_comparison() {
    let mut value = json!({
        "at":crate::time::format_iso8601(NOW+10.0),"requestId":"turn-a","accountId":"first-account",
        "model":"gpt-5.4","provider":"openai","status":200,"serviceTier":"priority",
        "reasoningEffort":"high","inputTokens":100,"cachedInputTokens":40,
        "outputTokens":20,"reasoningTokens":5,"totalTokens":120
    });
    let row = super::super::router::parse_event(value.as_object().unwrap()).unwrap();
    let native = events("first-account", false);
    let data = workload(
        "first-account",
        &native,
        &[row.clone(), row],
        &[],
        &pricing(),
    );
    assert_eq!((data.router, data.direct, data.events.len()), (120, 0, 1));
    assert!(data.events[0]
        .workload
        .as_ref()
        .unwrap()
        .mix
        .contains("priority"));
    value.as_object_mut().unwrap().remove("reasoningEffort");
    let missing = super::super::router::parse_event(value.as_object().unwrap()).unwrap();
    assert!(
        workload("first-account", &[], &[missing], &[], &pricing()).events[0]
            .workload
            .is_none()
    );
}

#[test]
fn an_embedded_meter_without_a_plan_remains_a_historical_reading() {
    let payload = json!({"rate_limits":{
        "limit_id":"codex",
        "plan_type":null,
        "primary":{"used_percent":7,"window_minutes":300,"resets_at":null}
    }});
    let sample =
        super::super::quota_rollout::RolloutLimits::parse(payload.as_object().unwrap(), NOW)
            .expect("genuine percent does not require a plan or reset");
    assert!(sample.plan.is_none());
    assert_eq!(sample.session.unwrap().used, 7.0);
    assert!(sample.session.unwrap().reset.is_none());
    assert!(sample.weekly.is_none());
}

#[test]
fn cached_responses_do_not_qualify_as_live() {
    assert_eq!(sample_source(&Response::default(), NOW), Source::Live);
    for headers in [
        vec![("Age".to_string(), "18".to_string())],
        vec![("CF-Cache-Status".to_string(), "HIT".to_string())],
        vec![(
            "Date".to_string(),
            "Wed, 01 May 2024 19:00:00 GMT".to_string(),
        )],
    ] {
        assert_eq!(
            sample_source(
                &Response {
                    headers,
                    ..Response::default()
                },
                NOW
            ),
            Source::Cached
        );
    }
}

/// Opt-in read-only replay. Reports anonymous counts and avoids provider refreshes and scan caches.
#[test]
#[ignore = "uses local provider and T3 history when explicitly requested"]
fn replay_saved_codex_and_t3_history() {
    use crate::pricing::{codecs::catalog_from_compact, store::bundled_data, SourceId};
    use crate::scan::LineParser;
    use std::collections::{BTreeSet, HashSet};
    use std::fs::{self, File};
    use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
    use std::path::PathBuf;

    let home = PathBuf::from(std::env::var_os("QUOTABAR_REPLAY_HOME").expect("set replay home"));
    let now = crate::context::now_timestamp();
    let since = now - limit_speed::LOOKBACK;
    let roots = std::env::var_os("QUOTABAR_REPLAY_CODEX_HOMES")
        .map(|value| std::env::split_paths(&value).collect::<Vec<_>>())
        .unwrap_or_else(|| vec![home.join(".codex")]);
    let mut paths = BTreeSet::new();
    for root in roots {
        for directory in ["sessions", "archived_sessions"] {
            collect_recent(&root.join(directory), since, 4, &mut paths);
        }
    }
    let mut native = Vec::new();
    let mut failures = 0;
    let mut parsed = 0;
    let parser = super::super::rollout_parse::CodexLineParser::default();
    for path in paths {
        let mut state = super::super::rollout_state::RolloutState::default();
        let mut events = Vec::new();
        let mut reader = BufReader::new(File::open(&path).unwrap());
        let mut row = Vec::new();
        parsed += 1;
        while reader.read_until(b'\n', &mut row).unwrap() > 0 {
            if parser.wants(&row) && parser.parse(&mut state, &row, &mut events).is_err() {
                failures += 1;
                break;
            }
            if events.last().is_some_and(|event| event.timestamp < since) {
                events.clear();
            }
            row.clear();
        }
        native.extend(
            events
                .into_iter()
                .filter(|event| event.timestamp >= since && event.timestamp <= now),
        );
    }
    let mut router = Vec::new();
    let ledger = home.join(".codex/codex-router/usage-events.jsonl");
    if let Ok(file) = File::open(ledger) {
        let start = file
            .metadata()
            .unwrap()
            .len()
            .saturating_sub(16 * 1024 * 1024);
        let mut reader = BufReader::new(file);
        reader.seek(SeekFrom::Start(start)).unwrap();
        if start > 0 {
            reader.read_until(b'\n', &mut Vec::new()).unwrap();
        }
        for line in reader.take(17 * 1024 * 1024).lines().map_while(Result::ok) {
            if let Ok(serde_json::Value::Object(row)) = serde_json::from_str(&line) {
                if let Ok(event) = super::super::router::parse_event(&row) {
                    if !event.is_malformed()
                        && event.is_success()
                        && event.provider.as_ref() == "openai"
                        && (since..=now).contains(&event.timestamp)
                    {
                        router.push(event);
                    }
                }
            }
        }
    }
    let t3 = limit_speed::t3::codex_turns(&home.join(".t3/userdata/statev2.sqlite"), since, now)
        .expect("T3 database was unavailable or unreadable");
    let account_ids: BTreeSet<_> = native
        .iter()
        .filter_map(|event| {
            event
                .quota
                .as_ref()
                .and_then(|quota| quota.context.account.as_deref())
        })
        .collect();
    let t3_tokens = t3
        .iter()
        .map(|turn| turn.tokens.sum())
        .fold(0i64, i64::saturating_add);
    println!(
        "48h replay: {} native files, {} partial files, {} native usage events, {} router receipts, {} T3 Codex turns ({} reported tokens), {} account stamps",
        parsed, failures, native.len(), router.len(), t3.len(), t3_tokens, account_ids.len()
    );
    let pricing = ModelPricing::new(
        PricingSupplement::decode(bundled_data(SourceId::Supplement).unwrap()).unwrap(),
        catalog_from_compact(bundled_data(SourceId::Litellm).unwrap()).unwrap(),
        catalog_from_compact(bundled_data(SourceId::ModelsDev).unwrap()).unwrap(),
        PricingCatalog::default(),
        None,
    );
    for (index, account) in account_ids.into_iter().enumerate() {
        let fingerprint =
            super::super::proxy::CodexProxyScanner::account_fingerprint(Some(account));
        let scoped_router: Vec<_> = router
            .iter()
            .filter(|event| {
                event.account_id.as_deref() == Some(account)
                    || fingerprint
                        .as_deref()
                        .is_some_and(|key| Some(key) == event.account_fingerprint.as_deref())
            })
            .cloned()
            .collect();
        let usage = workload(account, &native, &scoped_router, &t3, &pricing);
        let historical = historical_readings(account, &native);
        let attributed: HashSet<_> = native
            .iter()
            .filter_map(|event| {
                let context = &event.quota.as_ref()?.context;
                (context.account.as_deref() == Some(account))
                    .then_some((context.session.as_deref()?, context.turn.as_deref()?))
            })
            .collect();
        let matched_t3 = t3
            .iter()
            .filter(|turn| {
                turn.strong && attributed.contains(&(turn.session.as_str(), turn.turn.as_str()))
            })
            .count();
        println!(
            "Account {}: {} direct/unlabeled origin tokens, {} linked T3 tokens, {} router tokens, {} potentially unattributed tokens, {} matched T3 turns",
            index+1, usage.direct, usage.t3, usage.router, usage.unattributed, matched_t3
        );
        for window in ["Session", "Weekly"] {
            let readings: Vec<_> = historical
                .iter()
                .filter(|reading| reading.window == window)
                .cloned()
                .collect();
            let advances = readings
                .windows(2)
                .filter(|pair| pair[1].reset == pair[0].reset && pair[1].used > pair[0].used)
                .count();
            let with_plan = readings
                .iter()
                .filter(|reading| reading.plan.is_some())
                .count();
            println!(
                "  {window}: {} saved readings ({} with plan), {} same-window positive advances, finding {:?}",
                readings.len(), with_plan, advances,
                limit_speed::evaluate(&readings, &usage.events, now - limit_speed::SETTLE)
                    .map(|finding| (finding.direction, finding.ratio)),
            );
        }
    }

    fn collect_recent(path: &Path, since: f64, depth: usize, paths: &mut BTreeSet<PathBuf>) {
        if depth == 0 {
            return;
        }
        let Ok(entries) = fs::read_dir(path) else {
            return;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            let Ok(file) = entry.file_type() else {
                continue;
            };
            if file.is_dir() {
                collect_recent(&path, since, depth - 1, paths);
            } else if path.extension().is_some_and(|ext| ext == "jsonl") {
                let Ok(meta) = entry.metadata() else { continue };
                let changed = meta
                    .modified()
                    .ok()
                    .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok());
                if changed.is_some_and(|time| time.as_secs_f64() >= since)
                    && meta.len() <= 128 * 1024 * 1024
                {
                    if let Ok(path) = path.canonicalize() {
                        paths.insert(path);
                    }
                }
            }
        }
    }
}
