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
        history_ms: None,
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
        include_points: true,
        packed_points: false,
        enabled_sources: None,
        capy_calls: Vec::new(),
        background: false,
    }
}

#[test]
fn supplied_capy_calls_are_timed_by_model_and_period() {
    let home = TempDir::new().unwrap();
    let mut request = request(&home);
    request.capy_calls = serde_json::from_value(json!([
        {"finishedMs": NOW - 1_000, "durationMs": 2_000, "uncachedInput": 10, "cachedInput": 90, "output": 100, "model": "a"},
        {"finishedMs": NOW - DAY, "durationMs": 1_000, "uncachedInput": 10, "cachedInput": 90, "output": 80, "model": "b"},
        {"finishedMs": NOW - 1_000, "durationMs": 400_000, "uncachedInput": 1, "cachedInput": 0, "output": 9, "model": "too-long"},
    ]))
    .unwrap();
    let capy = scan_report(&request, &CancelToken::new()).unwrap().capy;
    assert_eq!((capy.today.tokens, capy.today.seconds), (100.0, 2.0));
    assert_eq!(capy.yesterday.tokens, 80.0);
    assert_eq!(capy.point_models, ["a", "b"]);
    assert!(capy.writing.is_empty(), "too few calls to estimate");
    request.enabled_sources = Some(Vec::new());
    assert_eq!(
        scan_report(&request, &CancelToken::new())
            .unwrap()
            .capy
            .today
            .samples,
        0
    );
    request.enabled_sources = Some(vec!["capy".to_owned()]);
    assert_eq!(
        scan_report(&request, &CancelToken::new())
            .unwrap()
            .capy
            .today,
        capy.today
    );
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
                prompt: None,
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
fn history_window_keeps_older_points_without_widening_the_week_bucket() {
    let mut window = window();
    window.history_ms = Some(window.today_ms - 29 * DAY);
    let mut reading = Reading::default();
    let older = window.week_ms - DAY; // eight days back: outside the week, inside the history
    for (finished_ms, output_tokens) in [(window.week_ms, 10), (older, 20)] {
        reading.add(
            &Sample {
                finished_ms,
                duration_ms: 1_000,
                output_tokens,
                model: None,
                prompt: None,
            },
            window,
        );
    }
    assert_eq!(
        reading.week.samples, 1,
        "the named week bucket keeps seven days"
    );
    assert_eq!(
        reading.points.len(),
        2,
        "the retained history keeps both responses"
    );

    reading.add(
        &Sample {
            finished_ms: window.history_ms.unwrap() - 1,
            duration_ms: 1_000,
            output_tokens: 30,
            model: None,
            prompt: None,
        },
        window,
    );
    assert_eq!(
        reading.points.len(),
        2,
        "responses before the history window are dropped"
    );

    reading.add(
        &Sample {
            finished_ms: window.history_ms.unwrap(),
            duration_ms: 1_000,
            output_tokens: 40,
            model: None,
            prompt: None,
        },
        window,
    );
    assert_eq!(
        reading.points.len(),
        3,
        "a response exactly at the history start is kept"
    );
    assert_eq!(
        reading.week.samples, 1,
        "and it still does not widen the week bucket"
    );
    assert_eq!(
        reading
            .models
            .week
            .values()
            .map(|totals| totals.samples)
            .sum::<usize>(),
        1
    );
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
        json!({"type":"response_item","payload":{"type":"web_search"}}),
        usage("skip-unknown-item", 1_000, None),
        completed("r-tool", "Reasoning", 1_000, 3_000, "turn"),
        reason("r-tool"),
        json!({"type":"response_item","payload":{"type":"function_call"}}),
        json!({
            "type": "token_usage_record", "timestamp": timestamp(base + 8_000),
            "payload": { "thread_id": "thread", "turn_id": "turn", "response_id": "tool-tail",
                         "model": "codex-tool", "usage": {"output_tokens": 100}}
        }),
        json!({"type":"response_item","payload":{"type":"custom_tool_call"}}),
        completed("r-early-tool", "Reasoning", 500, 2_500, "turn"),
        reason("r-early-tool"),
        usage("skip-tool-before-span", 1_000, None),
    ];
    let root = home.path().join(".codex/sessions");
    write_events(&root.join("rollout.jsonl"), &events);
    write_events(&root.join("replay.jsonl"), &events);

    let report = scan_report(&request(&home), &CancelToken::new()).unwrap();
    assert_eq!(
        report.codex.today,
        Totals {
            tokens: 500.0,
            seconds: 14.0,
            samples: 4
        }
    );
    assert_eq!(report.codex.models.today["\tcodex-context"].tokens, 300.0);
    assert_eq!(report.codex.models.today["codex-reported"].tokens, 40.0);
    assert_eq!(report.codex.models.today[""].tokens, 60.0);
    assert_eq!(report.codex.models.today["codex-tool"].tokens, 100.0);
    assert_eq!(report.codex.models.today["codex-tool"].seconds, 7.0);
    assert!(!report.codex.models.today.contains_key("codex-unrelated"));
    assert_eq!(report.claude.today, Totals::default());
}

