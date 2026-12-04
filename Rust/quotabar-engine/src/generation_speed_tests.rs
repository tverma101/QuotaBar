use super::*;
use rusqlite::Connection;
use serde_json::{json, Value};
use std::fs;
use tempfile::TempDir;

const NOW: i64 = 1_795_262_400_000;
const DAY: i64 = 86_400_000;

fn window() -> ScanWindow {
    let today = NOW - NOW % DAY;
    ScanWindow {
        now_ms: NOW,
        today_ms: today,
        yesterday_ms: today - DAY,
        week_ms: today - 6 * DAY,
    }
}

fn timestamp(ms: i64) -> String {
    chrono::DateTime::from_timestamp_millis(ms)
        .unwrap()
        .to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

fn write_events(path: &Path, events: &[Value]) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    let content: String = events.iter().map(|value| format!("{value}\n")).collect();
    fs::write(path, content).unwrap();
}

fn request(home: &TempDir) -> ScanRequest {
    ScanRequest {
        zcode_path: home.path().join("zcode.db").to_string_lossy().into_owned(),
        home: Some(home.path().to_string_lossy().into_owned()),
        codex_homes: Vec::new(),
        window: window(),
        request_id: None,
    }
}

#[test]
fn periods_aggregate_only_valid_completed_samples_with_their_own_duration() {
    let window = window();
    let mut reading = Reading::default();
    for (finished_ms, duration_ms, output_tokens) in [
        (window.today_ms, 2_000, 120),
        (window.today_ms, 8_000, 320),
        (window.today_ms - 1, 1_000, 100),
        (window.week_ms, 500, 30),
        (window.week_ms - 1, 1_000, 1000),
        (NOW + 1, 1_000, 1000),
        (NOW, 100, 1000),
        (NOW, 301_000, 1000),
        (NOW, 1_000, 0),
    ] {
        reading.add(
            &Sample {
                finished_ms,
                duration_ms,
                output_tokens,
                model: (output_tokens == 120).then(|| "fast".to_owned()),
            },
            window,
        );
    }

    assert_eq!(
        reading.today,
        Totals {
            tokens: 440.0,
            seconds: 10.0,
            samples: 2
        }
    );
    assert_eq!(
        reading.yesterday,
        Totals {
            tokens: 100.0,
            seconds: 1.0,
            samples: 1
        }
    );
    assert_eq!(
        reading.week,
        Totals {
            tokens: 570.0,
            seconds: 11.5,
            samples: 4
        }
    );
    assert_eq!(reading.models.today["fast"].samples, 1);
    assert_eq!(reading.models.today[""].tokens, 320.0);
    assert_eq!(reading.models.yesterday[""].seconds, 1.0);
}

#[test]
fn claude_uses_only_explicit_starts_and_complete_responses_once() {
    let home = TempDir::new().unwrap();
    let base = NOW - 60_000;
    let assistant = |age, id, stop: Option<&str>, tokens| {
        json!({
            "type": "assistant", "timestamp": timestamp(base + age), "requestId": id,
            "message": { "model": "claude-example", "stop_reason": stop, "usage": { "output_tokens": tokens }}
        })
    };
    let event = |age, kind| json!({"type": kind, "timestamp": timestamp(base + age)});
    let live = vec![
        event(0, "user"),
        assistant(1_000, "missing-start", Some("end_turn"), 800),
        event(2_000, "api-request"),
        assistant(3_000, "complete", None, 3),
        assistant(5_000, "complete", Some("tool_use"), 150),
        assistant(6_000, "complete", Some("tool_use"), 200),
        event(7_000, "user"),
        event(8_000, "api-request"),
        json!({"type": "system", "subtype": "api_error"}),
        assistant(9_000, "failure", Some("end_turn"), 900),
        event(10_000, "api-request"),
        assistant(11_000, "open", None, 900),
    ];
    let projects = home.path().join(".claude/projects/project");
    write_events(&projects.join("session.jsonl"), &live);
    write_events(&projects.join("copy.jsonl"), &live);

    let report = scan_report(&request(&home), &CancelToken::new()).unwrap();
    assert_eq!(
        report.claude.today,
        Totals {
            tokens: 200.0,
            seconds: 4.0,
            samples: 1
        }
    );
    assert_eq!(
        report.claude.today,
        report.claude.models.today["claude-example"]
    );
    assert_eq!(report.codex.today, Totals::default());
}

