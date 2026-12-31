use quotabar_core::customization::validate_settings_json_bytes;
use quotabar_core::usage_snapshot::{SETTINGS_BACKUP_FILE_NAME, SETTINGS_BACKUP_RING_NAMES};
use serde::Deserialize;
use serde_json::{Map, Value};
use std::io::Write;
use std::path::Path;
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};
use tauri::{AppHandle, Manager};
use tauri_plugin_store::StoreExt;

pub(crate) const PATH: &str = "settings.json";
static WRITES: Mutex<()> = Mutex::new(());

fn is_valid(bytes: &[u8]) -> bool {
    validate_settings_json_bytes(bytes).is_ok()
}

/// Return true when a rename failure may be a transient antivirus / indexer lock on Windows.
fn is_retryable_rename_error(err: &std::io::Error) -> bool {
    if err.kind() == std::io::ErrorKind::PermissionDenied {
        return true;
    }
    // Windows ERROR_ACCESS_DENIED (5) and ERROR_SHARING_VIOLATION (32).
    matches!(err.raw_os_error(), Some(5 | 32))
}

/// Write `bytes` to a sibling temp file, flush + `sync_all`, close the handle, then atomically
/// rename over `path` so a crash or power loss mid-write can never leave a truncated file.
/// Retries briefly on transient Windows AV/indexer file-sharing locks and syncs the parent
/// directory on Unix.
fn atomic_write_bytes(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let file_name = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("settings.json");
    let tmp = path.with_file_name(format!("{file_name}.tmp.{}", std::process::id()));
    {
        let mut file = std::fs::File::create(&tmp)?;
        file.write_all(bytes)?;
        file.flush()?;
        file.sync_all()?;
    }

    let retry_delays_ms = [10u64, 20, 40, 80];
    let mut last_err: Option<std::io::Error> = None;
    for attempt in 0..=retry_delays_ms.len() {
        match std::fs::rename(&tmp, path) {
            Ok(()) => {
                last_err = None;
                break;
            }
            Err(err) => {
                if attempt < retry_delays_ms.len() && is_retryable_rename_error(&err) {
                    std::thread::sleep(std::time::Duration::from_millis(retry_delays_ms[attempt]));
                    last_err = Some(err);
                    continue;
                }
                last_err = Some(err);
                break;
            }
        }
    }
    if let Some(err) = last_err {
        let _ = std::fs::remove_file(&tmp);
        return Err(err);
    }

    #[cfg(unix)]
    if let Some(parent) = path.parent() {
        if let Ok(dir) = std::fs::File::open(parent) {
            let _ = dir.sync_all();
        }
    }
    Ok(())
}

/// Rotate the 3-slot rolling backup ring (`bak.1 -> bak.2`, `bak -> bak.1`, current -> `bak`)
/// BEFORE overwriting `settings.json`, so a semantically bad save can never wipe the last good copy.
fn rotate_backup_ring(dir: &Path, valid_previous_bytes: &[u8]) {
    for window in SETTINGS_BACKUP_RING_NAMES.windows(2).rev() {
        let newer = dir.join(window[0]);
        let older = dir.join(window[1]);
        if newer.exists() {
            if let Ok(bytes) = std::fs::read(&newer) {
                if let Err(err) = atomic_write_bytes(&older, &bytes) {
                    log::warn!("Could not rotate settings backup {} -> {}: {err}", window[0], window[1]);
                }
            }
        }
    }
    if let Err(err) = atomic_write_bytes(&dir.join(SETTINGS_BACKUP_FILE_NAME), valid_previous_bytes) {
        log::warn!("Could not write settings backup {}: {err}", SETTINGS_BACKUP_FILE_NAME);
    }
}

fn persist_settings_atomically(dir: &Path, bytes: &[u8]) -> Result<(), String> {
    let path = dir.join(PATH);
    let previous_valid = std::fs::read(&path).ok().filter(|existing| is_valid(existing));
    if let Some(prev) = previous_valid.as_deref() {
        rotate_backup_ring(dir, prev);
    }
    atomic_write_bytes(&path, bytes).map_err(|err| format!("failed to write settings atomically: {err}"))?;
    // On the very first valid save (no prior settings.json), seed the backup ring with the new copy
    // so even a subsequent crash before a second save still has a valid recovery target.
    if previous_valid.is_none() && is_valid(bytes) {
        if let Err(err) = atomic_write_bytes(&dir.join(SETTINGS_BACKUP_FILE_NAME), bytes) {
            log::warn!("Could not seed initial settings backup: {err}");
        }
    }
    Ok(())
}

fn quarantine_damaged(dir: &Path, damaged_bytes: &[u8]) {
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let quarantine = dir.join(format!("{PATH}.corrupt-{stamp}"));
    if let Err(err) = atomic_write_bytes(&quarantine, damaged_bytes) {
        log::error!("Could not quarantine damaged settings.json to {}: {err}", quarantine.display());
    } else {
        log::error!("Quarantined damaged settings.json to {}", quarantine.display());
    }
}