#[test]
fn codex_leaves_out_a_reply_whose_tool_finished_before_it_did() {
    let home = TempDir::new().unwrap();
    let base = NOW - 60_000;
    let reasoning = |id, start, end| {
        [
            json!({"type": "event_msg", "payload": {
                "type": "item_completed", "thread_id": "thread", "turn_id": "turn",
                "started_at_ms": base + start, "completed_at_ms": base + end,
                "item": {"type": "Reasoning", "id": id}
            }}),
            json!({"type": "response_item", "payload": {"type": "reasoning", "id": id}}),
        ]
    };
    let usage = |id, age, tokens| {
        json!({"type": "token_usage_record", "timestamp": timestamp(base + age), "payload": {
            "thread_id": "thread", "turn_id": "turn", "response_id": id, "usage": {"output_tokens": tokens}
        }})
    };
    let item = |kind| json!({"type": "response_item", "payload": {"type": kind}});
    let mut events = vec![json!({"type": "event_msg", "payload": {"type": "task_started"}})];
    events.extend(reasoning("before", 0, 8_000));
    events.extend([item("function_call"), item("function_call_output")]);
    events.extend(reasoning("after", 9_000, 10_000));
    // 1,000 tokens took 10 s; only the last second follows the tool's output.
    events.push(usage("interrupted", 10_000, 1_000));
    events.extend(reasoning("next", 20_000, 22_000));
    events.push(usage("next", 22_000, 100));
    write_events(&home.path().join(".codex/sessions/s.jsonl"), &events);
    let codex = scan_report(&request(&home), &CancelToken::new())
        .unwrap()
        .codex;
    assert_eq!(
        codex.today,
        Totals {
            tokens: 100.0,
            seconds: 2.0,
            samples: 1
        }
    );
}

#[test]
fn codex_append_keeps_samples_that_sit_before_the_resumed_tail() {
    use std::io::Write;

    let home = TempDir::new().unwrap();
    let path = home.path().join(".codex/sessions/rollout.jsonl");
    let base = NOW - 60_000;
    let response = |id: &str, tokens: i64, finished_offset: i64| {
        vec![
            json!({"type":"event_msg","payload":{"type":"task_started"}}),
            json!({
                "type": "event_msg",
                "payload": {
                    "type": "item_completed", "thread_id": "thread", "turn_id": "turn",
                    "started_at_ms": base, "completed_at_ms": base + 2_000,
                    "item": { "type": "Reasoning", "id": id }
                }
            }),
            json!({"type":"response_item","payload":{"type":"reasoning","id":id}}),
            json!({
                "type": "token_usage_record", "timestamp": timestamp(base + finished_offset),
                "payload": {
                    "thread_id": "thread", "turn_id": "turn", "response_id": id,
                    "usage": {"output_tokens": tokens}
                }
            }),
        ]
    };
    write_events(&path, &response("first", 100, 2_000));
    let mut padding = String::from("{\"type\":\"session_meta\",\"pad\":\"");
    padding.push_str(&"x".repeat(1_200_000));
    padding.push_str("\"}\n");
    std::fs::OpenOptions::new()
        .append(true)
        .open(&path)
        .unwrap()
        .write_all(padding.as_bytes())
        .unwrap();

    let req = request(&home);
    let cancel = CancelToken::new();
    let scan = || scan_report(&req, &cancel).unwrap().codex;
    assert_eq!(scan().today.tokens, 100.0);

    let mut writer = std::fs::OpenOptions::new()
        .append(true)
        .open(&path)
        .unwrap();
    for event in response("second", 40, 4_000) {
        writeln!(writer, "{event}").unwrap();
    }
    let grown = scan();
    assert_eq!(
        grown.today,
        Totals {
            tokens: 140.0,
            seconds: 4.0,
            samples: 2
        }
    );
    assert_eq!(scan().files.unwrap().cache_hits, 1);
    assert_eq!(scan().today.tokens, 140.0);
}

