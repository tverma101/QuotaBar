use super::*;
use serde_json::json;

#[test]
fn zstd_finished_rollouts_count_once_across_plain_archived_and_current() {
    let root = tempfile::tempdir().unwrap();
    let sessions = root.path().join("sessions");
    let archived = root.path().join("archived_sessions");
    fs::create_dir_all(&sessions).unwrap();
    fs::create_dir_all(&archived).unwrap();
    let plain_log = |input: i32, output: i32| {
        let turn = json!({"type": "turn_context", "payload": {"model": "gpt-5"}});
        let event = json!({
            "timestamp": "2026-01-01T00:00:00Z", "type": "event_msg",
            "payload": {"type": "token_count", "info": {
                "last_token_usage": {"input_tokens": input, "output_tokens": output}
            }}
        });
        format!("{turn}\n{event}\n")
    };
    // Current rollout only as a compressed archive; its plain archived twin must not count.
    fs::write(sessions.join("rollout-current.jsonl.zst"), ZSTD_IN10_OUT4).unwrap();
    fs::write(archived.join("rollout-current.jsonl"), plain_log(999, 9)).unwrap();
    // Plain current rollout with a compressed twin beside it: the plain file wins.
    fs::write(sessions.join("rollout-pair.jsonl"), plain_log(100, 5)).unwrap();
    fs::write(sessions.join("rollout-pair.jsonl.zst"), ZSTD_IN999_OUT9).unwrap();
    // Archived-only compressed rollout still counts.
    fs::write(archived.join("rollout-archived.jsonl.zst"), ZSTD_IN20_OUT6).unwrap();

    let files = session_files(&[root.path().to_path_buf()]);
    let names: HashSet<_> = files
        .iter()
        .map(|f| f.path.file_name().unwrap().to_string_lossy().to_string())
        .collect();
    assert_eq!(
        names,
        HashSet::from([
            "rollout-archived.jsonl.zst".to_string(),
            "rollout-current.jsonl.zst".to_string(),
            "rollout-pair.jsonl".to_string(),
        ])
    );
    // Wide window so the fixed 2026-01-01 fixture timestamps stay in range.
    let rows = scan_homes(&[root.path().to_path_buf()], 36_500, default_pricing()).unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].input_tokens, 10 + 100 + 20);
    assert_eq!(rows[0].output_tokens, 4 + 5 + 6);
    assert_eq!(rows[0].total_tokens, 145);
}

#[test]
fn corrupt_zstd_rollout_is_skipped_without_panicking() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("rollout-broken.jsonl.zst");
    fs::write(&path, b"this is not zstd").unwrap();
    assert!(parse_file(&path).is_empty());
}

#[test]
fn auto_review_keeps_slug_and_uses_dated_pricing_model() {
    let mut current = None;
    assert_eq!(
        resolve_model(Some("codex-auto-review".into()), &mut current),
        "codex-auto-review"
    );
    assert_eq!(auto_review_fallback("2026-07-09"), "gpt-5.6-luna");
    assert_eq!(auto_review_fallback("2026-04-23"), "gpt-5.5");
    assert_eq!(auto_review_fallback("2026-02-05"), "gpt-5.3-codex");
    assert_eq!(auto_review_fallback("2025-08-01"), "gpt-5");
    assert_eq!(auto_review_fallback("bogus"), "gpt-5");

    let ts = DateTime::<Utc>::from_timestamp(1_774_947_200, 0).expect("ts");
    let rows = aggregate(
        &[CodexEvent {
            timestamp: ts,
            model: AUTO_REVIEW_MODEL.into(),
            pricing_model: Some("gpt-5.5".into()),
            input: 1000,
            cached: 0,
            output: 100,
            reasoning: 0,
            total: 1100,
            service_tier: None,
            service_tier_is_valid: true,
        }],
        ts,
        &ModelPricing::from_bundled(),
    );
    assert_eq!(rows.len(), 1);
    assert!(rows[0].models.contains_key("codex-auto-review"));
    assert!(!rows[0].models.contains_key("gpt-5.5"));
    assert!(rows[0].total_cost.unwrap_or(0.0) > 0.0);

    let free_ts = DateTime::<Utc>::from_timestamp(AUTO_REVIEW_FREE_SINCE_UNIX, 0).expect("free_ts");
    let free_rows = aggregate(
        &[CodexEvent {
            timestamp: free_ts,
            model: AUTO_REVIEW_MODEL.into(),
            pricing_model: None,
            input: 1000,
            cached: 0,
            output: 100,
            reasoning: 0,
            total: 1100,
            service_tier: None,
            service_tier_is_valid: true,
        }],
        free_ts,
        &ModelPricing::from_bundled(),
    );
    assert_eq!(free_rows.len(), 1);
    assert_eq!(free_rows[0].total_tokens, 1100);
    assert_eq!(free_rows[0].total_cost, Some(0.0));
    assert_eq!(
        free_rows[0]
            .models
            .get("codex-auto-review")
            .and_then(|m| m.total_cost),
        Some(0.0)
    );
}

