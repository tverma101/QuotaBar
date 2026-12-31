use crate::accounting::{DailyUsageAccumulator, DayZone, LogUsageScan};
use crate::model::DailyUsageEntry;
use std::collections::BTreeMap;

/// 2026-12-30T00:00:00Z.
const DAY_30: f64 = 1_798_588_800.0;

/// `(days before the 30th, hour, tokens, cost, model)`
fn scan(rows: &[(i64, i64, i64, Option<f64>, &str)]) -> LogUsageScan {
    let zone = DayZone::utc();
    let mut accumulator = DailyUsageAccumulator::new();
    for &(back, hour, tokens, cost, model) in rows {
        let at = DAY_30 - (back * 86_400) as f64 + (hour * 3_600 + 59) as f64;
        let day = zone.day_key(at);
        accumulator.place_in_hour(&day, at, zone, tokens, cost, cost.is_some());
        accumulator.add(&day, tokens, cost, model);
    }
    accumulator.build()
}

fn tokens(scan: &LogUsageScan, day: &str) -> Option<BTreeMap<u8, i64>> {
    let entry = scan.series.daily.iter().find(|d| d.date == day)?;
    let hours = entry.hours.as_ref()?;
    Some(hours.by_hour.iter().map(|(h, a)| (*h, a.tokens)).collect())
}

#[test]
fn only_the_newest_two_days_keep_hours_in_any_order() {
    let scan = scan(&[
        (0, 8, 1, Some(1.0), "a"),
        (27, 8, 1, Some(1.0), "a"),
        (1, 7, 2, Some(1.0), "a"),
        (2, 6, 3, Some(1.0), "a"),
        (0, 8, 4, None, "a"),
    ]);
    assert_eq!(scan.series.daily.len(), 4);
    assert_eq!(tokens(&scan, "2026-12-30"), Some([(8, 5)].into()));
    assert_eq!(tokens(&scan, "2026-12-29"), Some([(7, 2)].into()));
    assert_eq!(tokens(&scan, "2026-12-28"), None);
    let hour = &scan.series.daily[0].hours.as_ref().unwrap().by_hour[&8];
    assert_eq!(hour.cost_usd, Some(1.0));
    assert!(!hour.cost_is_complete);
}

#[test]
fn hours_survive_every_way_scans_are_combined() {
    let day = "2026-12-30";
    let a = scan(&[(0, 2, 2, Some(1.0), "a")]);
    let b = scan(&[(0, 2, 3, Some(1.0), "b"), (0, 5, 4, Some(1.0), "b")]);
    let both: BTreeMap<u8, i64> = [(2, 5), (5, 4)].into();
    let sources = [Some(a.clone()), Some(b.clone())];
    let merged = DailyUsageAccumulator::merged(&sources, None).unwrap();
    assert_eq!(tokens(&merged, day), Some(both.clone()));

    let supplement = [Some(b.clone())];
    let (gaps, _) = DailyUsageAccumulator::merged_preferring_primary(Some(&a), &supplement);
    assert_eq!(tokens(&gaps.unwrap(), day), Some([(2, 2)].into()));

    let by_model = |supplement: &LogUsageScan| {
        let identity = |model: &str| model.to_string();
        let supplements = [Some(supplement)];
        DailyUsageAccumulator::merged_preferring_primary_by_model(Some(&a), &supplements, &identity)
            .0
            .unwrap()
    };
    assert_eq!(tokens(&by_model(&b), day), Some(both));
    // This source repeats model "a". Its hours can't be split by model, so none are counted twice.
    let mixed = scan(&[(0, 2, 9, Some(1.0), "a"), (0, 5, 4, Some(1.0), "b")]);
    assert_eq!(tokens(&by_model(&mixed), day), Some([(2, 2)].into()));
}

#[test]
fn hours_use_the_shape_the_mac_app_reads() {
    let built = scan(&[(0, 13, 5, Some(1.5), "a")]);
    let json = serde_json::to_value(&built.series.daily[0]).unwrap();
    assert_eq!(
        json["hours"],
        serde_json::json!({"byHour": {"13": {"tokens": 5, "costUSD": 1.5, "costIsComplete": true}}})
    );
    let back: DailyUsageEntry = serde_json::from_value(json).unwrap();
    assert_eq!(back, built.series.daily[0]);
}