/// The long tool result marks where the next response starts, so resuming partway through it lost
/// that response, and the saved timing then kept it lost.
#[test]
fn codex_append_after_a_line_longer_than_the_overlap_is_counted() {
    let home = TempDir::new().unwrap();
    let path = home.path().join(".codex/sessions/rollout.jsonl");
    let base = NOW - 60_000;
    let mut events = vec![
        json!({"type":"session_meta","payload":{}}),
        json!({"type":"response_item","payload":{
            "type":"function_call_output","output":"x".repeat(1_200_000)}}),
    ];
    write_events(&path, &events);
    let scan = || {
        scan_report(&request(&home), &CancelToken::new())
            .unwrap()
            .codex
    };
    assert_eq!(scan().today.tokens, 0.0);

    events.extend([
        json!({"type":"event_msg","payload":{
            "type":"item_completed","thread_id":"thread","turn_id":"turn",
            "started_at_ms":base,"completed_at_ms":base + 2_000,
            "item":{"type":"Reasoning","id":"r"}}}),
        json!({"type":"response_item","payload":{"type":"reasoning","id":"r"}}),
        json!({"type":"token_usage_record","timestamp":timestamp(base + 2_000),"payload":{
            "thread_id":"thread","turn_id":"turn","response_id":"r","usage":{"output_tokens":100}}}),
    ]);
    write_events(&path, &events);
    assert_eq!(scan().today.tokens, 100.0);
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

#[test]
fn readings_keep_each_timed_response_as_a_point_with_its_model() {
    let window = window();
    let mut reading = Reading::default();
    for (finished_ms, model) in [
        (window.today_ms + 10, Some("a")),
        (window.yesterday_ms + 10, None),
        (window.today_ms + 20, Some("a")),
        (window.week_ms - 1, Some("old")),
    ] {
        reading.add(
            &Sample {
                finished_ms,
                duration_ms: 2_000,
                output_tokens: 100,
                model: model.map(str::to_owned),
                prompt: None,
            },
            window,
        );
    }
    assert_eq!(reading.point_models, vec!["a".to_owned(), String::new()]);
    assert_eq!(
        reading.points,
        vec![
            [window.today_ms + 10, 2_000, 100, 0, 2_000],
            [window.yesterday_ms + 10, 2_000, 100, 1, 2_000],
            [window.today_ms + 20, 2_000, 100, 0, 2_000],
        ]
    );
    let encoded = serde_json::to_value(&reading).unwrap();
    assert_eq!(encoded["pointModels"], json!(["a", ""]));
    assert!(encoded.get("pointModelIndex").is_none());
}

#[test]
fn pi_uses_recorded_durations_and_skips_failed_attempts() {
    let home = TempDir::new().unwrap();
    let message = |id: &str, stop: &str, start: i64, duration: i64, output: i64| {
        json!({
            "type": "message",
            "timestamp": timestamp(start + duration),
            "message": {
                "role": "assistant", "model": "glm-5", "usage": {"output": output},
                "stopReason": stop, "timestamp": start, "durationMs": duration, "responseId": id
            }
        })
    };
    let start = window().today_ms + 60_000;
    write_events(
        &home.path().join(".pi/agent/sessions/project/session.jsonl"),
        &[
            json!({"type": "message", "message": {"role": "user", "timestamp": start}}),
            message("ok", "stop", start, 4_000, 200),
            message("tool", "toolUse", start + 10_000, 1_000, 50),
            message("failed", "error", start + 20_000, 1_000, 50),
            message("aborted", "aborted", start + 30_000, 1_000, 50),
            message("empty", "stop", start + 40_000, 1_000, 0),
            // A resumed session repeats the same response; it counts once.
            message("ok", "stop", start, 4_000, 200),
        ],
    );
    let report = scan_report(&request(&home), &CancelToken::new()).unwrap();
    assert_eq!(
        report.pi.today,
        Totals {
            tokens: 250.0,
            seconds: 5.0,
            samples: 2
        }
    );
    assert_eq!(report.pi.points[0], [start + 4_000, 4_000, 200, 0, 4_000]);
    assert_eq!(report.pi.point_models, vec!["glm-5".to_owned()]);
}

#[test]
fn freebuff_reads_only_timed_complete_manager_calls() {
    let home = TempDir::new().unwrap();
    let project = home.path().join(".config/freebuff-desktop/projects/p");
    fs::create_dir_all(&project).unwrap();
    let connection = Connection::open(project.join("desktop-v2.db")).unwrap();
    connection
        .execute_batch(
            "CREATE TABLE threads(id TEXT, harness_id TEXT);
             CREATE TABLE auto_run_decision_receipts(id INTEGER, thread_id TEXT, manager_json TEXT,
                                                     updated_at INTEGER);
             INSERT INTO threads VALUES ('t', 'codebuff'), ('other', 'claude');",
        )
        .unwrap();
    let finished = window().today_ms + 60_000;
    let receipt_updated = |id: i64, thread: &str, json: Value, updated: i64| {
        connection
            .execute(
                "INSERT INTO auto_run_decision_receipts VALUES (?1, ?2, ?3, ?4)",
                rusqlite::params![id, thread, json.to_string(), updated],
            )
            .unwrap();
    };
    let receipt =
        |id: i64, thread: &str, json: Value| receipt_updated(id, thread, json, finished + 1_000);
    let manager = |duration: i64, output: Value, incomplete: bool| {
        json!({"harnessId": "codebuff", "model": "m-096e75164d", "startedAt": finished - duration,
               "finishedAt": finished, "durationMs": duration, "usageIncomplete": incomplete,
               "usage": {"outputTokens": output}})
    };
    receipt(1, "t", manager(10_000, json!(800), false));
    receipt(2, "t", manager(2_000, json!(null), true));
    receipt(3, "other", manager(1_000, json!(500), false));
    receipt(
        4,
        "t",
        json!({"harnessId": "codebuff", "finishedAt": finished, "usage": {"outputTokens": 9}}),
    );
    // A receipt last written before the window is skipped on its column, before any JSON is read.
    receipt_updated(
        5,
        "t",
        manager(4_000, json!(4_000), false),
        window().week_ms - 1,
    );
    drop(connection);
    // An older store without manager receipts is not an error.
    let older = home.path().join(".config/freebuff-desktop/projects/old");
    fs::create_dir_all(&older).unwrap();
    Connection::open(older.join("desktop-v2.db"))
        .unwrap()
        .execute_batch("CREATE TABLE threads(id TEXT, harness_id TEXT);")
        .unwrap();

    let report = scan_report(&request(&home), &CancelToken::new()).unwrap();
    assert_eq!(report.freebuff.issue, None);
    assert_eq!(
        report.freebuff.today,
        Totals {
            tokens: 800.0,
            seconds: 10.0,
            samples: 1
        }
    );
    assert_eq!(
        report.freebuff.point_models,
        vec!["m-096e75164d".to_owned()]
    );
}

#[test]
fn opencode_times_first_token_to_stream_end_for_output_and_reasoning() {
    let home = TempDir::new().unwrap();
    let data = home.path().join(".local/share/opencode");
    fs::create_dir_all(&data).unwrap();
    let connection = Connection::open(data.join("opencode.db")).unwrap();
    connection
        .execute_batch(
            "CREATE TABLE session_v2(id TEXT PRIMARY KEY, time_created INTEGER);
             CREATE TABLE session_message(id TEXT PRIMARY KEY, session_id TEXT, type TEXT,
                                          seq INTEGER, time_created INTEGER, time_updated INTEGER,
                                          data TEXT);",
        )
        .unwrap();
    let base = window().today_ms + 60_000;
    connection
        .execute(
            "INSERT INTO session_v2 VALUES ('s', ?1), ('fork', ?2)",
            rusqlite::params![base - 10_000, base],
        )
        .unwrap();
    let message = |id: &str, session: &str, kind: &str, data: Value| {
        let created = data["time"]["created"].as_i64().unwrap_or(base);
        connection
            .execute(
                "INSERT INTO session_message VALUES (?1, ?2, ?3, 0, ?4, ?4, ?5)",
                rusqlite::params![id, session, kind, created, data.to_string()],
            )
            .unwrap();
    };
    let call = |created: i64, first: Option<i64>, streamed: i64, output: i64, reasoning: i64| {
        let mut time =
            json!({"created": created, "streamed": streamed, "completed": streamed + 50});
        if let Some(first) = first {
            time["firstToken"] = json!(first);
        }
        json!({"time": time, "model": {"id": "fast-model", "providerID": "opencode"},
               "tokens": {"input": 9_000, "output": output, "reasoning": reasoning,
                          "cache": {"read": 0, "write": 0}}})
    };
    // 300 output + 100 reasoning tokens written over 2 s once the first token arrived.
    message(
        "a",
        "s",
        "assistant",
        call(base, Some(base + 3_000), base + 5_000, 300, 100),
    );
    // No first-token time (older OpenCode): not mixed in with an end-to-end interval.
    message(
        "b",
        "s",
        "assistant",
        call(base, None, base + 5_000, 300, 0),
    );
    // A fork copy keeps its original, older creation time and is skipped.
    message(
        "c",
        "fork",
        "assistant",
        call(base - 5_000, Some(base - 4_000), base - 3_000, 999, 0),
    );
    // A failed call and a user row never count.
    let mut failed = call(base, Some(base + 1_000), base + 2_000, 50, 0);
    failed["error"] = json!({"name": "APIError"});
    message("d", "s", "assistant", failed);
    message(
        "e",
        "s",
        "user",
        call(base, Some(base + 1_000), base + 2_000, 50, 0),
    );
    drop(connection);

    let report = scan_report(&request(&home), &CancelToken::new()).unwrap();
    assert_eq!(report.opencode.issue, None);
    assert_eq!(
        report.opencode.today,
        Totals {
            tokens: 400.0,
            seconds: 2.0,
            samples: 1
        }
    );
    assert_eq!(report.opencode.models.today["fast-model"].samples, 1);

    // An unchanged database is answered from the saved timing: a marked copy of it shows up.
    // Windows history discovery canonicalizes database paths (including the verbatim prefix).
    let path = opencode::databases(home.path(), &|_| None)
        .unwrap()
        .remove(0);
    let shared = Some(crate::scan::ScanStore::shared());
    let saved = store::load::<store::DatabaseRead, Sample>(shared, "opencode", &path).unwrap();
    let mut marked = saved.rows.clone();
    marked[0].output_tokens = 77;
    store::save(shared, "opencode", &path, &saved.stamp, &marked);
    let tokens = |request: &ScanRequest| {
        let report = scan_report(request, &CancelToken::new()).unwrap();
        assert_eq!(report.opencode.issue, None);
        report.opencode.today.tokens
    };
    assert_eq!(tokens(&request(&home)), 77.0);

    // A longer history than the saved one needs a fresh read, and so does any write.
    let mut longer = request(&home);
    longer.window.history_ms = Some(window().week_ms - DAY);
    assert_eq!(tokens(&longer), 400.0);
    let connection = Connection::open(&path).unwrap();
    connection
        .execute(
            "INSERT INTO session_message SELECT 'f', session_id, type, 1, time_created, \
             time_updated, data FROM session_message WHERE id = 'a'",
            [],
        )
        .unwrap();
    assert_eq!(tokens(&request(&home)), 800.0);

    // A row that cannot be read keeps the calls before it, with a notice, and is not saved.
    connection
        .execute(
            "INSERT INTO session_message SELECT 'g', session_id, type, 2, time_created, time_updated, \
             json_set(data, '$.tokens.output', 'many') FROM session_message WHERE id = 'a'",
            [],
        )
        .unwrap();
    for _ in 0..2 {
        let report = scan_report(&request(&home), &CancelToken::new()).unwrap();
        assert_eq!(report.opencode.issue, Some(ReadIssue::Unavailable));
        assert_eq!(report.opencode.today.tokens, 800.0);
    }
}

#[test]
fn opencode_legacy_store_without_v2_tables_is_unsupported() {
    let home = TempDir::new().unwrap();
    let data = home.path().join(".local/share/opencode");
    fs::create_dir_all(&data).unwrap();
    Connection::open(data.join("opencode.db"))
        .unwrap()
        .execute_batch("CREATE TABLE message(id TEXT, data TEXT);")
        .unwrap();
    let report = scan_report(&request(&home), &CancelToken::new()).unwrap();
    assert_eq!(report.opencode.issue, Some(ReadIssue::Unsupported));
}

#[test]
fn opencode_speed_uses_all_configured_history_profiles() {
    let home = TempDir::new().unwrap();
    let primary = home.path().join(".local/share/opencode");
    let extra = home.path().join("extra");
    fs::create_dir_all(&primary).unwrap();
    fs::create_dir_all(&extra).unwrap();
    let stable = primary.join("opencode.db");
    let preview = extra.join("opencode-next.db");
    fs::write(&stable, "").unwrap();
    fs::write(&preview, "").unwrap();
    let profile = extra.to_string_lossy();
    let databases = opencode::databases(home.path(), &|name| {
        (name == "QUOTABAR_OPENCODE_HISTORY_DIRS").then(|| format!(" {profile},\n{profile} "))
    })
    .unwrap();
    assert_eq!(
        databases,
        [
            stable.canonicalize().unwrap(),
            preview.canonicalize().unwrap()
        ]
    );
}

#[test]
fn opencode_speed_distinguishes_missing_and_unreadable_history() {
    let home = TempDir::new().unwrap();
    let mut request = request(&home);
    request.enabled_sources = Some(vec!["opencode".to_owned()]);
    let cancel = CancelToken::new();
    assert!(scan_report(&request, &cancel)
        .unwrap()
        .opencode
        .issue
        .is_none());

    let directory = home.path().join(".local/share/opencode");
    fs::create_dir_all(directory.parent().unwrap()).unwrap();
    fs::write(directory, "").unwrap();
    assert_eq!(
        scan_report(&request, &cancel).unwrap().opencode.issue,
        Some(ReadIssue::Unavailable)
    );
    request.enabled_sources = Some(Vec::new());
    assert!(scan_report(&request, &cancel)
        .unwrap()
        .opencode
        .issue
        .is_none());
}

#[test]
fn points_are_left_out_unless_requested() {
    let home = TempDir::new().unwrap();
    let path = home.path().join(".pi/agent/sessions/s.jsonl");
    let start = window().today_ms + 1_000;
    write_events(
        &path,
        &[
            json!({"type": "message", "message": {"role": "assistant", "timestamp": start,
                 "durationMs": 4_000, "responseId": "r", "usage": {"output": 200}}}),
        ],
    );
    let mut request = request(&home);
    request.include_points = false;
    let report = scan_report(&request, &CancelToken::new()).unwrap();
    assert_eq!(report.pi.today.samples, 1);
    let value = serde_json::to_value(&report).unwrap();
    assert_eq!(value["pi"]["points"], json!([]));
    assert_eq!(value["pi"]["pointModels"], json!([]));
}

#[test]
fn packed_points_carry_the_same_values_as_the_arrays() {
    use base64::Engine as _;
    let window = window();
    let mut reading = Reading::default();
    for (offset, output_tokens) in [(10, 200), (20, i64::from(u32::MAX) + 5)] {
        reading.add(
            &Sample {
                finished_ms: window.today_ms + offset,
                duration_ms: 2_000,
                output_tokens,
                model: Some("a".into()),
                prompt: None,
            },
            window,
        );
    }
    let plain = serde_json::to_value(&reading).unwrap();
    assert!(
        plain.get("packedPoints").is_none(),
        "arrays stay the default"
    );

    reading.pack_points();
    let packed = serde_json::to_value(&reading).unwrap();
    assert_eq!(packed["points"], json!([]));
    assert_eq!(packed["pointModels"], json!(["a"]));
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(packed["packedPoints"].as_str().unwrap())
        .unwrap();
    let mut expected = Vec::new();
    for (offset, tokens) in [(10, 200), (20, i64::from(u32::MAX) + 5)] {
        expected.extend((window.today_ms + offset).to_le_bytes());
        expected.extend(2_000u32.to_le_bytes());
        expected.extend(tokens.to_le_bytes());
        expected.extend(0u32.to_le_bytes());
        expected.extend(2_000u32.to_le_bytes());
    }
    assert_eq!(bytes, expected);
    assert_eq!(bytes.len(), 2 * 28);
    assert_eq!(plain["points"][1][2], json!(i64::from(u32::MAX) + 5));
    assert_eq!(plain["today"], packed["today"]);
    assert_eq!(plain["week"], packed["week"]);
    assert_eq!(
        plain["today"]["tokens"].as_f64(),
        Some((i64::from(u32::MAX) + 205) as f64)
    );
}

#[test]
fn enabled_sources_skips_disabled_sources() {
    let home = TempDir::new().unwrap();
    let path = home.path().join(".pi/agent/sessions/s.jsonl");
    let start = window().today_ms + 1_000;
    write_events(
        &path,
        &[
            json!({"type": "message", "message": {"role": "assistant", "timestamp": start,
                 "durationMs": 4_000, "responseId": "r", "usage": {"output": 200}}}),
        ],
    );
    let mut request = request(&home);
    request.enabled_sources = Some(vec!["claude".to_owned()]);
    let report = scan_report(&request, &CancelToken::new()).unwrap();
    assert_eq!(report.pi.today.samples, 0);
}

fn devin_message(
    request_id: &str,
    created_at: Option<&str>,
    started_at: Option<&str>,
    model: &str,
    total_ms: i64,
    output_tokens: i64,
    input_tokens: i64,
    cache_read_tokens: i64,
) -> Value {
    let mut metadata = serde_json::Map::new();
    metadata.insert("request_id".into(), json!(request_id));
    if let Some(created_at) = created_at {
        metadata.insert("created_at".into(), json!(created_at));
    }
    if let Some(started_at) = started_at {
        metadata.insert("started_generation_at".into(), json!(started_at));
    }
    metadata.insert("generation_model".into(), json!(model));
    metadata.insert(
        "metrics".into(),
        json!({
            "total_time_ms": total_ms,
            "output_tokens": output_tokens,
            "input_tokens": input_tokens,
            "cache_read_tokens": cache_read_tokens,
        }),
    );
    json!({ "role": "assistant", "metadata": Value::Object(metadata) })
}

fn create_devin_db(home: &TempDir, rows: &[(i64, Value)]) -> std::path::PathBuf {
    let path = home.path().join(".local/share/devin/cli/sessions.db");
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    let connection = Connection::open(&path).unwrap();
    connection
        .execute_batch(
            "CREATE TABLE message_nodes (
                row_id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id TEXT NOT NULL,
                created_at INTEGER NOT NULL,
                chat_message TEXT NOT NULL
            );",
        )
        .unwrap();
    for (created_secs, message) in rows {
        connection
            .execute(
                "INSERT INTO message_nodes (session_id, created_at, chat_message) VALUES ('s', ?1, ?2)",
                rusqlite::params![created_secs, message.to_string()],
            )
            .unwrap();
    }
    path
}