#[test]
fn reserve_keeps_slug_and_prices_at_luna() {
    let ts = DateTime::<Utc>::from_timestamp(1_774_947_200, 0).expect("ts");
    let rows = aggregate(
        &[CodexEvent {
            timestamp: ts,
            model: RESERVE_MODEL.into(),
            pricing_model: Some(RESERVE_PRICING_MODEL.into()),
            input: 1000,
            cached: 0,
            output: 100,
            reasoning: 0,
            total: 1100,
            service_tier: None,
            service_tier_is_valid: true,
        }],
        ts,
        &ModelPricing::from_bundled(),
    );
    assert_eq!(rows.len(), 1);
    assert!(rows[0].models.contains_key("gpt-reserve"));
    assert!(!rows[0].models.contains_key("gpt-5.6-luna"));
    assert!(rows[0].total_cost.unwrap_or(0.0) > 0.0);
}

#[test]
fn unpriced_models_keep_their_tokens_without_inventing_a_cost() {
    let ts = DateTime::<Utc>::from_timestamp(1_774_947_200, 0).expect("ts");
    let pricing = ModelPricing::from_bundled();
    let unpriced = CodexEvent {
        timestamp: ts,
        model: "mystery-model-9".into(),
        pricing_model: None,
        input: 100,
        cached: 20,
        output: 50,
        reasoning: 0,
        total: 150,
        service_tier: None,
        service_tier_is_valid: true,
    };
    let priced = CodexEvent {
        timestamp: ts,
        model: "gpt-5.5".into(),
        pricing_model: None,
        input: 1000,
        cached: 0,
        output: 100,
        reasoning: 0,
        total: 1100,
        service_tier: None,
        service_tier_is_valid: true,
    };
    let rows = aggregate(&[unpriced.clone(), priced], ts, &pricing);
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].total_tokens, 1250);
    assert_eq!(rows[0].input_tokens, 1100);
    assert_eq!(rows[0].output_tokens, 150);
    assert!(rows[0].total_cost.unwrap_or(0.0) > 0.0);
    assert_eq!(rows[0].models["mystery-model-9"].total_tokens, 150);
    assert_eq!(rows[0].models["mystery-model-9"].total_cost, None);
    assert_eq!(rows[0].models["gpt-5.5"].total_tokens, 1100);
    assert!(rows[0].models["gpt-5.5"].total_cost.is_some());

    let only = aggregate(&[unpriced], ts, &pricing);
    assert_eq!(only.len(), 1);
    assert_eq!(only[0].total_tokens, 150);
    assert_eq!(only[0].total_cost, None);
}

#[test]
fn very_large_token_totals_add_without_panicking() {
    let ts = DateTime::<Utc>::from_timestamp(1_774_947_200, 0).expect("ts");
    let usage = json!({
        "input_tokens": i32::MAX,
        "output_tokens": i32::MAX,
        "reasoning_output_tokens": i32::MAX
    });
    let raw = RawUsage::from_json(usage.as_object().unwrap());
    assert_eq!(raw.total, i32::MAX);
    let event = CodexEvent {
        timestamp: ts,
        model: "gpt-5.5".into(),
        pricing_model: None,
        input: i32::MAX,
        cached: 0,
        output: 1,
        reasoning: 1,
        total: i32::MAX,
        service_tier: None,
        service_tier_is_valid: true,
    };
    let rows = aggregate(&[event.clone(), event], ts, &ModelPricing::from_bundled());
    let doubled = 2 * i64::from(i32::MAX);
    assert_eq!(rows[0].total_tokens, doubled);
    assert_eq!(rows[0].input_tokens, doubled);
    assert_eq!(rows[0].output_tokens, 2);
    assert_eq!(rows[0].models["gpt-5.5"].total_tokens, doubled);
}