/// Runs before `tauri-plugin-store` loads, which would otherwise start empty or fail on corrupt JSON.
/// Validates `settings.json` with the shared customization schema check, quarantines damaged copies,
/// and recovers from the newest valid slot in the 3-slot rolling backup ring.
pub(crate) fn restore_if_damaged(dir: &Path) {
    let path = dir.join(PATH);
    let current = match std::fs::read(&path) {
        Ok(bytes) => Some(bytes),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => None,
        Err(err) => {
            log::error!("Could not read settings.json: {err}");
            return;
        }
    };

    if let Some(bytes) = current.as_deref() {
        match validate_settings_json_bytes(bytes) {
            Ok(()) => return,
            Err(reason) => {
                log::error!("settings.json failed validation ({reason}); attempting recovery");
                quarantine_damaged(dir, bytes);
            }
        }
    }

    for backup_name in SETTINGS_BACKUP_RING_NAMES {
        let backup_path = dir.join(backup_name);
        let Ok(backup) = std::fs::read(&backup_path) else { continue };
        if !is_valid(&backup) {
            log::warn!("Settings backup {} is damaged; trying older slot", backup_name);
            continue;
        }
        match atomic_write_bytes(&path, &backup) {
            Ok(()) => {
                log::warn!("Restored settings.json from {}", backup_name);
                return;
            }
            Err(error) => {
                log::error!("Could not restore settings.json from {}: {error}", backup_name);
                return;
            }
        }
    }

    if current.is_some() {
        // When no backup exists in the ring (e.g., an empty `{}` file created before any settings
        // were persisted on a fresh install, or unrecoverable corruption), removing the primary
        // lets `LazyStore` initialize clean defaults on startup without crashing.
        log::error!("settings.json is damaged and no valid backup exists in ring; removing corrupt primary after quarantine");
        let _ = std::fs::remove_file(&path);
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

    let persist_result = (|| -> Result<(), String> {
        let mut map = Map::new();
        for (key, value) in store.entries() {
            map.insert(key, value);
        }
        let snapshot_bytes = serde_json::to_vec_pretty(&Value::Object(map))
            .map_err(|err| format!("failed to serialize settings: {err}"))?;
        match app.path().app_data_dir() {
            Ok(dir) => persist_settings_atomically(&dir, &snapshot_bytes),
            Err(err) => {
                log::warn!("Could not resolve app_data_dir for atomic settings write ({err}); falling back to store.save()");
                store.save().map_err(|save_err| save_err.to_string())
            }
        }
    })();

    if let Err(error) = persist_result {
        for (key, value) in previous.into_iter().rev() {
            if let Some(value) = value {
                store.set(key, value);
            } else {
                store.delete(key);
            }
        }
        return Err(error);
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

    fn temp_dir(label: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("quotabar-settings-{label}-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn truncated_empty_and_wrong_typed_settings_are_quarantined_and_restored() {
        let dir = temp_dir("recovery");
        let saved = br#"{"plugins":{"order":["codex:work"],"disabled":[]}}"#;
        persist_settings_atomically(&dir, saved).unwrap();
        assert_eq!(std::fs::read(dir.join(SETTINGS_BACKUP_FILE_NAME)).unwrap(), saved);

        // 1. Truncated JSON
        std::fs::write(dir.join(PATH), br#"{"plugins":{"ord"#).unwrap();
        restore_if_damaged(&dir);
        assert_eq!(std::fs::read(dir.join(PATH)).unwrap(), saved);

        // 2. Empty object `{}` (store-wipe symptom) must be rejected and restored
        std::fs::write(dir.join(PATH), b"{}").unwrap();
        restore_if_damaged(&dir);
        assert_eq!(std::fs::read(dir.join(PATH)).unwrap(), saved);

        // 3. Wrong-typed `plugins` must be rejected and restored
        std::fs::write(dir.join(PATH), br#"{"plugins":"corrupt"}"#).unwrap();
        restore_if_damaged(&dir);
        assert_eq!(std::fs::read(dir.join(PATH)).unwrap(), saved);

        // Quarantine file must exist
        let has_quarantine = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .any(|e| e.file_name().to_string_lossy().starts_with("settings.json.corrupt-"));
        assert!(has_quarantine, "damaged settings.json must be quarantined");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn pre_write_rolling_backup_ring_preserves_older_valid_copies() {
        let dir = temp_dir("ring");
        let v1 = br#"{"plugins":{"order":["claude"],"disabled":[]}}"#;
        let v2 = br#"{"plugins":{"order":["claude","codex"],"disabled":[]}}"#;
        let v3 = br#"{"plugins":{"order":["claude","codex","cursor"],"disabled":[]}}"#;

        persist_settings_atomically(&dir, v1).unwrap();
        persist_settings_atomically(&dir, v2).unwrap();
        persist_settings_atomically(&dir, v3).unwrap();

        // Pre-write rotation means current = v3, bak = v2, bak.1 = v1.
        assert_eq!(std::fs::read(dir.join(PATH)).unwrap(), v3);
        assert_eq!(std::fs::read(dir.join("settings.json.bak")).unwrap(), v2);
        assert_eq!(std::fs::read(dir.join("settings.json.bak.1")).unwrap(), v1);

        // Corrupt both primary and newest backup: must recover from bak.1 (v1).
        std::fs::write(dir.join(PATH), b"broken").unwrap();
        std::fs::write(dir.join("settings.json.bak"), b"also-broken").unwrap();
        restore_if_damaged(&dir);
        assert_eq!(std::fs::read(dir.join(PATH)).unwrap(), v1);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn missing_primary_with_valid_backup_is_restored() {
        let dir = temp_dir("missing-primary");
        let v1 = br#"{"plugins":{"order":["claude"],"disabled":[]}}"#;
        persist_settings_atomically(&dir, v1).unwrap();
        std::fs::remove_file(dir.join(PATH)).unwrap();

        restore_if_damaged(&dir);
        assert_eq!(std::fs::read(dir.join(PATH)).unwrap(), v1);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn empty_object_without_backup_ring_cleans_up_for_fresh_install() {
        let dir = temp_dir("fresh-empty");
        std::fs::write(dir.join(PATH), b"{}").unwrap();

        restore_if_damaged(&dir);
        assert!(!dir.join(PATH).exists(), "empty primary without backup should be removed cleanly");

        let _ = std::fs::remove_dir_all(&dir);
    }
}
