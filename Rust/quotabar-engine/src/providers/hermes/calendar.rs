//! Calendar boundaries shared by the Hermes scan and its cache.

use super::mapper::HermesPeriod;
use crate::accounting::DayZone;
use crate::model::Timestamp;
use chrono::{Datelike, Days, Local, LocalResult, NaiveDate, TimeZone, Utc};

pub(super) fn period_starts(now: Timestamp, zone: DayZone) -> [(HermesPeriod, Timestamp); 3] {
    let today = zone
        .local_date(now)
        .unwrap_or_else(|| NaiveDate::from_ymd_opt(2026, 1, 1).unwrap());
    let days_since_monday = today.weekday().num_days_from_monday() as u64;
    let week_date = today
        .checked_sub_days(Days::new(days_since_monday))
        .unwrap_or(today);
    let month_date = today.with_day(1).unwrap_or(today);
    [
        (HermesPeriod::Today, start_of_day(today, zone)),
        (HermesPeriod::ThisWeek, start_of_day(week_date, zone)),
        (HermesPeriod::ThisMonth, start_of_day(month_date, zone)),
    ]
}

pub(super) fn start_of_day(date: NaiveDate, zone: DayZone) -> Timestamp {
    for hour in 0..4 {
        let Some(naive) = date.and_hms_opt(hour, 0, 0) else {
            continue;
        };
        let resolved = match zone {
            DayZone::Local => match Local.from_local_datetime(&naive) {
                LocalResult::Single(t) | LocalResult::Ambiguous(t, _) => Some(t.timestamp() as f64),
                LocalResult::None => None,
            },
            DayZone::Fixed(offset) => offset
                .from_local_datetime(&naive)
                .single()
                .map(|t| t.timestamp() as f64),
        };
        if let Some(ts) = resolved {
            return ts;
        }
    }
    Utc.from_utc_datetime(&date.and_hms_opt(0, 0, 0).unwrap())
        .timestamp() as f64
}

pub(super) fn next_midnight(today: NaiveDate, zone: DayZone) -> Option<Timestamp> {
    let tomorrow = today.checked_add_days(Days::new(1))?;
    Some(start_of_day(tomorrow, zone))
}
