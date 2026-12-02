use super::*;
use rusqlite::Connection;
use tempfile::TempDir;

const NOW_MS: i64 = 1_795_262_400_000; // 2026-11-21T12:00:00Z
const DAY: i64 = 86_400_000;

fn ms(timestamp: &str) -> i64 {
    chrono::DateTime::parse_from_rfc3339(timestamp)
        .unwrap()
        .timestamp_millis()
}

fn utc_calendar() -> CalendarInput {
    let today = NOW_MS - (NOW_MS % DAY);
    let days = (0..14)
        .map(|index| {
            let start = today - (13 - index as i64) * DAY;
            LocalDayRange {
                key: format!("day-{index}"),
                start_ms: start,
                end_ms: start + DAY,
            }
        })
        .collect::<Vec<_>>();
    let window = |id: &str, offset: i64, end: Option<i64>| WindowRange {
        id: id.into(),
        start_ms: today - offset * DAY,
        end_ms: end,
    };
    CalendarInput {
        days,
        windows: vec![
            window("today", 0, None),
            window("yesterday", 1, Some(today)),
            window("week", 6, None),
            window("fortnight", 13, None),
        ],
    }
}

fn sample(age_ms: i64, seconds: f64, tokens: i64, model: Option<&str>) -> SpeedSample {
    SpeedSample {
        finished_ms: NOW_MS - age_ms,
        seconds,
        output_tokens: tokens,
        model: model.map(str::to_string),
    }
}

fn rows<'a>(report: &'a GenerationSpeedReport, window: &str) -> &'a [SourceRow] {
    report
        .rows_by_window
        .get(window)
        .map(Vec::as_slice)
        .unwrap_or(&[])
}

#[test]
fn aggregation_matches_window_rate_ordering_and_rejection_rules() {
    let mut zcode = vec![
        sample(60_000, 10.0, 200, Some("model-a")),
        sample(120_000, 1.0, 50, Some("model-a")),
        sample(180_000, 9.0, 250, Some("model-a")),
        sample(2 * DAY, 2.0, 100, Some("model-b")),
        sample(10 * DAY, 12.0, 120, Some("model-b")),
        sample(14 * DAY + 60_000, 5.0, 60, Some("model-a")),
        sample(-1, 5.0, 60, Some("model-a")),
        sample(30_000, f64::NAN, 60, Some("model-a")),
        sample(30_000, 0.1, 60, Some("model-a")),
        sample(30_000, 5.0, 0, Some("model-a")),
    ];
    zcode.push(sample(45_000, 2.0, 80, Some("  ")));
    let antigravity = vec![sample(90_000, 4.0, 80, Some("gemini"))];
    let report = aggregate_report(&zcode, &antigravity, &utc_calendar(), NOW_MS, &[], &[]).unwrap();

    let today = rows(&report, "today")
        .iter()
        .find(|row| row.id == ZCODE)
        .unwrap();
    assert_eq!(today.totals.samples, 4);
    assert_eq!(today.totals.tokens, 580.0);
    assert_eq!(today.totals.seconds, 22.0);
    assert_eq!(today.models[0].id, "model-a");
    assert_eq!(today.models[1].id, UNATTRIBUTED);

    let week = rows(&report, "week")
        .iter()
        .find(|row| row.id == ZCODE)
        .unwrap();
    assert_eq!(week.totals.samples, 5);
    let fortnight = rows(&report, "fortnight")
        .iter()
        .find(|row| row.id == ZCODE)
        .unwrap();
    assert_eq!(fortnight.totals.samples, 6);
    assert_eq!(fortnight.totals.tokens, 800.0);
    assert_eq!(fortnight.totals.seconds, 36.0);

    let other = rows(&report, "fortnight")
        .iter()
        .find(|row| row.id == ANTIGRAVITY)
        .unwrap();
    assert_eq!(other.totals.samples, 1);
    assert_eq!(other.models[0].id, "gemini");
}

#[test]
fn yesterday_uses_the_supplied_dst_day_ranges() {
    let nov1 = ms("2026-11-01T07:00:00Z");
    let nov2 = ms("2026-11-02T08:00:00Z");
    let nov3 = ms("2026-11-03T08:00:00Z");
    let now = ms("2026-11-02T16:00:00Z");
    let mut days = Vec::new();
    for index in 0..=12 {
        let start = nov1 - (12 - index as i64) * DAY;
        let end = if index == 12 { nov2 } else { start + DAY };
        days.push(LocalDayRange {
            key: format!("d{index}"),
            start_ms: start,
            end_ms: end,
        });
    }
    days.push(LocalDayRange {
        key: "today".into(),
        start_ms: nov2,
        end_ms: nov3,
    });
    let calendar = CalendarInput {
        days,
        windows: vec![
            WindowRange {
                id: "today".into(),
                start_ms: nov2,
                end_ms: None,
            },
            WindowRange {
                id: "yesterday".into(),
                start_ms: nov1,
                end_ms: Some(nov2),
            },
        ],
    };
    let samples = [
        ("2026-11-01T06:59:59Z", "previous-day"),
        ("2026-11-01T07:00:00Z", "yesterday"),
        ("2026-11-02T07:59:59Z", "yesterday"),
        ("2026-11-02T08:00:00Z", "today"),
    ]
    .into_iter()
    .map(|(finished, model)| SpeedSample {
        finished_ms: ms(finished),
        seconds: 2.0,
        output_tokens: 100,
        model: Some(model.into()),
    })
    .collect::<Vec<_>>();
    let report = aggregate_report(&samples, &[], &calendar, now, &[], &[]).unwrap();
    let yesterday = &rows(&report, "yesterday")[0];
    assert_eq!(yesterday.models.len(), 1);
    assert_eq!(yesterday.models[0].id, "yesterday");
    assert_eq!(yesterday.totals.samples, 2);
    assert_eq!(rows(&report, "today")[0].models[0].id, "today");
}

#[test]
fn zcode_scan_filters_sqlite_rows_and_preserves_type_semantics() {
    let temp = TempDir::new().unwrap();
    let path = temp.path().join("db.sqlite");
    {
        let connection = Connection::open(&path).unwrap();
        connection
            .execute_batch(
                "CREATE TABLE model_usage(status TEXT, completed_at, first_token_at, model_id, output_tokens);
                 INSERT INTO model_usage VALUES('completed', 1795262400000, 1795262398000, 'm|name', 100);
                 INSERT INTO model_usage VALUES('error', 1795262400000, 1795262398000, 'm|name', 100);
                 INSERT INTO model_usage VALUES('completed', 1795262400000, NULL, 'm|name', 100);
                 INSERT INTO model_usage VALUES('completed', 1795262400000, 1795262401000, 'm|name', 100);
                 INSERT INTO model_usage VALUES('completed', 1700000000000, 1700000001000, 'm|name', 100);
                 INSERT INTO model_usage VALUES('completed', 1795262400000, 1795262398000, 'm|name', '100');",
            )
            .unwrap();
    }
    let scan = scan_zcode(&path, NOW_MS - 3_600_000, NOW_MS, &CancelToken::new()).unwrap();
    let ZcodeScan::Samples(samples) = scan else {
        panic!("expected samples")
    };
    assert_eq!(samples.len(), 1);
    assert_eq!(samples[0].model.as_deref(), Some("m|name"));
    assert_eq!(samples[0].output_tokens, 100);
    assert_eq!(samples[0].seconds, 2.0);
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
    let scan = scan_zcode(&path, 0, NOW_MS, &CancelToken::new()).unwrap();
    assert!(matches!(scan, ZcodeScan::Unsupported));
}
