use quotabar_core::provider_customization::{self as exchange, Request};
use serde::Serialize;
use std::sync::Mutex;
use tauri::{AppHandle, Emitter, Manager};

#[derive(Default)]
pub struct Pending(Mutex<Vec<String>>);

#[derive(Serialize)]
pub struct Job {
    id: String,
    request: Request,
}

pub fn accept(app: &AppHandle, args: &[String]) -> bool {
    let Some(id) = exchange::request_id(args) else {
        return false;
    };
    if let Ok(mut pending) = app.state::<Pending>().inner().0.lock() {
        if !pending.iter().any(|queued| queued == id) {
            pending.push(id.to_string());
        }
    }
    let _ = app.emit(exchange::EVENT, ());
    true
}

#[tauri::command]
pub fn take_provider_customization(
    app: AppHandle,
    pending: tauri::State<'_, Pending>,
) -> Result<Vec<Job>, String> {
    let dir = app.path().app_data_dir().map_err(|e| e.to_string())?;
    let ids = std::mem::take(
        &mut *pending
            .inner()
            .0
            .lock()
            .map_err(|_| "Customization queue unavailable")?,
    );
    let mut jobs = Vec::new();
    for id in ids {
        match exchange::read_request(&dir, &id) {
            Ok(request) => jobs.push(Job { id, request }),
            Err(_) => {
                let _ = exchange::reply(
                    &dir,
                    &id,
                    &serde_json::json!({
                        "schema": exchange::SCHEMA, "error": "Could not read the provider customization request."
                    }),
                );
            }
        }
    }
    Ok(jobs)
}

#[tauri::command]
pub fn reply_provider_customization(
    app: AppHandle,
    id: String,
    response: serde_json::Value,
) -> Result<(), String> {
    let dir = app.path().app_data_dir().map_err(|e| e.to_string())?;
    exchange::reply(&dir, &id, &response).map_err(|e| e.to_string())
}