#[test]
fn devin_reads_recorded_response_timing_and_dedupes_copies() {
    let home = TempDir::new().unwrap();
    let created = timestamp(NOW - 1_000);
    let started = timestamp(NOW - 5_000);
    let rows = [
        (
            (NOW - 1_000) / 1000,
            devin_message(
                "req-1",
                Some(&created),
                None,
                "swe-2-1-max",
                2_000,
                100,
                1_000,
                200,
            ),
        ),
        // A duplicate copy of the same request counts once.
        (
            (NOW - 1_000) / 1000,
            devin_message(
                "req-1",
                Some(&created),
                None,
                "swe-2-1-max",
                2_000,
                100,
                1_000,
                200,
            ),
        ),
        (
            (NOW - 2_000) / 1000,
            devin_message(
                "req-2",
                Some(&timestamp(NOW - 2_000)),
                None,
                "swe-2-1-max",
                4_000,
                200,
                2_000,
                0,
            ),
        ),
        // Missing finish time falls back to the start plus the recorded duration.
        (
            (NOW - 5_000) / 1000,
            devin_message(
                "req-3",
                None,
                Some(&started),
                "swe-2-1-max",
                1_000,
                50,
                500,
                0,
            ),
        ),
        // Too long, no output, and a non-assistant row are left out.
        (
            (NOW - 1_000) / 1000,
            devin_message(
                "req-long",
                Some(&created),
                None,
                "swe-2-1-max",
                400_000,
                100,
                1_000,
                0,
            ),
        ),
        (
            (NOW - 1_000) / 1000,
            devin_message(
                "req-empty",
                Some(&created),
                None,
                "swe-2-1-max",
                2_000,
                0,
                1_000,
                0,
            ),
        ),
        (
            (NOW - 1_000) / 1000,
            json!({ "role": "user", "metadata": { "created_at": created } }),
        ),
    ];
    create_devin_db(&home, &rows);

    let report = scan_report(&request(&home), &CancelToken::new()).unwrap();
    assert_eq!(report.devin.issue, None);
    assert_eq!(
        report.devin.today,
        Totals {
            tokens: 350.0,
            seconds: 7.0,
            samples: 3
        }
    );
    assert_eq!(report.devin.models.today["swe-2-1-max"].samples, 3);
    assert_eq!(report.devin.point_models, vec!["swe-2-1-max".to_owned()]);
    assert!(report.devin.writing.is_empty(), "too few calls to estimate");
    assert_eq!(report.devin.databases.as_ref().map(|db| db.parsed), Some(1));

    let warm = scan_report(&request(&home), &CancelToken::new()).unwrap();
    assert_eq!(warm.devin.today, report.devin.today);
    assert_eq!(
        warm.devin.databases.as_ref().map(|db| db.cache_hits),
        Some(1)
    );
}

