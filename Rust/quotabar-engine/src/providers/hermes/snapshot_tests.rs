use super::mapper::{HermesPeriod, HermesUsageScan};
use super::scanner::HermesUsageScanner;
use crate::accounting::DayZone;
use crate::context::CancelToken;
use rusqlite::Connection;
use std::path::PathBuf;
use std::time::Duration;

fn database(wal: bool) -> (tempfile::TempDir, PathBuf, Connection) {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("state.db");
    let writer = Connection::open(&path).unwrap();
    writer.busy_timeout(Duration::ZERO).unwrap();
    if wal {
        writer
            .execute_batch("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
            .unwrap();
    }
    writer
        .execute_batch(include_str!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../fixtures/providers/hermes/state.sql"
        )))
        .unwrap();
    writer
        .execute_batch(
            "DELETE FROM sessions WHERE id != 'today';
        DELETE FROM session_model_usage WHERE session_id != 'today';",
        )
        .unwrap();
    (temp, path, writer)
}

const UPDATE: &str = "BEGIN IMMEDIATE;
    UPDATE sessions SET input_tokens=2000, estimated_cost_usd=0.75;
    UPDATE session_model_usage SET input_tokens=2000, estimated_cost_usd=0.75;";

fn assert_totals(scan: &HermesUsageScan, tokens: i64, cost: f64) {
    for period in &scan.periods {
        assert_eq!(period.counts.total(), tokens, "{:?}", period.period);
        assert_eq!(period.cost_usd, Some(cost));
        let models = &scan.model_usage_by_period[&period.period];
        assert_eq!(models.len(), 1);
        assert_eq!(models[0].tokens, tokens, "{:?}", period.period);
        assert_eq!(models[0].cost_usd, Some(cost));
    }
    assert_eq!(scan.daily.daily.len(), 1);
    assert_eq!(scan.daily.daily[0].total_tokens, tokens);
    assert_eq!(scan.daily.daily[0].cost_usd, Some(cost));
}

#[test]
fn wal_commit_between_queries_keeps_period_models_and_daily_in_one_snapshot() {
    let (_temp, path, writer) = database(true);
    let scanner = HermesUsageScanner::at(path, DayZone::utc());
    let now = 1_784_115_000.0;
    let mut committed = false;
    let scan = scanner
        .scan_observing(now, &CancelToken::new(), |sql| {
            if !committed && sql.contains("SUM(api_call_count)") {
                writer.execute_batch(UPDATE).unwrap();
                writer.execute_batch("COMMIT").unwrap();
                committed = true;
            }
        })
        .unwrap()
        .unwrap();
    assert!(committed, "writer must commit after the first period query");
    assert_eq!(scan.periods[0].period, HermesPeriod::Today);
    assert_totals(&scan, 9_300, 0.50);
    let next = scanner.scan(now, &CancelToken::new()).unwrap().unwrap();
    assert_totals(&next, 10_300, 0.75);
}

#[test]
fn rollback_writer_waits_for_a_complete_hermes_snapshot() {
    let (_temp, path, writer) = database(false);
    let scanner = HermesUsageScanner::at(path, DayZone::utc());
    let now = 1_784_115_000.0;
    let mut pending = false;
    let scan = scanner
        .scan_observing(now, &CancelToken::new(), |sql| {
            if !pending && sql.contains("SUM(api_call_count)") {
                writer.execute_batch(UPDATE).unwrap();
                assert_eq!(
                    writer
                        .execute_batch("COMMIT")
                        .unwrap_err()
                        .sqlite_error_code(),
                    Some(rusqlite::ErrorCode::DatabaseBusy)
                );
                pending = true;
            }
        })
        .unwrap()
        .unwrap();
    assert!(pending);
    assert_totals(&scan, 9_300, 0.50);
    writer.execute_batch("COMMIT").unwrap();
    assert_totals(
        &scanner.scan(now, &CancelToken::new()).unwrap().unwrap(),
        10_300,
        0.75,
    );
}

#[test]
fn cancellation_between_hermes_queries_releases_snapshot_and_returns_no_facts() {
    let (_temp, path, writer) = database(false);
    let scanner = HermesUsageScanner::at(path, DayZone::utc());
    let cancel = CancelToken::new();
    let now = 1_784_115_000.0;
    let result = scanner.scan_observing(now, &cancel, |sql| {
        if sql.contains("SUM(api_call_count)") {
            writer.execute_batch(UPDATE).unwrap();
            assert_eq!(
                writer
                    .execute_batch("COMMIT")
                    .unwrap_err()
                    .sqlite_error_code(),
                Some(rusqlite::ErrorCode::DatabaseBusy)
            );
            cancel.cancel();
        }
    });
    assert!(matches!(
        result,
        Err(super::scanner::HermesScanError::Cancelled)
    ));
    writer.execute_batch("COMMIT").unwrap();
    assert_totals(
        &scanner.scan(now, &CancelToken::new()).unwrap().unwrap(),
        10_300,
        0.75,
    );
}