#[test]
fn queried_local_since_opens_at_local_midnight_and_never_widens() {
    // Whichever zone the machine is in, the queried local date opens at
    // its own local midnight — asserted by converting back to Local.
    let parsed = parse_since("20260730").with_timezone(&chrono::Local);
    assert_eq!(
        parsed.format("%Y-%m-%d %H:%M").to_string(),
        "2026-07-30 00:00"
    );
    let today = chrono::Local::now().date_naive();
    for invalid in ["", "20261301"] {
        let fallback = parse_since(invalid).with_timezone(&chrono::Local);
        assert_eq!(
            fallback.date_naive(),
            today - chrono::Duration::days(30),
            "{invalid}"
        );
        assert_eq!(fallback.format("%H:%M").to_string(), "00:00", "{invalid}");
    }
}

#[test]
fn host_query_honors_the_queried_local_date_at_its_midnight() {
    let root = tempfile::tempdir().unwrap();
    let sessions = root.path().join("sessions");
    fs::create_dir_all(&sessions).unwrap();
    let today = chrono::Local::now().date_naive();
    let window_open = today - chrono::Duration::days(29);
    let day_before = window_open - chrono::Duration::days(1);
    let line = |date: chrono::NaiveDate, hour: u32, input: i32, output: i32| {
        let at = crate::log_usage_types::local_midnight_on(date)
            + chrono::Duration::hours(i64::from(hour));
        let ts = at.to_rfc3339_opts(chrono::SecondsFormat::Secs, true);
        let turn = json!({"type": "turn_context", "payload": {"model": "gpt-5"}});
        let event = json!({
            "timestamp": ts, "type": "event_msg",
            "payload": {"type": "token_count", "info": {
                "last_token_usage": {"input_tokens": input, "output_tokens": output}
            }}
        });
        format!("{turn}\n{event}")
    };
    fs::write(
        sessions.join("rollout-window.jsonl"),
        [
            line(day_before, 12, 1000, 0),
            line(window_open, 0, 10, 4),
            line(today, 1, 20, 6),
        ]
        .join("\n"),
    )
    .unwrap();

    let opts = json!({
        "since": window_open.format("%Y%m%d").to_string(),
        "homePath": root.path().to_string_lossy(),
        "isolatedHome": true,
    })
    .to_string();
    let response: Value = serde_json::from_str(&query_daily_host_json(&opts)).unwrap();
    assert_eq!(response["status"], "ok");
    let daily = response["data"]["daily"].as_array().unwrap();
    let dates: Vec<&str> = daily
        .iter()
        .filter_map(|row| row["date"].as_str())
        .collect();
    assert_eq!(
        dates,
        [
            today.format("%Y-%m-%d").to_string(),
            window_open.format("%Y-%m-%d").to_string()
        ]
    );
    let total: i32 = daily
        .iter()
        .filter_map(|row| row["totalTokens"].as_i64())
        .sum::<i64>() as i32;
    assert_eq!(
        total, 40,
        "opening midnight counts, the day before does not"
    );
}

#[test]
fn plain_rollout_streams_long_crlf_and_unterminated_lines() {
    use std::io::Write;
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("rollout-large.jsonl");
    let event = |ts: &str, input: i32, output: i32| {
        json!({
            "timestamp": ts, "type": "event_msg",
            "payload": {"type": "token_count", "info": {
                "last_token_usage": {"input_tokens": input, "output_tokens": output}
            }}
        })
        .to_string()
    };
    let turn = json!({"type": "turn_context", "payload": {"model": "gpt-5"}});
    let mut w = std::io::BufWriter::new(fs::File::create(&path).unwrap());
    writeln!(w, "{turn}").unwrap();
    writeln!(w, "{}", event("2026-01-01T00:00:00Z", 10, 4)).unwrap();
    // One irrelevant line far larger than any read buffer, then ordinary filler.
    let filler = json!({"type": "response_item", "payload": {"text": "x".repeat(256 * 1024)}});
    writeln!(w, "{filler}").unwrap();
    for _ in 0..64 {
        writeln!(
            w,
            "{{\"type\":\"response_item\",\"payload\":{{\"text\":\"y\"}}}}"
        )
        .unwrap();
    }
    write!(w, "{}\r\n", event("2026-01-01T00:00:01Z", 20, 6)).unwrap();
    // Final unterminated line still counts, as the old in-memory split delivered it.
    write!(w, "{}", event("2026-01-01T00:00:02Z", 30, 7)).unwrap();
    w.flush().unwrap();
    drop(w);

    let events = parse_file(&path);
    assert_eq!(events.len(), 3);
    assert_eq!((events[0].input, events[0].output), (10, 4));
    assert_eq!((events[1].input, events[1].output), (20, 6));
    assert_eq!((events[2].input, events[2].output), (30, 7));
}