#[test]
fn enabled_sources_skips_devin_when_disabled() {
    let home = TempDir::new().unwrap();
    let created = timestamp(NOW - 1_000);
    create_devin_db(
        &home,
        &[(
            (NOW - 1_000) / 1000,
            devin_message(
                "req-1",
                Some(&created),
                None,
                "swe-2-1-max",
                2_000,
                100,
                1_000,
                0,
            ),
        )],
    );
    let mut request = request(&home);
    request.enabled_sources = Some(vec!["claude".to_owned()]);
    let report = scan_report(&request, &CancelToken::new()).unwrap();
    assert_eq!(report.devin.today.samples, 0);

    request.enabled_sources = Some(vec!["devin".to_owned()]);
    let report = scan_report(&request, &CancelToken::new()).unwrap();
    assert_eq!(report.devin.today.samples, 1);
    assert_eq!(report.claude.today.samples, 0);
}

fn factory_line(header: &str, ts_ms: i64, context: Value) -> String {
    format!(
        "[{}] INFO: {} | Context: {}\n",
        timestamp(ts_ms),
        header,
        context
    )
}

#[test]
fn factory_pairs_request_metrics_with_streamed_output_tokens() {
    let home = TempDir::new().unwrap();
    let logs = home.path().join(".factory/logs");
    fs::create_dir_all(&logs).unwrap();
    let finish = NOW - 1_000;
    let mut lines = String::new();
    // A title-generation call has timing but no agent streaming result and is skipped.
    lines.push_str(&factory_line(
        "[metrics_log_chat_client_time_to_first_token]",
        finish - 500,
        json!({
            "value": 0.1,
            "modelId": "title-model",
            "messageCallType": "session-title-generation",
            "tags": {"sessionId": "s", "modelId": "title-model"}
        }),
    ));
    lines.push_str(&factory_line(
        "[metrics_log_chat_client_request_duration]",
        finish,
        json!({
            "value": 0.2,
            "modelId": "title-model",
            "messageCallType": "session-title-generation",
            "tags": {"sessionId": "s", "modelId": "title-model"}
        }),
    ));
    // A normal response: 2.0 s request, 0.5 s to first token, 150 output tokens -> 100 tok/s.
    // The duplicate copy shares its response id and counts once.
    for _ in 0..2 {
        lines.push_str(&factory_line(
            "[metrics_log_chat_client_time_to_first_token]",
            finish - 1_500,
            json!({
                "value": 0.5,
                "modelId": "model",
                "tags": {"sessionId": "s", "modelId": "model"}
            }),
        ));
        lines.push_str(&factory_line(
            "[metrics_log_chat_client_request_duration]",
            finish,
            json!({
                "value": 2.0,
                "modelId": "model",
                "tags": {"sessionId": "s", "modelId": "model"}
            }),
        ));
        lines.push_str(&factory_line(
            "[Agent] Streaming result",
            finish,
            json!({
                "outputTokens": 150,
                "reason": "tool-calls",
                "upstreamResponseId": "factory-reply",
                "tags": {"sessionId": "s", "modelId": "model"}
            }),
        ));
    }
    // A compaction call is skipped.
    lines.push_str(&factory_line(
        "[metrics_log_chat_client_time_to_first_token]",
        finish - 100,
        json!({
            "value": 0.1,
            "modelId": "model",
            "messageCallType": "compaction",
            "tags": {"sessionId": "s", "modelId": "model"}
        }),
    ));
    lines.push_str(&factory_line(
        "[metrics_log_chat_client_request_duration]",
        finish,
        json!({
            "value": 0.2,
            "modelId": "model",
            "messageCallType": "compaction",
            "tags": {"sessionId": "s", "modelId": "model"}
        }),
    ));
    // A response whose writing time is under 200 ms is left out.
    lines.push_str(&factory_line(
        "[metrics_log_chat_client_time_to_first_token]",
        finish - 50,
        json!({
            "value": 0.95,
            "modelId": "model",
            "tags": {"sessionId": "s", "modelId": "model"}
        }),
    ));
    lines.push_str(&factory_line(
        "[metrics_log_chat_client_request_duration]",
        finish,
        json!({
            "value": 1.0,
            "modelId": "model",
            "tags": {"sessionId": "s", "modelId": "model"}
        }),
    ));
    lines.push_str(&factory_line(
        "[Agent] Streaming result",
        finish,
        json!({
            "outputTokens": 50,
            "reason": "tool-calls",
            "upstreamResponseId": "factory-short",
            "tags": {"sessionId": "s", "modelId": "model"}
        }),
    ));
    fs::write(logs.join("droid-log-single.log"), lines).unwrap();

    let report = scan_report(&request(&home), &CancelToken::new()).unwrap();
    assert_eq!(report.factory.issue, None);
    assert_eq!(
        report.factory.today,
        Totals {
            tokens: 150.0,
            seconds: 1.5,
            samples: 1
        }
    );
    assert_eq!(report.factory.models.today["model"].samples, 1);
    assert_eq!(
        report.factory.files.as_ref().map(|files| files.parsed),
        Some(1)
    );

    let warm = scan_report(&request(&home), &CancelToken::new()).unwrap();
    assert_eq!(warm.factory.today, report.factory.today);
    assert_eq!(
        warm.factory.files.as_ref().map(|files| files.cache_hits),
        Some(1)
    );
}

