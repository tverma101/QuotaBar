use anyhow::{bail, Context, Result};
use quotabar_core::provider_customization::{self as exchange, Request};
use std::{
    fs,
    path::PathBuf,
    process::Command,
    thread,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

pub fn run(args: &[String]) -> Result<()> {
    let request = Request::parse(args)?;
    let app_data = super::resolve_install_paths()?.app_data;
    // The desktop app sits beside the CLI: QuotaBar.exe on Windows, `quotabar` elsewhere.
    let gui_name = if cfg!(windows) {
        "QuotaBar.exe"
    } else {
        "quotabar"
    };
    let exe = std::env::current_exe()?.with_file_name(gui_name);
    if !exe.is_file() {
        bail!("Run customization using the CLI installed alongside the QuotaBar desktop app.");
    }
    let nonce = SystemTime::now().duration_since(UNIX_EPOCH)?.as_nanos();
    let id = format!("{}-{nonce}", std::process::id());
    let dir = exchange::directory(&app_data, &id)?;
    if let Some(parent) = dir.parent() {
        fs::create_dir_all(parent)?;
    }
    fs::create_dir(&dir)?;
    let _cleanup = Cleanup(dir.clone());
    fs::write(dir.join("request.json"), serde_json::to_vec(&request)?)?;
    Command::new(exe)
        .args([exchange::FLAG, &id])
        .spawn()
        .context("Could not open QuotaBar")?;
    let deadline = Instant::now() + Duration::from_secs(15);
    let reply = dir.join("response.json");
    while Instant::now() < deadline {
        match fs::read(&reply) {
            Ok(data) => {
                let value: serde_json::Value = serde_json::from_slice(&data)?;
                if value["schema"] != exchange::SCHEMA {
                    bail!("Unsupported customization response.");
                }
                if let Some(error) = value["error"].as_str() {
                    bail!("{error}");
                }
                println!("{}", serde_json::to_string_pretty(&value)?);
                return Ok(());
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                thread::sleep(Duration::from_millis(50))
            }
            Err(error) => return Err(error.into()),
        }
    }
    bail!("QuotaBar did not respond. Open the updated app and try again.")
}

struct Cleanup(PathBuf);
impl Drop for Cleanup {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
