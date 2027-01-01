use super::mapper::HermesPeriod;
use super::scanner::HermesUsageScanner;
use crate::accounting::DayZone;
use crate::context::CancelToken;
use serde::Deserialize;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Fixture {
    now: f64,
    session: String,
    total_tokens: i64,
    #[serde(rename = "costUSD")]
    cost_usd: f64,
    cases: Vec<Case>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Case {
    name: String,
    offset_seconds: i32,
    date: String,
}

#[test]
fn shared_day_zone_fixtures_match_daily_and_period_totals() {
    let fixture: Fixture = serde_json::from_str(include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../fixtures/providers/hermes/day-zone-cases.json"
    )))
    .unwrap();
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("state.db");
    let connection = rusqlite::Connection::open(&path).unwrap();
    connection
        .execute_batch(include_str!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../fixtures/providers/hermes/state.sql"
        )))
        .unwrap();
    connection
        .execute("DELETE FROM sessions WHERE id != ?1", [&fixture.session])
        .unwrap();
    connection
        .execute(
            "DELETE FROM session_model_usage WHERE session_id != ?1",
            [&fixture.session],
        )
        .unwrap();
    drop(connection);

    for case in fixture.cases {
        let scanner = HermesUsageScanner::at(
            path.clone(),
            DayZone::fixed_east(case.offset_seconds).unwrap(),
        );
        for _ in 0..2 {
            let scan = scanner
                .scan(fixture.now, &CancelToken::new())
                .unwrap()
                .unwrap();
            assert_eq!(scan.daily.daily.len(), 1, "{}", case.name);
            let day = &scan.daily.daily[0];
            assert_eq!(day.date, case.date, "{}", case.name);
            assert_eq!(day.total_tokens, fixture.total_tokens, "{}", case.name);
            assert_eq!(day.cost_usd, Some(fixture.cost_usd), "{}", case.name);
            assert!(
                day.cost_is_complete && !day.token_count_saturated,
                "{}",
                case.name
            );
            assert!(scan.partial_days.is_empty(), "{}", case.name);
            let today = scan
                .periods
                .iter()
                .find(|period| period.period == HermesPeriod::Today)
                .unwrap();
            assert_eq!(today.counts.total(), day.total_tokens, "{}", case.name);
            assert_eq!(today.cost_usd, day.cost_usd, "{}", case.name);
        }
    }
}