#[test]
fn enabled_sources_skips_factory_when_disabled() {
    let home = TempDir::new().unwrap();
    let logs = home.path().join(".factory/logs");
    fs::create_dir_all(&logs).unwrap();
    let finish = NOW - 1_000;
    let mut lines = String::new();
    lines.push_str(&factory_line(
        "[metrics_log_chat_client_time_to_first_token]",
        finish - 1_500,
        json!({
            "value": 0.5,
            "modelId": "model",
            "tags": {"sessionId": "s", "modelId": "model"}
        }),
    ));
    lines.push_str(&factory_line(
        "[metrics_log_chat_client_request_duration]",
        finish,
        json!({
            "value": 2.0,
            "modelId": "model",
            "tags": {"sessionId": "s", "modelId": "model"}
        }),
    ));
    lines.push_str(&factory_line(
        "[Agent] Streaming result",
        finish,
        json!({
            "outputTokens": 150,
            "reason": "tool-calls",
            "upstreamResponseId": "factory-reply",
            "tags": {"sessionId": "s", "modelId": "model"}
        }),
    ));
    fs::write(logs.join("droid-log-single.log"), lines).unwrap();
    let mut request = request(&home);
    request.enabled_sources = Some(vec!["claude".to_owned()]);
    let report = scan_report(&request, &CancelToken::new()).unwrap();
    assert_eq!(report.factory.today.samples, 0);

    request.enabled_sources = Some(vec!["factory".to_owned()]);
    let report = scan_report(&request, &CancelToken::new()).unwrap();
    assert_eq!(report.factory.today.samples, 1);
    assert_eq!(report.claude.today.samples, 0);
}

