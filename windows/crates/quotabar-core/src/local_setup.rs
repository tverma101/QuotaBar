//! Finds provider setups on this computer, for the "Setup found" hint in Customize.
//! Checks only that files and settings exist. Never reads a login and never uses the network.

use crate::plugin_engine::host_api::resolve_env_value;
use std::path::{Path, PathBuf};

/// `~` is the home folder, `%L` Local AppData and `%R` Roaming AppData.
const FILES: &[(&str, &[&str])] = &[
    ("amp", &["~/.local/share/amp/secrets.json", "%L/amp/secrets.json"]),
    ("antigravity", &["~/.gemini/antigravity/conversations", "~/.config/antigravity/conversations"]),
    ("antigravity-cli", &["~/.gemini/antigravity-cli/conversations"]),
    ("claude", &["~/.claude/.credentials.json", "~/.claude/projects"]),
    ("codex", &["~/.codex/auth.json", "~/.codex/sessions", "~/.config/codex/auth.json"]),
    ("command-code", &["~/.commandcode/auth.json"]),
    ("copilot", &[
        "%L/github-copilot/apps.json", "%L/github-copilot/hosts.json", "~/.config/github-copilot/apps.json",
        "~/.config/github-copilot/hosts.json", "%R/GitHub CLI/hosts.yml", "~/.config/gh/hosts.yml",
    ]),
    ("devin", &[
        "%L/devin/credentials.toml", "%L/cognition/credentials.toml", "~/.local/share/devin/credentials.toml",
        "~/.local/share/cognition/credentials.toml", "%R/Devin/User/globalStorage/state.vscdb",
        "%R/Windsurf/User/globalStorage/state.vscdb",
    ]),
    ("factory", &["~/.factory/auth.v2.file", "~/.factory/auth.v2.keyring", "~/.factory/auth.encrypted", "~/.factory/auth.json"]),
    ("freebuff", &["~/.config/manicode/credentials.json"]),
    ("grok", &["~/.grok/auth.json", "~/.grok/sessions"]),
    ("jetbrains-ai-assistant", &["~/.junie/secure_credentials.json", "~/.junie/sessions"]),
    ("kimi", &["~/.kimi-code/credentials/kimi-code.json", "~/.kimi/credentials/kimi-code.json"]),
    ("kiro", &["~/.aws/sso/cache/kiro-auth-token.json", "%R/Kiro/User/globalStorage/state.vscdb"]),
    ("muse", &["~/.local/share/muse/sessions"]),
    ("opencode-go", &["~/.local/share/opencode/auth.json", "~/.local/share/opencode/opencode.db"]),
    ("openrouter", &["~/.config/openrouter/key.json", "~/.config/quotabar/openrouter.json"]),
    ("perplexity", &["%L/Perplexity/Cache/Cache.db", "%R/Perplexity/Cache/Cache.db"]),
    ("zai", &["~/.config/zai/key.json", "~/.config/quotabar/zai.json"]),
];

/// A folder setting names the file expected inside it; an API key names none.
const SETTINGS: &[(&str, &str, Option<&str>)] = &[
    ("claude", "CLAUDE_CONFIG_DIR", Some("projects")),
    ("codex", "CODEX_HOME", Some("auth.json")),
    ("codex", "CODEX_HOME", Some("sessions")),
    ("kimi", "KIMI_CODE_HOME", Some("credentials/kimi-code.json")),
    ("amp", "AMP_API_KEY", None),
    ("command-code", "COMMAND_CODE_API_KEY", None),
    ("crofai", "CROFAI_API_KEY", None),
    ("deepseek", "DEEPSEEK_API_KEY", None),
    ("fireworks-ai", "FIREWORKS_API_KEY", None),
    ("minimax", "MINIMAX_API_KEY", None),
    ("neuralwatt", "NEURALWATT_API_KEY", None),
    ("ollama", "OLLAMA_API_KEY", None),
    ("openrouter", "OPENROUTER_API_KEY", None),
    ("synthetic", "SYNTHETIC_API_KEY", None),
    ("zai", "ZAI_API_KEY", None),
];

