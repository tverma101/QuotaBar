#[cfg(any(target_os = "linux", target_os = "macos", test))]
use std::path::Path;
#[cfg(any(target_os = "linux", test))]
use std::path::PathBuf;
#[cfg(any(target_os = "linux", target_os = "macos"))]
use std::process::{Command, Stdio};

#[cfg(any(target_os = "linux", test))]
const FREEDESKTOP_STEREO: &str = "/usr/share/sounds/freedesktop/stereo";

/// Maps macOS alert names (shared with settings UI) to freedesktop sound files on Linux.
#[cfg(any(target_os = "linux", test))]
fn linux_sound_candidates(sound: &str) -> &'static [&'static str] {
    match sound {
        "Basso" => &["dialog-warning.oga", "complete.oga"],
        "Ping" => &["bell.oga", "message-new-instant.oga"],
        "Funk" => &["complete.oga", "message.oga"],
        "Frog" => &["message.oga", "complete.oga"],
        "Tink" => &["message-new-instant.oga", "bell.oga"],
        "Pop" => &["message.oga", "bell.oga"],
        "Bottle" => &["complete.oga", "device-added.oga"],
        "Blow" => &["audio-volume-change.oga", "bell.oga"],
        "Glass" => &["bell.oga", "complete.oga"],
        "Hero" => &["complete.oga", "service-login.oga"],
        "Morse" => &["phone-outgoing-calling.oga", "bell.oga"],
        "Purr" => &["message-new-instant.oga", "message.oga"],
        "Submarine" => &["suspend-error.oga", "complete.oga"],
        "Sosumi" => &["window-attention.oga", "dialog-warning.oga"],
        _ => &["complete.oga", "bell.oga"],
    }
}

#[cfg(any(target_os = "linux", test))]
fn first_existing_sound(candidates: &[&str]) -> Option<PathBuf> {
    let dirs = [
        FREEDESKTOP_STEREO,
        "/usr/share/sounds/gnome/default/alerts",
    ];
    for dir in dirs {
        for name in candidates {
            let path = Path::new(dir).join(name);
            if path.is_file() {
                return Some(path);
            }
        }
    }
    None
}

#[cfg(target_os = "linux")]
fn play_linux(sound: &str) -> Result<(), String> {
    let path = first_existing_sound(linux_sound_candidates(sound))
        .ok_or_else(|| format!("no sound file found for '{sound}'"))?;

    let paplay = Command::new("paplay")
        .arg(&path)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map_err(|e| format!("paplay failed: {e}"))?;

    if paplay.success() {
        Ok(())
    } else {
        Err(format!("paplay exited with status {}", paplay))
    }
}

#[cfg(target_os = "macos")]
fn play_macos(sound: &str) -> Result<(), String> {
    let path = format!("/System/Library/Sounds/{sound}.aiff");
    if !Path::new(&path).is_file() {
        return Err(format!("sound file not found: {path}"));
    }
    let status = Command::new("afplay")
        .arg(&path)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map_err(|e| format!("afplay failed: {e}"))?;
    if status.success() {
        Ok(())
    } else {
        Err(format!("afplay exited with status {}", status))
    }
}

/// `MessageBeep` flags for MB_ICONHAND / MB_ICONQUESTION / MB_ICONEXCLAMATION / MB_ICONASTERISK.
#[cfg(any(target_os = "windows", test))]
fn windows_beep_kind(sound: &str) -> u32 {
    const HAND: u32 = 0x10;
    const QUESTION: u32 = 0x20;
    const EXCLAMATION: u32 = 0x30;
    const ASTERISK: u32 = 0x40;
    match sound {
        "Basso" => HAND,
        "Hero" => EXCLAMATION,
        "Sosumi" => QUESTION,
        "Ping" | "Pop" | "Tink" => ASTERISK,
        _ => ASTERISK,
    }
}

/// Play the matching Windows system sound through `MessageBeep`, the same call
/// behind `SystemSounds.Play()`. Spawning PowerShell delayed each alert by about
/// a second and left a short-lived process behind.
#[cfg(target_os = "windows")]
fn play_windows(sound: &str) -> Result<(), String> {
    #[link(name = "user32")]
    unsafe extern "system" {
        fn MessageBeep(u_type: u32) -> i32;
    }
    // SAFETY: MessageBeep takes only an integer sound flag and no pointers.
    if unsafe { MessageBeep(windows_beep_kind(sound)) } != 0 {
        Ok(())
    } else {
        Err("Windows could not play the alert sound".to_string())
    }
}

/// Plays the usage-alert sound locally (Linux: paplay; macOS: afplay; Windows: MessageBeep).
#[tauri::command]
pub async fn play_usage_alert_sound(sound: String) -> Result<(), String> {
    // Starting the Linux/macOS player and waiting for it can take a second or
    // more; keep that off the main thread.
    tauri::async_runtime::spawn_blocking(move || play_usage_alert_sound_blocking(sound))
        .await
        .map_err(|e| e.to_string())?
}

fn play_usage_alert_sound_blocking(sound: String) -> Result<(), String> {
    let trimmed = sound.trim();
    if trimmed.is_empty() {
        return Err("empty sound name".to_string());
    }

    #[cfg(target_os = "linux")]
    {
        return play_linux(trimmed);
    }
    #[cfg(target_os = "macos")]
    {
        return play_macos(trimmed);
    }
    #[cfg(target_os = "windows")]
    {
        return play_windows(trimmed);
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "windows")))]
    {
        let _ = trimmed;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_beep_kind_maps_alert_names() {
        assert_eq!(windows_beep_kind("Basso"), 0x10);
        assert_eq!(windows_beep_kind("Hero"), 0x30);
        assert_eq!(windows_beep_kind("Sosumi"), 0x20);
        assert_eq!(windows_beep_kind("Ping"), 0x40);
        assert_eq!(windows_beep_kind("Unknown"), 0x40);
    }

    #[test]
    fn linux_candidates_resolve_on_freedesktop() {
        if !Path::new(FREEDESKTOP_STEREO).is_dir() {
            return;
        }
        let path = first_existing_sound(linux_sound_candidates("Ping"));
        assert!(path.is_some(), "expected bell.oga on freedesktop systems");
    }
}