#[test]
fn home_without_session_dirs_yields_no_files() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("codex-home");
    let plugins = home.join("plugins/cache");
    fs::create_dir_all(&plugins).unwrap();
    let ts = Utc::now().to_rfc3339();
    let turn = json!({"type": "turn_context", "payload": {"model": "gpt-5"}});
    let event = json!({
        "timestamp": ts, "type": "event_msg",
        "payload": {"type": "token_count", "info": {
            "last_token_usage": {"input_tokens": 100, "output_tokens": 1}
        }}
    });
    let log = format!("{turn}\n{event}\n");
    // Token-shaped JSONL outside sessions/archived_sessions is not Codex history:
    // router-style homes (auth + plugins, no session dirs) must not be walked,
    // and a stray file named `sessions` is not a session source either.
    fs::write(home.join("rollout-stray.jsonl"), &log).unwrap();
    fs::write(plugins.join("state.jsonl"), &log).unwrap();
    fs::write(home.join("sessions"), b"not a directory").unwrap();
    assert!(session_files(&[home.clone()]).is_empty());
    assert!(scan_homes(&[home.clone()], 1, default_pricing()).is_none());

    // An archived-only home still scans.
    let archived = home.join("archived_sessions");
    fs::create_dir_all(&archived).unwrap();
    fs::write(archived.join("rollout-a.jsonl"), &log).unwrap();
    let files = session_files(&[home]);
    assert_eq!(files.len(), 1);
    assert_eq!(
        files[0].path.file_name().unwrap().to_string_lossy(),
        "rollout-a.jsonl"
    );
}