pub fn detected_providers() -> Vec<String> {
    let mut found = detect(
        dirs::home_dir().as_deref(),
        dirs::data_local_dir().as_deref(),
        dirs::config_dir().as_deref(),
        resolve_env_value,
    );
    use crate::cursor_paths::{CursorInstall, has_local_setup_for};
    for (id, install) in [
        ("cursor", CursorInstall::Stable),
        ("cursor-nightly", CursorInstall::Nightly),
    ] {
        if has_local_setup_for(install) {
            found.push(id.into());
        }
    }
    found
}

fn detect(
    home: Option<&Path>,
    local: Option<&Path>,
    roaming: Option<&Path>,
    setting: impl Fn(&str) -> Option<String>,
) -> Vec<String> {
    let locate = |path: &str| -> Option<PathBuf> {
        let (root, rest) = path.split_once('/')?;
        Some(match root { "~" => home?, "%L" => local?, _ => roaming? }.join(rest))
    };
    let mut found: Vec<String> = Vec::new();
    for (id, paths) in FILES {
        if paths.iter().filter_map(|path| locate(path)).any(|path| path.exists()) {
            found.push((*id).into());
        }
    }
    for (id, name, inside) in SETTINGS {
        if found.iter().any(|known| known == id) {
            continue;
        }
        let Some(value) = setting(name).filter(|value| !value.trim().is_empty()) else { continue };
        if inside.is_none_or(|inside| Path::new(value.trim()).join(inside).exists()) {
            found.push((*id).into());
        }
    }
    if home.is_some_and(|home| {
        quotabar_engine::providers::hermes::scanner::state_db_path_for(home, &setting).is_file()
    }) {
        found.push("hermes".into());
    }
    found
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_setups_in_windows_folders_and_settings() {
        let dir = tempfile::tempdir().unwrap();
        let at = |path: &str| dir.path().join(path);
        for file in ["home/.grok/auth.json", "local/github-copilot/apps.json", "codex/auth.json"] {
            std::fs::create_dir_all(at(file).parent().unwrap()).unwrap();
            std::fs::write(at(file), "{}").unwrap();
        }
        let codex_home = at("codex").to_string_lossy().to_string();
        let found = detect(Some(&at("home")), Some(&at("local")), Some(&at("roaming")), |name| match name {
            "CODEX_HOME" => Some(codex_home.clone()),
            "ZAI_API_KEY" => Some("key".into()),
            "OPENROUTER_API_KEY" => Some("  ".into()),
            _ => None,
        });
        assert_eq!(found, ["copilot", "grok", "codex", "zai"]);
    }

    #[test]
    fn every_entry_names_a_bundled_provider() {
        let plugins = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../plugins");
        for id in FILES.iter().map(|entry| entry.0).chain(SETTINGS.iter().map(|entry| entry.0)) {
            assert!(plugins.join(id).join("plugin.json").exists(), "{id}");
        }
    }

    #[test]
    fn hermes_setup_follows_the_selected_shared_source() {
        let root = tempfile::tempdir().unwrap();
        let home = root.path();
        let fallback = home.join(".hermes/state.db");
        std::fs::create_dir_all(fallback.parent().unwrap()).unwrap();
        std::fs::write(&fallback, []).unwrap();
        let discover = |value: Option<&str>| {
            detect(Some(home), None, None, |name| {
                if name == "HERMES_HOME" { value.map(str::to_owned) } else { None }
            }).iter().any(|id| id == "hermes")
        };
        assert!(discover(None));
        assert!(discover(Some("  ")));
        assert!(
            !discover(Some("~/selected")),
            "an explicit missing profile suppresses stale defaults"
        );
        let selected = home.join("selected/state.db");
        std::fs::create_dir_all(selected.parent().unwrap()).unwrap();
        std::fs::write(&selected, []).unwrap();
        assert!(
            discover(Some(" ~/selected ")),
            "the selected source expands the home directory"
        );
        std::fs::remove_file(selected).unwrap();
        assert!(
            !discover(Some("~/selected")),
            "removing the selected source cannot revive old history"
        );
    }
}
