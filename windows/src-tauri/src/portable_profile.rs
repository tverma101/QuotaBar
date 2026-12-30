use std::fs::{self, File};
use std::io::{self, Read};
use tauri::WebviewWindow;
use tauri_plugin_dialog::DialogExt;

const MAX_PROFILE_BYTES: u64 = 256 * 1024;

/// The renderer never supplies a path. The native picker grants access to a single profile.
#[tauri::command]
pub(crate) async fn read_portable_profile(window: WebviewWindow) -> Result<Option<String>, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let selected = window
            .dialog()
            .file()
            .set_parent(&window)
            .set_title("Import QuotaBar Profile")
            .add_filter("QuotaBar JSON Profile", &["json"])
            .blocking_pick_file();
        let Some(selected) = selected else {
            return Ok(None);
        };
        let path = selected
            .into_path()
            .map_err(|_| "Choose a local JSON profile.".to_string())?;
        let file = fs::metadata(&path)
            .and_then(|metadata| {
                if metadata.is_file() {
                    File::open(&path)
                } else {
                    Err(io::Error::new(
                        io::ErrorKind::InvalidInput,
                        "Expected a file",
                    ))
                }
            })
            .map_err(|error| {
                log::warn!("Could not open customization profile: {}", error.kind());
                "Couldn't read the profile. Choose a readable JSON file.".to_string()
            })?;
        read_profile(file).map(Some)
    })
    .await
    .map_err(|error| {
        log::warn!("Customization profile picker failed: {error}");
        "Couldn't open the profile picker.".to_string()
    })?
}

fn read_profile(file: impl Read) -> Result<String, String> {
    let mut contents = Vec::new();
    file.take(MAX_PROFILE_BYTES + 1)
        .read_to_end(&mut contents)
        .map_err(|error| {
            log::warn!("Could not read customization profile: {}", error.kind());
            "Couldn't read the profile. Choose a readable JSON file.".to_string()
        })?;
    if contents.len() as u64 > MAX_PROFILE_BYTES {
        return Err("Choose a profile under 256 KB.".into());
    }
    String::from_utf8(contents).map_err(|_| "Choose a UTF-8 JSON profile.".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn profile_reader_checks_size_and_encoding() {
        assert_eq!(read_profile(&b"{}"[..]).unwrap(), "{}");
        assert!(read_profile(&[0xff][..]).unwrap_err().contains("UTF-8"));
        assert!(
            read_profile(io::repeat(b'x'))
                .unwrap_err()
                .contains("under 256 KB")
        );
    }
}