// `zstd -19` fixtures for a turn_context (gpt-5) + token_count body at
// 2026-01-01T00:00:00Z with last_token_usage input/output 10/4, 999/9, and 20/6.
const ZSTD_IN10_OUT4: &[u8] = &[
    0x28, 0xb5, 0x2f, 0xfd, 0x24, 0xcf, 0x45, 0x04, 0x00, 0xc2, 0x08, 0x1b, 0x18, 0x70, 0xad, 0x0e,
    0x38, 0x88, 0x56, 0x41, 0x64, 0x8b, 0x18, 0x5d, 0x82, 0xdf, 0x58, 0x55, 0xd8, 0x97, 0x13, 0xa4,
    0x58, 0xaa, 0xbe, 0x2e, 0xb0, 0x40, 0xad, 0xb5, 0x12, 0x3d, 0xe1, 0xd5, 0x12, 0xf6, 0x72, 0xc6,
    0xd7, 0x9c, 0xee, 0x99, 0x69, 0x72, 0xb2, 0x96, 0xed, 0x39, 0xdd, 0xc3, 0xe5, 0x35, 0x57, 0xef,
    0x37, 0xd9, 0x81, 0x8c, 0x74, 0xac, 0x1f, 0x47, 0xac, 0x8e, 0xec, 0x5a, 0x87, 0xb0, 0x02, 0x63,
    0x58, 0xc3, 0xf7, 0xd1, 0xb5, 0x96, 0xec, 0x9a, 0x3e, 0x05, 0x6a, 0x7d, 0x11, 0x74, 0x64, 0xbe,
    0x7f, 0x58, 0x81, 0xee, 0x74, 0xaf, 0x34, 0xf8, 0x4c, 0x2d, 0x5e, 0xbd, 0x25, 0xee, 0x07, 0x13,
    0xf6, 0xa0, 0xd9, 0xdf, 0x73, 0x9c, 0xfa, 0x34, 0x09, 0x00, 0x36, 0x39, 0x82, 0x33, 0xff, 0x3e,
    0x13, 0x72, 0x0c, 0x8e, 0x23, 0x61, 0x2f, 0x94, 0x47, 0xc3, 0x6f, 0x00, 0x81, 0x12, 0x01, 0x67,
    0x06, 0xdc, 0x42, 0xd1, 0xb9,
];
const ZSTD_IN999_OUT9: &[u8] = &[
    0x28, 0xb5, 0x2f, 0xfd, 0x24, 0xd0, 0x45, 0x04, 0x00, 0xc2, 0x08, 0x1b, 0x18, 0x70, 0xad, 0x0e,
    0x38, 0x88, 0x56, 0x41, 0x64, 0x8b, 0x18, 0x5d, 0x82, 0x3d, 0x5c, 0x55, 0x18, 0x07, 0x09, 0x23,
    0xef, 0x4b, 0x3f, 0x77, 0x59, 0x40, 0xad, 0xb5, 0xf6, 0x84, 0x57, 0x8c, 0xb1, 0xbd, 0x9c, 0xf1,
    0x35, 0xa7, 0x7b, 0x66, 0x9a, 0x9c, 0x48, 0xcb, 0xf6, 0x9c, 0xee, 0xe1, 0xf2, 0x9a, 0xab, 0xf7,
    0x9b, 0xec, 0x40, 0x46, 0x3a, 0xa4, 0x1f, 0x47, 0xac, 0x7e, 0xec, 0x5a, 0x86, 0xb0, 0x82, 0x62,
    0x58, 0xc3, 0xf7, 0xd1, 0xb5, 0x96, 0xec, 0x9a, 0x3e, 0x05, 0x6a, 0x3d, 0x11, 0x74, 0x64, 0xbe,
    0x7f, 0x58, 0x81, 0xee, 0x74, 0xaf, 0x34, 0xf8, 0x4c, 0x2d, 0x5e, 0xbd, 0x25, 0xee, 0x07, 0x13,
    0xe4, 0x41, 0xb3, 0xbf, 0xe7, 0x38, 0xf5, 0x69, 0x09, 0x00, 0x37, 0x8f, 0x87, 0x33, 0xff, 0x3e,
    0x13, 0x72, 0x0c, 0x8e, 0x23, 0x61, 0x2f, 0x94, 0x47, 0xc3, 0x6f, 0x00, 0x81, 0x12, 0x01, 0x67,
    0x06, 0x24, 0x6a, 0x40, 0x31,
];
const ZSTD_IN20_OUT6: &[u8] = &[
    0x28, 0xb5, 0x2f, 0xfd, 0x24, 0xcf, 0x45, 0x04, 0x00, 0xc2, 0x08, 0x1b, 0x18, 0x80, 0x6d, 0x0e,
    0x30, 0x16, 0x91, 0x7a, 0xc8, 0x6a, 0xd1, 0x21, 0xa8, 0xf1, 0x60, 0xa0, 0x04, 0xcd, 0xf6, 0x71,
    0x0b, 0x36, 0xa8, 0xbc, 0x30, 0xc0, 0x9c, 0x73, 0x16, 0x1d, 0xdd, 0xd5, 0x1a, 0xf4, 0x30, 0x3e,
    0x6e, 0x2e, 0xf5, 0xcb, 0x30, 0x18, 0x91, 0x86, 0xec, 0xb9, 0xd4, 0xbb, 0x85, 0x9b, 0xab, 0x37,
    0xc7, 0x75, 0x1c, 0x03, 0x1b, 0xd2, 0xbc, 0xd1, 0xaa, 0x1f, 0xba, 0x96, 0x21, 0xac, 0xa0, 0x18,
    0xd6, 0x70, 0xfd, 0x6b, 0xac, 0xe1, 0xb6, 0xa6, 0x2f, 0x81, 0x39, 0x4f, 0x04, 0xfd, 0x98, 0xeb,
    0x9f, 0x55, 0x5c, 0xbb, 0xd4, 0x2b, 0xcc, 0x3d, 0x13, 0x7b, 0x57, 0x6f, 0x69, 0x9b, 0x5d, 0x82,
    0x30, 0x14, 0xfb, 0xfa, 0x7d, 0x53, 0x5f, 0x06, 0x09, 0x00, 0x36, 0x39, 0x82, 0x33, 0xff, 0x3e,
    0x13, 0x72, 0x0c, 0x8e, 0x23, 0x61, 0x2f, 0x94, 0x47, 0xc3, 0x6f, 0x00, 0x81, 0x12, 0x01, 0x67,
    0x06, 0x11, 0x09, 0x62, 0xe3,
];
