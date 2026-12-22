use crate::AppState;
use quotabar_core::generation_speed::{self, GenerationSpeedReport, ScanWindow};
use std::sync::Mutex;

/// Token Speed's local timing scan. It can read months of transcripts, so it runs off the main thread.
#[tauri::command]
pub(crate) async fn scan_generation_speed(
    state: tauri::State<'_, Mutex<AppState>>,
    window: ScanWindow,
    sources: Vec<String>,
) -> Result<GenerationSpeedReport, String> {
    let dir = state.lock().map_err(|e| e.to_string())?.app_data_dir.clone();
    tauri::async_runtime::spawn_blocking(move || generation_speed::scan(&dir, window, sources))
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| {
            log::error!("Could not read local timing: {e}");
            e.to_string()
        })
}
