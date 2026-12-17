use serde::Deserialize;
use serde_json::Value;
use std::sync::Mutex;
use tauri::AppHandle;
use tauri_plugin_store::StoreExt;

pub(crate) const PATH: &str = "settings.json";
static WRITES: Mutex<()> = Mutex::new(());

#[derive(Deserialize)]
#[serde(tag = "operation", rename_all = "camelCase")]
pub(crate) enum SettingChange {
    Set { key: String, value: Value },
    Delete { key: String },
}

pub(crate) fn write(app: &AppHandle, changes: Vec<SettingChange>) -> Result<(), String> {
    let _guard = WRITES.lock().map_err(|error| error.to_string())?;
    let store = app.store(PATH).map_err(|error| error.to_string())?;
    let mut previous = Vec::with_capacity(changes.len());
    for change in changes {
        match change {
            SettingChange::Set { key, value } => {
                previous.push((key.clone(), store.get(&key)));
                store.set(key, value);
            }
            SettingChange::Delete { key } => {
                previous.push((key.clone(), store.get(&key)));
                store.delete(&key);
            }
        }
    }

    if let Err(error) = store.save() {
        for (key, value) in previous.into_iter().rev() {
            if let Some(value) = value {
                store.set(key, value);
            } else {
                store.delete(key);
            }
        }
        // Best effort only: a save error may also prevent restoring disk contents.
        if let Err(rollback_error) = store.save() {
            log::warn!("Could not restore settings on disk: {rollback_error}");
        }
        return Err(error.to_string());
    }
    Ok(())
}

#[tauri::command]
pub(crate) fn save_settings_changes(app: AppHandle, changes: Vec<SettingChange>) -> Result<(), String> {
    if changes.is_empty() {
        return Ok(());
    }
    write(&app, changes)
}
