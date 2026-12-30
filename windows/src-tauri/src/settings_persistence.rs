use serde::Deserialize;
use serde_json::Value;
use std::sync::Mutex;
use std::path::Path;
use tauri::{AppHandle, Manager};
use tauri_plugin_store::StoreExt;

pub(crate) const PATH: &str = "settings.json";
use quotabar_core::usage_snapshot::SETTINGS_BACKUP_FILE_NAME as BACKUP_FILE_NAME;
static WRITES: Mutex<()> = Mutex::new(());

/// The store rewrites `settings.json` in place, so a crash or power loss mid-write can
/// truncate it. The last good copy is replaced atomically after every save.
fn back_up(dir: &Path) {
    let temporary = dir.join("settings.json.bak.tmp");
    let result = std::fs::copy(dir.join(PATH), &temporary)
        .and_then(|_| std::fs::rename(&temporary, dir.join(BACKUP_FILE_NAME)));
    if let Err(error) = result {
        log::warn!("Could not back up settings: {error}");
    }
}

fn is_valid(bytes: &[u8]) -> bool {
    serde_json::from_slice::<serde_json::Map<String, Value>>(bytes).is_ok()
}

/// Runs before the store loads, which would otherwise start empty and save over the file.
pub(crate) fn restore_if_damaged(dir: &Path) {
    let path = dir.join(PATH);
    let Ok(current) = std::fs::read(&path) else { return };
    if is_valid(&current) {
        return;
    }
    let Ok(backup) = std::fs::read(dir.join(BACKUP_FILE_NAME)) else {
        log::error!("settings.json is damaged and has no backup");
        return;
    };
    if !is_valid(&backup) {
        log::error!("settings.json and its backup are both damaged");
        return;
    }
    match std::fs::write(&path, backup) {
        Ok(()) => log::warn!("settings.json was damaged; restored the last saved copy"),
        Err(error) => log::error!("Could not restore settings: {error}"),
    }
}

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
    if let Ok(dir) = app.path().app_data_dir() {
        back_up(&dir);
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_truncated_settings_file_is_restored_from_the_last_save() {
        let dir = std::env::temp_dir().join(format!("quotabar-settings-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let saved = br#"{"plugins":{"order":["codex:work"]}}"#;
        std::fs::write(dir.join(PATH), saved).unwrap();
        back_up(&dir);
        std::fs::write(dir.join(PATH), br#"{"plugins":{"ord"#).unwrap();

        restore_if_damaged(&dir);
        assert_eq!(std::fs::read(dir.join(PATH)).unwrap(), saved);

        let newer = br#"{"plugins":{"order":[]}}"#;
        std::fs::write(dir.join(PATH), newer).unwrap();
        restore_if_damaged(&dir);
        assert_eq!(std::fs::read(dir.join(PATH)).unwrap(), newer);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
