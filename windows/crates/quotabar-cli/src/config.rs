//! CLI configuration — `~/.config/quotabar/config.toml` (or `--config` path)

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

/// Session-only overrides from CLI flags. They are not written to the config
/// file, and win over the file again after the TUI hot-reloads edits.
#[derive(Debug, Clone, Default)]
pub struct SessionOverrides {
    pub theme: Option<String>,
    pub refresh_sec: Option<u64>,
    pub no_mouse: bool,
}

impl SessionOverrides {
    pub fn apply(&self, config: &mut CliConfig) {
        if let Some(theme) = self.theme.as_deref().filter(|theme| !theme.is_empty()) {
            config.theme = theme.to_string();
        }
        if let Some(refresh_sec) = self.refresh_sec {
            config.refresh_sec = refresh_sec.max(1);
        }
        if self.no_mouse {
            config.mouse = false;
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CliConfig {
    /// Seconds between data probe cycles (ignored for effective probe when `low_power_mode` forces 10s).
    #[serde(default = "default_refresh_sec")]
    pub refresh_sec: u64,
    /// When true: 10s probes, 2s UI redraws, no animated transitions.
    #[serde(default)]
    pub low_power_mode: bool,
    #[serde(default = "default_theme")]
    pub theme: String,
    #[serde(default = "default_true")]
    pub mouse: bool,
    /// Left / center / right pane width ratios (sum should be 100).
    #[serde(default = "default_pane_ratios")]
    pub pane_ratios: [u16; 3],
    /// Sparkline / ring buffer depth (per provider) in the dashboard.
    #[serde(default = "default_history_capacity")]
    pub history_capacity: usize,
    /// Append each successful probe snapshot as JSONL under the data-local dir (see `history::history_jsonl_path`).
    #[serde(default)]
    pub persist_history: bool,
    /// CLI flag overrides for this process only; never serialized.
    #[serde(skip)]
    pub overrides: SessionOverrides,
}

fn default_refresh_sec() -> u64 {
    3
}

fn default_theme() -> String {
    "dark".into()
}

fn default_true() -> bool {
    true
}

fn default_pane_ratios() -> [u16; 3] {
    [22, 48, 30]
}

fn default_history_capacity() -> usize {
    120
}

impl Default for CliConfig {
    fn default() -> Self {
        Self {
            refresh_sec: default_refresh_sec(),
            low_power_mode: false,
            theme: default_theme(),
            mouse: default_true(),
            pane_ratios: default_pane_ratios(),
            history_capacity: default_history_capacity(),
            persist_history: false,
            overrides: SessionOverrides::default(),
        }
    }
}

impl CliConfig {
    pub fn config_path() -> PathBuf {
        dirs::config_dir()
            .unwrap_or_else(|| PathBuf::from("."))
            .join("quotabar")
            .join("config.toml")
    }

    /// Default path or `--config` override.
    pub fn resolve_path(override_path: Option<PathBuf>) -> PathBuf {
        override_path.unwrap_or_else(|| Self::config_path())
    }

    /// Load from default XDG path (see `config_path`).
    #[allow(dead_code)]
    pub fn load() -> Self {
        Self::load_from_path(&Self::config_path())
    }

    /// Read and parse the config file. `Ok(None)` means the file does not exist;
    /// `Err` means it exists but could not be read or parsed.
    pub fn try_load_from_path(path: &Path) -> std::result::Result<Option<CliConfig>, String> {
        if !path.exists() {
            return Ok(None);
        }
        let text = std::fs::read_to_string(path)
            .map_err(|error| format!("could not read {}: {error}", path.display()))?;
        toml::from_str::<CliConfig>(&text)
            .map(Some)
            .map_err(|error| format!("invalid TOML in {}: {error}", path.display()))
    }

    pub fn load_from_path(path: &Path) -> Self {
        match Self::try_load_from_path(path) {
            Ok(Some(config)) => config,
            Ok(None) => Self::default(),
            Err(error) => {
                log::warn!("Ignoring config file: {error}");
                Self::default()
            }
        }
    }

    /// Merge session overrides from CLI (non-None fields win).
    pub fn merge_cli_overrides(
        mut self,
        theme: Option<&str>,
        refresh_sec: Option<u64>,
        no_mouse: bool,
    ) -> Self {
        if let Some(theme) = theme.filter(|theme| !theme.is_empty()) {
            self.overrides.theme = Some(theme.to_string());
        }
        if let Some(refresh_sec) = refresh_sec {
            self.overrides.refresh_sec = Some(refresh_sec.max(1));
        }
        if no_mouse {
            self.overrides.no_mouse = true;
        }
        self.apply_session_overrides();
        self
    }

    /// Re-apply this session's CLI overrides after loading the config file again.
    pub fn apply_session_overrides(&mut self) {
        let overrides = self.overrides.clone();
        overrides.apply(self);
    }

    pub fn save_to(&self, path: &Path) -> Result<()> {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)
                .with_context(|| format!("create_dir_all {:?}", parent))?;
        }
        let serialized = toml::to_string_pretty(self).context("serialize config")?;
        // Write beside the target and rename so an interrupted save cannot
        // leave a truncated file that would revert the user's settings.
        let file_name = path
            .file_name()
            .and_then(|name| name.to_str())
            .unwrap_or("config.toml");
        let temporary = path.with_file_name(format!(".{file_name}.{}.tmp", std::process::id()));
        if let Err(error) = std::fs::write(&temporary, serialized) {
            let _ = std::fs::remove_file(&temporary);
            return Err(error).with_context(|| format!("write {:?}", temporary));
        }
        if let Err(error) = std::fs::rename(&temporary, path) {
            let _ = std::fs::remove_file(&temporary);
            return Err(error).with_context(|| format!("replace {:?}", path));
        }
        Ok(())
    }

    #[allow(dead_code)]
    pub fn save(&self) -> Result<()> {
        self.save_to(&Self::config_path())
    }

    pub fn effective_probe_sec(&self) -> u64 {
        if self.low_power_mode {
            10
        } else {
            self.refresh_sec.max(1)
        }
    }

    pub fn ui_tick_ms(&self) -> u64 {
        if self.low_power_mode {
            2000
        } else {
            500
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "quotabar-cli-config-{name}-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .expect("clock")
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).expect("temp dir");
        dir
    }

    #[test]
    fn invalid_config_reports_error_and_missing_is_none() {
        let dir = temp_dir("invalid");
        let path = dir.join("config.toml");
        std::fs::write(&path, "refresh_sec = \"not-a-number\"\n").expect("write");
        assert!(CliConfig::try_load_from_path(&path).is_err());
        assert!(CliConfig::try_load_from_path(&dir.join("missing.toml"))
            .expect("missing is ok")
            .is_none());
        let loaded = CliConfig::load_from_path(&path);
        assert_eq!(loaded.refresh_sec, default_refresh_sec());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn session_overrides_survive_reload_from_disk() {
        let dir = temp_dir("overrides");
        let path = dir.join("config.toml");
        let mut on_disk = CliConfig {
            theme: "light".into(),
            refresh_sec: 9,
            ..CliConfig::default()
        };
        std::fs::write(&path, toml::to_string_pretty(&on_disk).expect("serialize"))
            .expect("write");
        let initial =
            CliConfig::load_from_path(&path).merge_cli_overrides(Some("dark"), Some(4), true);
        assert_eq!(initial.theme, "dark");
        assert_eq!(initial.refresh_sec, 4);
        assert!(!initial.mouse);

        on_disk.refresh_sec = 15;
        on_disk.low_power_mode = true;
        std::fs::write(&path, toml::to_string_pretty(&on_disk).expect("serialize"))
            .expect("write");
        let mut reloaded = CliConfig::try_load_from_path(&path)
            .expect("reload parses")
            .expect("file exists");
        reloaded.overrides = initial.overrides.clone();
        reloaded.apply_session_overrides();
        assert_eq!(reloaded.theme, "dark");
        assert_eq!(reloaded.refresh_sec, 4);
        assert!(!reloaded.mouse);
        assert!(reloaded.low_power_mode, "file edits outside overrides apply");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn save_round_trips_without_writing_session_overrides_or_temp_files() {
        let dir = temp_dir("save");
        let path = dir.join("config.toml");
        let mut config = CliConfig::default();
        config.refresh_sec = 7;
        config.theme = "light".into();
        config.overrides = SessionOverrides {
            theme: Some("dark".into()),
            refresh_sec: Some(3),
            no_mouse: true,
        };
        config.save_to(&path).expect("save");
        let loaded = CliConfig::load_from_path(&path);
        assert_eq!(loaded.refresh_sec, 7);
        assert_eq!(loaded.theme, "light");
        let entries: Vec<_> = std::fs::read_dir(&dir)
            .expect("read dir")
            .flatten()
            .map(|entry| entry.file_name())
            .collect();
        assert_eq!(entries.len(), 1, "leftover temp files: {entries:?}");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