fn claude_response(id: &str, model: &str, start_ms: i64, tokens: i64) -> Vec<Value> {
    vec![
        json!({"type": "api-request", "timestamp": timestamp(start_ms)}),
        json!({"type": "assistant", "timestamp": timestamp(start_ms + 1_000), "requestId": id,
               "message": {"model": model, "stop_reason": "end_turn", "usage": {"output_tokens": tokens}}}),
    ]
}

#[test]
fn claude_counts_responses_that_sit_before_megabytes_of_tool_output() {
    // Only the last 2 MiB used to be read, so a long session hid most of a new model's responses.
    let home = TempDir::new().unwrap();
    let mut events = claude_response("early", "claude-next-1", NOW - 60_000, 100);
    events.push(json!({"type": "user", "message": "x".repeat(3 * 1024 * 1024)}));
    events.extend(claude_response("late", "claude-next-1", NOW - 30_000, 50));
    write_events(&home.path().join(".claude/projects/p/s.jsonl"), &events);

    let claude = scan_report(&request(&home), &CancelToken::new())
        .unwrap()
        .claude;
    assert_eq!(claude.models.today["claude-next-1"].samples, 2);
    assert_eq!(claude.today.tokens, 150.0);
    assert_eq!(claude.issue, None);
}

#[test]
fn claude_times_a_reply_to_its_last_block_when_tools_finish_first() {
    // Tools run while the reply is still being written. Stopping at the first result divided all
    // 1,250 tokens by 2 s instead of 10 s.
    let home = TempDir::new().unwrap();
    let base = NOW - 60_000;
    let at = |age, kind| json!({"type": kind, "timestamp": timestamp(base + age)});
    let block = |age, id, tokens| {
        json!({
            "type": "assistant", "timestamp": timestamp(base + age), "requestId": id,
            "message": {"model": "opus", "stop_reason": "tool_use", "usage": {"output_tokens": tokens}}
        })
    };
    let events = [
        at(0, "api-request"),
        block(2_000, "tools", 1_250),
        at(2_200, "user"),
        block(6_000, "tools", 1_250),
        at(6_200, "user"),
        block(10_000, "tools", 1_250),
        at(15_000, "user"),
        at(15_100, "api-request"),
        block(16_100, "next", 100),
        at(30_000, "user"),
    ];
    write_events(&home.path().join(".claude/projects/p/s.jsonl"), &events);
    let claude = scan_report(&request(&home), &CancelToken::new())
        .unwrap()
        .claude;
    assert_eq!(
        claude.today,
        Totals {
            tokens: 1_350.0,
            seconds: 11.0,
            samples: 2
        }
    );
}

