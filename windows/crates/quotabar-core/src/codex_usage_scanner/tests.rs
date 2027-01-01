use super::*;
use serde_json::json;

#[test]
fn unpriced_and_unnamed_turns_keep_their_tokens_without_guessing_a_model() {
    let now = Utc::now();
    let turn = |model: &str| CodexEvent {
        timestamp: now,
        model: model.into(),
        pricing_model: None,
        input: 800,
        cached: 200,
        output: 30,
        reasoning: 0,
        total: 830,
        service_tier: None,
        service_tier_is_valid: true,
    };
    let unnamed = resolve_model(None, &mut None);
    assert_eq!(unnamed, "Unattributed");
    let unpriced = [turn("future-test-model"), turn(&unnamed)];
    let pricing = ModelPricing::from_bundled();
    let rows = aggregate(&unpriced, now, &pricing);
    assert_eq!(rows[0].total_tokens, 1_660);
    assert_eq!(rows[0].total_cost, None);
    assert_eq!(rows[0].models["future-test-model"].total_cost, None);
    let priced = turn("gpt-5");
    let combined = aggregate(unpriced.iter().chain([&priced]), now, &pricing);
    assert_eq!(combined[0].total_tokens, 2_490);
    assert!(combined[0].total_cost.unwrap() > 0.0);
    assert_eq!(
        combined[0].total_cost,
        combined[0].models["gpt-5"].total_cost
    );
}

#[test]
fn daily_and_model_totals_cross_the_signed_32_bit_boundary() {
    let now = Utc::now();
    let turn = CodexEvent {
        timestamp: now,
        model: "gpt-5".into(),
        pricing_model: None,
        input: 1_400_000,
        cached: 100,
        output: 600_000,
        reasoning: 0,
        total: 2_000_000,
        service_tier: None,
        service_tier_is_valid: true,
    };
    let rows = aggregate(std::iter::repeat_n(&turn, 2_000), now, default_pricing());
    assert_eq!(rows[0].input_tokens, 2_800_000_000);
    assert_eq!(rows[0].total_tokens, 4_000_000_000);
    assert_eq!(rows[0].models["gpt-5"].total_tokens, 4_000_000_000);
}

#[test]
fn whitespace_formatted_event_lines_are_scanned() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("whitespace.jsonl");
    let timestamp = Utc::now().to_rfc3339();
    fs::write(
            &path,
            format!(
                "{{ \"type\" : \"turn_context\", \"payload\" : {{ \"model\" : \"gpt-5\" }} }}\n\
                 {{ \"timestamp\" : \"{timestamp}\", \"type\" : \"event_msg\", \"payload\" : {{ \"type\" : \"token_count\", \"info\" : {{ \"last_token_usage\" : {{ \"input_tokens\" : 10, \"output_tokens\" : 4 }} }} }} }}\n"
            ),
        )
        .unwrap();
    let events = parse_file(&path);
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].input, 10);
    assert_eq!(events[0].output, 4);
}

#[test]
fn reasoning_is_included_in_output_usage_and_cost() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("reasoning.jsonl");
    let timestamp = Utc::now();
    let context = json!({"type": "turn_context", "payload": {"model": "gpt-5.6-sol"}});
    let usage = json!({"type": "event_msg", "timestamp": timestamp, "payload": {
        "type": "token_count", "info": {"last_token_usage": {
            "input_tokens": 100_000, "output_tokens": 100_000, "reasoning_output_tokens": 50_000
        }}
    }});
    fs::write(&path, format!("{context}\n{usage}\n")).unwrap();

    let events = parse_file(&path);
    let rows = aggregate(&events, timestamp, &ModelPricing::from_bundled());
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].output_tokens, 100_000);
    assert_eq!(rows[0].total_tokens, 200_000);
    assert!((rows[0].total_cost.unwrap() - 3.5).abs() < 0.01);
}

#[test]
fn a_model_without_a_price_keeps_its_tokens() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("unpriced.jsonl");
    let timestamp = Utc::now();
    let context = json!({"type": "turn_context", "payload": {"model": "synthetic-unknown-model"}});
    let usage = json!({"type": "event_msg", "timestamp": timestamp, "payload": {
        "type": "token_count", "info": {"last_token_usage": {"input_tokens": 100, "output_tokens": 20}}
    }});
    fs::write(&path, format!("{context}\n{usage}\n")).unwrap();

    let rows = aggregate(&parse_file(&path), timestamp, &ModelPricing::from_bundled());
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].total_tokens, 120);
    assert_eq!(rows[0].total_cost, None);
}