#[test]
fn codex_pairs_every_output_item_with_the_same_turn_and_counts_overlaps_once() {
    let home = TempDir::new().unwrap();
    let base = NOW - 60_000;
    let usage = |id, tokens, model: Option<&str>| {
        json!({
            "type": "token_usage_record", "timestamp": timestamp(base + 6_000),
            "payload": { "thread_id": "thread", "turn_id": "turn", "response_id": id,
                         "model": model, "usage": {"output_tokens": tokens}}
        })
    };
    let completed = |id, kind, start, end, turn| {
        json!({
            "type": "event_msg",
            "payload": { "type": "item_completed", "thread_id": "thread", "turn_id": turn,
                         "started_at_ms": base + start, "completed_at_ms": base + end,
                         "item": { "type": kind, "id": id } }
        })
    };
    let reason = |id| json!({"type":"response_item", "payload":{"type":"reasoning","id":id}});
    let events = [
        json!({"type":"event_msg","payload":{"type":"task_started"}}),
        json!({"type":"turn_context","payload":{"turn_id":"turn","model":"codex-context"}}),
        completed("r1", "Reasoning", 500, 2_500, "turn"),
        reason("r1"),
        completed("a1", "AgentMessage", 1_500, 3_500, "turn"),
        json!({"type":"response_item","payload":{"type":"message","role":"assistant","id":"a1"}}),
        usage("good", 300, None),
        completed("r-explicit", "Reasoning", 500, 2_500, "turn"),
        reason("r-explicit"),
        usage("explicit", 40, Some("codex-reported")),
        json!({"type":"turn_context","payload":{"turn_id":"different-turn","model":"codex-unrelated"}}),
        completed("r-unknown", "Reasoning", 500, 2_500, "turn"),
        reason("r-unknown"),
        usage("unattributed", 60, None),
        reason("missing-span"),
        usage("skip-missing", 1_000, None),
        completed("r2", "Reasoning", 500, 2_500, "other-turn"),
        reason("r2"),
        usage("skip-turn", 1_000, None),
        completed("r3", "Reasoning", 500, 2_500, "turn"),
        reason("r3"),
        json!({"type":"response_item","payload":{"type":"function_call"}}),
        usage("skip-unmeasured-arguments", 1_000, None),
    ];
    let root = home.path().join(".codex/sessions");
    write_events(&root.join("rollout.jsonl"), &events);
    write_events(&root.join("replay.jsonl"), &events);

    let report = scan_report(&request(&home), &CancelToken::new()).unwrap();
    assert_eq!(
        report.codex.today,
        Totals {
            tokens: 400.0,
            seconds: 7.0,
            samples: 3
        }
    );
    assert_eq!(report.codex.models.today["\tcodex-context"].tokens, 300.0);
    assert_eq!(report.codex.models.today["codex-reported"].tokens, 40.0);
    assert_eq!(report.codex.models.today[""].tokens, 60.0);
    assert!(!report.codex.models.today.contains_key("codex-unrelated"));
    assert_eq!(report.claude.today, Totals::default());
}

#[test]
fn transcript_cache_recovers_when_an_unsupported_file_is_replaced_then_appended() {
    let home = TempDir::new().unwrap();
    let root = home.path().join(".claude/projects");
    let path = root.join("session.jsonl");
    write_events(&path, &[json!({"type": "unknown"})]);
    let req = request(&home);
    let cancel = CancelToken::new();
    let scan = || scan_report(&req, &cancel).unwrap().claude;
    let cold = scan();
    let warm = scan();
    assert_eq!(cold.today, Totals::default());
    assert_eq!(warm.today, Totals::default());
    assert_eq!(cold.files.unwrap().parsed, 1);
    assert_eq!(warm.files.unwrap().cache_hits, 1);
    let read = || scan().today;

    let define = |id, start_ms, output| {
        [
            json!({"type":"api-request","timestamp":timestamp(start_ms)}),
            json!({"type":"assistant","timestamp":timestamp(start_ms + 1_000), "requestId":id,
               "message":{"stop_reason":"end_turn","usage":{"output_tokens":output}}}),
        ]
    };
    let first = define("first", NOW - 5_000, 100);
    let replacement = root.join("replacement.jsonl");
    write_events(&replacement, &first);
    fs::rename(replacement, &path).unwrap();
    assert_eq!(read().tokens, 100.0);
    assert_eq!(read().tokens, 100.0);

    use std::io::Write;
    let mut writer = fs::OpenOptions::new().append(true).open(path).unwrap();
    let appended = define("second", NOW - 3_000, 75);
    writeln!(writer, "{}", appended[0]).unwrap();
    write!(writer, "{}", appended[1]).unwrap();
    assert_eq!(
        read().tokens,
        100.0,
        "a pending line has no usable completion"
    );
    writeln!(writer).unwrap();
    assert_eq!(read().tokens, 175.0);

    // A warm cache still folds the timestamps against the requested calendar window.
    let mut later = req;
    later.window.week_ms = NOW;
    assert_eq!(
        scan_report(&later, &cancel).unwrap().claude.week,
        Totals::default()
    );
}

#[test]
fn zcode_scan_filters_sqlite_rows_and_preserves_type_semantics() {
    let temp = TempDir::new().unwrap();
    let path = temp.path().join("db.sqlite");
    Connection::open(&path)
        .unwrap()
        .execute_batch(
            "CREATE TABLE model_usage(status TEXT, completed_at, first_token_at, output_tokens);
         INSERT INTO model_usage VALUES('completed', 1795262400000, 1795262398000, 100);
         INSERT INTO model_usage VALUES('error', 1795262400000, 1795262398000, 100);
         INSERT INTO model_usage VALUES('completed', 1795262400000, NULL, 100);
         INSERT INTO model_usage VALUES('completed', 1795262400000, 1795262401000, 100);
         INSERT INTO model_usage VALUES('completed', 1700000000000, 1700000001000, 100);
         INSERT INTO model_usage VALUES('completed', 1795262400000, 1795262398000, '100');",
        )
        .unwrap();
    let scan = scan_zcode(&path, window(), &CancelToken::new()).unwrap();
    assert_eq!(
        scan.today,
        Totals {
            tokens: 100.0,
            seconds: 2.0,
            samples: 1
        }
    );
}

#[test]
fn zcode_missing_timing_columns_are_unsupported() {
    let temp = TempDir::new().unwrap();
    let path = temp.path().join("db.sqlite");
    Connection::open(&path)
        .unwrap()
        .execute_batch(
            "CREATE TABLE model_usage(status TEXT, completed_at integer, output_tokens integer);",
        )
        .unwrap();
    let scan = scan_zcode(&path, window(), &CancelToken::new()).unwrap();
    assert_eq!(scan.issue, Some(ReadIssue::Unsupported));
    assert_eq!(scan.today, Totals::default());
}