#[test]
fn claude_append_keeps_early_responses_and_finishes_the_one_being_written() {
    use std::io::Write;

    let home = TempDir::new().unwrap();
    let path = home.path().join(".claude/projects/p/s.jsonl");
    let mut events = claude_response("early", "claude-next-1", NOW - 60_000, 100);
    events.push(json!({"type": "user", "message": "x".repeat(2 * 1024 * 1024)}));
    events.extend(claude_response("open", "claude-next-1", NOW - 30_000, 10));
    write_events(&path, &events);
    let req = request(&home);
    let scan = || scan_report(&req, &CancelToken::new()).unwrap().claude.today;
    assert_eq!(scan().tokens, 110.0);

    let mut more = claude_response("open", "claude-next-1", NOW - 28_000, 70);
    let mut writer = fs::OpenOptions::new().append(true).open(&path).unwrap();
    writeln!(writer, "{}", more.remove(1)).unwrap();
    assert_eq!(
        scan(),
        Totals {
            tokens: 170.0,
            seconds: 4.0,
            samples: 2
        }
    );
}

#[test]
fn more_than_a_hundred_recent_transcripts_are_all_read_without_a_warning() {
    let home = TempDir::new().unwrap();
    for index in 0..150 {
        write_events(
            &home
                .path()
                .join(format!(".claude/projects/p/{index}.jsonl")),
            &claude_response(&format!("r{index}"), "claude-next-1", NOW - 60_000, 10),
        );
    }
    let claude = scan_report(&request(&home), &CancelToken::new())
        .unwrap()
        .claude;
    assert_eq!(claude.today.samples, 150);
    assert_eq!(claude.issue, None);
}

#[test]
fn claude_leaves_out_the_wait_for_new_and_cached_input() {
    let home = TempDir::new().unwrap();
    let start = window().today_ms + 60_000;
    let events: Vec<Value> = (0..120_i64)
        .flat_map(|index| {
            let output = 100 + index * 37 % 1_900;
            let fresh = index * 911 % 20_000;
            let cached = index * 7_919 % 150_000;
            // 100 tok/s after 2 s, reading 20 tokens/ms fresh (half of it cache writes), 200 cached.
            let duration = 2_000 + fresh / 20 + cached / 200 + output * 10;
            let sent = start + index * 60_000;
            [
                json!({"type": "api-request", "timestamp": timestamp(sent)}),
                json!({"type": "assistant", "timestamp": timestamp(sent + duration), "requestId": format!("r{index}"),
                    "message": {"model": "opus", "stop_reason": "end_turn", "usage": {
                        "output_tokens": output, "input_tokens": fresh - fresh / 2,
                        "cache_creation_input_tokens": fresh / 2, "cache_read_input_tokens": cached
                    }}}),
            ]
        })
        .collect();
    write_events(&home.path().join(".claude/projects/p/s.jsonl"), &events);
    let claude = scan_report(&request(&home), &CancelToken::new())
        .unwrap()
        .claude;
    let estimate = claude.writing["opus"];
    assert_eq!(estimate.calls, 120);
    assert!(
        (estimate.tokens_per_second - 100.0).abs() < 2.0,
        "{estimate:?}"
    );
    assert!((estimate.start_seconds - 2.0).abs() < 0.1, "{estimate:?}");
    assert!(claude.today.tokens / claude.today.seconds < 80.0);
}

#[test]
fn transcripts_read_before_a_restart_are_reused_and_resumed() {
    let home = TempDir::new().unwrap();
    let path = home.path().join(".claude/projects/p/session.jsonl");
    let mut events = claude_response("one", "m", NOW - 60_000, 100);
    write_events(&path, &events);
    let scan = || {
        // A restart keeps the files on disk and loses everything in memory.
        clear_cache();
        let claude = scan_report(&request(&home), &CancelToken::new())
            .unwrap()
            .claude;
        let files = claude.files.unwrap();
        (files.parsed, files.cache_hits, claude.today.tokens)
    };
    assert_eq!(scan(), (1, 0, 100.0));
    assert_eq!(scan(), (0, 1, 100.0));

    events.extend(claude_response("two", "m", NOW - 30_000, 50));
    write_events(&path, &events);
    assert_eq!(scan(), (1, 0, 150.0));
    assert_eq!(scan(), (0, 1, 150.0));

    // A replacement under the same name shares nothing with the saved timing.
    fs::remove_file(&path).unwrap();
    write_events(&path, &claude_response("three", "m", NOW - 20_000, 7));
    assert_eq!(scan(), (1, 0, 7.0));
}

#[test]
fn routine_cleanup_keeps_timing_files_from_being_read_again() {
    let home = TempDir::new().unwrap();
    write_events(
        &home.path().join(".pi/agent/sessions/p/s.jsonl"),
        &[json!({"type": "message", "message": {"role": "user"}})],
    );
    let engine = crate::engine::Engine::new(Vec::new());
    let scan = || {
        let window = window();
        let reply = engine.call(
            &json!({"method": "generationSpeedScan", "params": {
                "zcodePath": "", "home": home.path(), "enabledSources": ["pi"], "background": true,
                "window": {"nowMs": window.now_ms, "todayMs": window.today_ms,
                    "yesterdayMs": window.yesterday_ms, "weekMs": 0}
            }})
            .to_string(),
        );
        let reply: Value = serde_json::from_str(&reply).unwrap();
        reply["ok"]["pi"]["files"].clone()
    };
    assert_eq!(scan()["parsed"], 1);
    engine.call(&json!({"method": "unloadCaches", "params": {"keepTiming": true}}).to_string());
    assert_eq!(scan()["cacheHits"], 1);
}
