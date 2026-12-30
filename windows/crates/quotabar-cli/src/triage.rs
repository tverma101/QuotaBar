//! `quotabar-cli triage`: write the facts a coding agent needs to diagnose QuotaBar on this computer.

use anyhow::{Context, Result};
use std::path::{Path, PathBuf};

pub const PLAYBOOK_URL: &str =
    "https://raw.githubusercontent.com/tverma101/QuotaBar/main/.github/triage/PLAYBOOK.md";
const APP_ID: &str = "com.tverma101.quotabar";
const AGENTS: [&str; 5] = ["claude", "codex", "cursor-agent", "opencode", "grok"];

pub fn run(print: bool) -> Result<()> {
    let home = dirs::home_dir().context("Could not find your home directory")?;
    let app_data = super::resolve_install_paths()?.app_data;
    let path_var = std::env::var_os("PATH").unwrap_or_default();
    let agents = installed_agents(&std::env::split_paths(&path_var).collect::<Vec<_>>());
    let report = context(&home, &app_data, log_dir(&home).as_deref(), &agents);
    if print {
        print!("{report}");
        return Ok(());
    }
    let file = std::env::temp_dir().join("quotabar-triage.md");
    std::fs::write(&file, report).with_context(|| format!("Could not save {}", file.display()))?;
    println!("Saved {}\n", file.display());
    println!("Start your coding agent with:");
    println!("  {} \"Read {} and follow it\"\n", agents.first().unwrap_or(&"claude"), file.display());
    println!("Nothing was sent. What your agent reads goes to the company that runs it.");
    Ok(())
}

/// Where the desktop app's Tauri log folder is on each system.
fn log_dir(home: &Path) -> Option<PathBuf> {
    if cfg!(target_os = "macos") {
        return Some(home.join("Library/Logs").join(APP_ID));
    }
    dirs::data_local_dir().map(|dir| dir.join(APP_ID).join("logs"))
}

fn installed_agents(path: &[PathBuf]) -> Vec<&'static str> {
    let extensions: &[&str] = if cfg!(windows) { &["exe", "cmd"] } else { &[""] };
    AGENTS.into_iter()
        .filter(|name| path.iter().any(|dir| {
            extensions.iter().any(|extension| dir.join(name).with_extension(extension).is_file())
        }))
        .collect()
}

/// The reader may paste this into a public issue, so the home folder never appears in it.
fn tilde(path: &Path, home: &Path) -> String {
    match path.strip_prefix(home) {
        Ok(rest) => Path::new("~").join(rest).display().to_string(),
        Err(_) => path.display().to_string(),
    }
}

fn found(path: &Path, home: &Path) -> String {
    format!("`{}`{}", tilde(path, home), if path.is_dir() { "" } else { " (not found)" })
}

fn context(home: &Path, app_data: &Path, logs: Option<&Path>, agents: &[&str]) -> String {
    let agents = if agents.is_empty() { "none found".to_owned() } else { agents.join(", ") };
    let logs = logs.map_or_else(|| "unknown".to_owned(), |path| found(path, home));
    format!(
        "# QuotaBar Triage\n\n\
         Diagnose QuotaBar on this computer. Fetch the playbook and follow it: {PLAYBOOK_URL}\n\n\
         If you cannot fetch it: ask the user what went wrong, investigate without changing anything, never read \
         or print credentials, and post nothing without the user's yes to the complete text.\n\n\
         ## Facts\n\n\
         - Command: `quotabar-cli` {version}. The desktop app can be a different version.\n\
         - System: {os} {arch}\n\
         - App data: {data}\n\
         - Logs: {logs}\n\
         - Coding tools on PATH: {agents}\n",
        version = env!("CARGO_PKG_VERSION"),
        os = std::env::consts::OS,
        arch = std::env::consts::ARCH,
        data = found(app_data, home),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("quotabar-triage-test-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn context_names_folders_without_the_home_path() {
        let home = scratch("context");
        let data = home.join("data");
        std::fs::create_dir(&data).unwrap();
        let text = context(&home, &data, Some(&home.join("logs")), &["codex"]);
        assert!(!text.contains(&home.display().to_string()), "{text}");
        assert!(text.contains(PLAYBOOK_URL));
        assert!(text.contains(&format!("App data: `{}`\n", Path::new("~").join("data").display())));
        assert!(text.contains(&format!("Logs: `{}` (not found)", Path::new("~").join("logs").display())));
        assert!(text.contains("PATH: codex"));
        std::fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn finds_only_installed_agents() {
        let dir = scratch("agents");
        assert!(installed_agents(&[dir.clone()]).is_empty());
        std::fs::write(dir.join(if cfg!(windows) { "codex.cmd" } else { "codex" }), "").unwrap();
        assert_eq!(installed_agents(&[dir.clone()]), ["codex"]);
        std::fs::remove_dir_all(dir).unwrap();
    }
}