#[test]
fn child_session_meta_null_parents_are_root() {
    let payload = json!({
        "forked_from_id": null,
        "parent_thread_id": null,
        "thread_source": "cli"
    });
    let obj = payload.as_object().unwrap();
    assert!(!is_child_session_meta(obj));
}

#[test]
fn child_session_meta_detects_subagent_and_fork() {
    let fork = json!({"forked_from_id": "abc"})
        .as_object()
        .cloned()
        .unwrap();
    assert!(is_child_session_meta(&fork));
    let sub = json!({"thread_source": "subagent"})
        .as_object()
        .cloned()
        .unwrap();
    assert!(is_child_session_meta(&sub));
    let nested = json!({"source": {"subagent": "worker"}})
        .as_object()
        .cloned()
        .unwrap();
    assert!(is_child_session_meta(&nested));
}

#[test]
fn equal_counts_detects_stale_snapshot() {
    let a = RawUsage {
        input: 10,
        cached: 2,
        output: 3,
        reasoning: 1,
        total: 16,
    };
    let b = a.clone();
    assert!(a.equal_counts(&b));
    let mut c = a.clone();
    c.output = 4;
    assert!(!a.equal_counts(&c));
}

#[test]
fn session_files_include_sessions_and_skip_archived_dupes() {
    let root = std::env::temp_dir().join(format!("quotabar-codex-sessions-{}", std::process::id()));
    let _ = fs::remove_dir_all(&root);
    let sessions = root.join("sessions");
    let archived = root.join("archived_sessions");
    fs::create_dir_all(&sessions).unwrap();
    fs::create_dir_all(&archived).unwrap();
    fs::write(sessions.join("a.jsonl"), "{}\n").unwrap();
    fs::write(archived.join("a.jsonl"), "{}\n").unwrap();
    fs::write(archived.join("b.jsonl"), "{}\n").unwrap();

    let files = session_files(&[root.clone()]);
    let names: HashSet<_> = files
        .iter()
        .map(|f| f.path.file_name().unwrap().to_string_lossy().to_string())
        .collect();
    assert!(names.contains("a.jsonl"));
    assert!(names.contains("b.jsonl"));
    assert_eq!(
        files.len(),
        2,
        "archived duplicate of sessions/a.jsonl skipped"
    );
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn multi_home_readout_prefers_default_rollouts_and_counts_distinct_archives() {
    let root = tempfile::tempdir().unwrap();
    let default = root.path().join(".codex");
    let managed = root.path().join("managed");
    for dir in [
        default.join("sessions"),
        managed.join("sessions"),
        managed.join("archived_sessions"),
    ] {
        fs::create_dir_all(dir).unwrap();
    }
    let timestamp = Utc::now().to_rfc3339();
    let log = |path: PathBuf, model: &str, input: i32| {
        let turn = json!({"type": "turn_context", "payload": {"model": model}});
        let event = json!({
            "timestamp": timestamp, "type": "event_msg",
            "payload": {"type": "token_count", "info": {
                "last_token_usage": {"input_tokens": input, "output_tokens": 10}
            }}
        });
        fs::write(path, format!("{turn}\n{event}\n")).unwrap();
    };
    let canonical = default.join("sessions/rollout-shared.jsonl");
    log(canonical.clone(), "gpt-5", 100);
    log(
        managed.join("sessions/rollout-shared.jsonl"),
        "gpt-5",
        1_000,
    );
    fs::hard_link(&canonical, managed.join("sessions/hardlink.jsonl")).unwrap();
    log(
        managed.join("archived_sessions/rollout-own.jsonl"),
        "gpt-5-mini",
        200,
    );
    let alias = default.join(".");
    let files =
        session_files_with_default(&[managed.clone(), alias, default.clone()], Some(&default));
    assert_eq!(files.len(), 2);
    assert!(
        files
            .iter()
            .any(|file| file.path == fs::canonicalize(&canonical).unwrap())
    );
    let parsed: Vec<_> = files
        .iter()
        .flat_map(|file| parse_file(&file.path))
        .collect();
    let rows = aggregate(
        dedup_events(parsed.iter()),
        crate::log_usage_types::since_local_midnight(1),
        default_pricing(),
    );
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].input_tokens, 300);
    assert_eq!(rows[0].output_tokens, 20);
    assert_eq!(rows[0].total_tokens, 320);
    assert!((rows[0].total_cost.unwrap() - 0.000295).abs() < 1e-9);
    assert_eq!(rows[0].models["gpt-5"].total_tokens, 110);
    assert_eq!(rows[0].models["gpt-5-mini"].total_tokens, 210);
    let isolated = scan_homes(&[default], 1, default_pricing()).unwrap();
    assert_eq!(isolated[0].total_tokens, 110);
    assert!(!isolated[0].models.contains_key("gpt-5-mini"));
}
