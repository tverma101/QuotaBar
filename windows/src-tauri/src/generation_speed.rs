use std::sync::Mutex;

use chrono::{Days, Local, TimeZone};
use serde_json::Value;

#[tauri::command]
pub async fn read_generation_speed(
    state: tauri::State<'_, Mutex<super::AppState>>,
) -> Result<Value, String> {
    let app_data_dir = state
        .lock()
        .map_err(|error| error.to_string())?
        .app_data_dir
        .clone();

    tauri::async_runtime::spawn_blocking(move || {
        let now = Local::now();
        let start_of_day = |days_ago| {
            let date = now
                .date_naive()
                .checked_sub_days(Days::new(days_ago))
                .and_then(|date| date.and_hms_opt(0, 0, 0));
            date.and_then(|date| Local.from_local_datetime(&date).earliest())
                .map_or(
                    now.timestamp_millis() - days_ago as i64 * 86_400_000,
                    |day| day.timestamp_millis(),
                )
        };
        quotabar_core::generation_speed::read_local_report(
            &app_data_dir,
            now.timestamp_millis(),
            start_of_day(0),
            start_of_day(1),
            start_of_day(6),
        )
    })
    .await
    .map_err(|error| error.to_string())?
}
