//! Temporary-home setup and engine refresh for shared provider fixtures.

use quotabar_core::engine_bridge;
use quotabar_engine::context::{RefreshContext, Scope};
use quotabar_engine::scan::ScanStore;
use quotabar_engine::host::{Host, LogLevel, SecureReadOutcome, SecureReadRequest};
use quotabar_engine::paths::{self, Paths};
use serde_json::Value;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::LazyLock;

use super::manifest::{FixtureCase, FixtureInput, safe_relative_path};

/// Deterministic fixture host: no OS credential store, no prompts, no persisted shell paths.
/// Fixture goldens must match on every OS and must never read a developer's real logins.
struct FixtureHost;

impl Host for FixtureHost {
    fn log(&self, _level: LogLevel, _tag: &str, _message: &str) {}
    fn log_level(&self) -> LogLevel {
        LogLevel::Error
    }
    fn secure_read(&self, _request: &SecureReadRequest) -> SecureReadOutcome {
        SecureReadOutcome::NotFound
    }
    fn secure_exists(&self, _service: &str) -> Option<bool> {
        Some(false)
    }
    fn known_roaming_app_data(&self) -> Option<PathBuf> {
        None
    }
    fn known_local_app_data(&self) -> Option<PathBuf> {
        None
    }
    fn allow_external_commands(&self) -> bool {
        false
    }
}

/// One static, isolated app-data and home pair. The engine's live provider instances capture
/// `paths::home()`/`paths::app_data()` on first use, so every fixture must use the same temporary
/// paths (cleared between cases) instead of reading the developer's real folders.
struct FixtureDirs {
    app_data: tempfile::TempDir,
    home: tempfile::TempDir,
}

static FIXTURE_DIRS: LazyLock<FixtureDirs> = LazyLock::new(|| {
    // SAFETY: Every test that reads the engine or this variable is marked `#[serial]`.
    unsafe {
        std::env::set_var(
            engine_bridge::PROVIDERS_ENV,
            "antigravity,claude,codex,copilot,cursor,devin,grok,hermes,opencode-go,openrouter,zai",
        )
    };
    let app_data = tempfile::tempdir().unwrap();
    let home = tempfile::tempdir().unwrap();
    assert!(engine_bridge::configure_once(app_data.path()));
    paths::configure(Paths {
        home: home.path().to_path_buf(),
        app_data: app_data.path().to_path_buf(),
    });
    quotabar_engine::host::set_host(std::sync::Arc::new(FixtureHost));
    FixtureDirs { app_data, home }
});

pub fn app_data() -> PathBuf {
    FIXTURE_DIRS.app_data.path().to_path_buf()
}

pub fn fixture_home() -> PathBuf {
    FIXTURE_DIRS.home.path().to_path_buf()
}

fn clear_dir(path: &Path) -> Result<(), String> {
    for entry in fs::read_dir(path)
        .map_err(|error| format!("cannot read {}: {error}", path.display()))?
    {
        let entry = entry.map_err(|error| format!("cannot read {}: {error}", path.display()))?;
        let target = entry.path();
        let result = if target.is_dir() {
            fs::remove_dir_all(&target)
        } else {
            fs::remove_file(&target)
        };
        if let Err(error) = result
            && error.kind() != std::io::ErrorKind::NotFound
        {
            return Err(format!("cannot remove {}: {error}", target.display()));
        }
    }
    Ok(())
}

pub fn repo_fixtures_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../fixtures/providers")
}

fn apply_input(case: &FixtureCase, home: &Path, input: &FixtureInput) -> Result<(), String> {
    match input {
        FixtureInput::SqliteSql {
            target,
            sql,
            source,
        } => {
            let sql = match (sql, source) {
                (Some(sql), None) => sql.clone(),
                (None, Some(source)) => {
                    let source = safe_relative_path(source, "source")?;
                    fs::read_to_string(case.manifest_dir.join(source))
                        .map_err(|error| format!("cannot read SQL source: {error}"))?
                }
                _ => return Err("sqlite-sql needs exactly one of sql or source".into()),
            };
            let target = home.join(safe_relative_path(target, "target")?);
            if let Some(parent) = target.parent() {
                fs::create_dir_all(parent).map_err(|error| error.to_string())?;
            }
            let database =
                rusqlite::Connection::open(&target).map_err(|error| error.to_string())?;
            database
                .execute_batch(&sql)
                .map_err(|error| error.to_string())?;
        }
        FixtureInput::WriteText { target, text } => {
            let target = home.join(safe_relative_path(target, "target")?);
            if let Some(parent) = target.parent() {
                fs::create_dir_all(parent).map_err(|error| error.to_string())?;
            }
            fs::write(&target, text).map_err(|error| error.to_string())?;
        }
        FixtureInput::Truncate { target, bytes } => {
            let target = home.join(safe_relative_path(target, "target")?);
            let file = fs::OpenOptions::new()
                .write(true)
                .open(&target)
                .map_err(|error| error.to_string())?;
            file.set_len(*bytes).map_err(|error| error.to_string())?;
        }
        FixtureInput::Remove { target } => {
            let target = home.join(safe_relative_path(target, "target")?);
            if let Err(error) = fs::remove_file(&target)
                && error.kind() != std::io::ErrorKind::NotFound
            {
                return Err(error.to_string());
            }
        }
    }
    Ok(())
}

/// Provider and credential environment variables cleared while a fixture runs, so a developer's
/// real logins or home paths can never leak into a golden.
const ISOLATED_ENV_VARS: &[&str] = &[
    "HOME",
    "USERPROFILE",
    "TZ",
    "APPDATA",
    "LOCALAPPDATA",
    "PATH",
    "CLAUDE_CONFIG_DIR",
    "CLAUDE_CODE_OAUTH_TOKEN",
    "CLAUDE_CODE_OAUTH_CLIENT_ID",
    "CLAUDE_CODE_CUSTOM_OAUTH_URL",
    "CLAUDE_LOCAL_OAUTH_API_BASE",
    "USER_TYPE",
    "XDG_CONFIG_HOME",
    "XDG_DATA_HOME",
    "XDG_CACHE_HOME",
    "XDG_STATE_HOME",
    "CODEX_HOME",
    "CODEX_ROUTER_STATE_DIR",
    "MODEL_ROUTER_STATE_DIR",
    "OPENUSAGE_CODEX_ROUTER_USAGE_EVENTS",
    "OPENUSAGE_CODEX_PROXY_USAGE_DB",
    "FCC_USAGE_DB",
    "MODEL_ROUTER_CHATGPT_ACCOUNT_POOL",
    "GH_CONFIG_DIR",
    "GITHUB_TOKEN",
    "GH_TOKEN",
    "CURSOR_HOME",
    "CURSOR_AGENT_HOME",
    "CURSOR_STATE_DB",
    "GROK_HOME",
    "OPENCODE_DATA_DIR",
    "QUOTABAR_OPENCODE_MUSE_SESSIONS",
    "QUOTABAR_OPENCODE_HISTORY_DIRS",
    "PI_CODING_AGENT_DIR",
    "PI_CODING_AGENT_SESSION_DIR",
    "QUOTABAR_REPLAY_HOME",
    "QUOTABAR_REPLAY_CODEX_HOMES",
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_AUTH_TOKEN",
    "OPENAI_API_KEY",
    "OPENROUTER_API_KEY",
    "OPENROUTER_KEY",
    "ZAI_API_KEY",
    "Z_AI_API_KEY",
    "GLM_API_KEY",
    "XAI_API_KEY",
];

fn reset_app_data() -> Result<(), String> {
    // Close the shared scan-cache SQLite connection first: Windows cannot delete open files.
    ScanStore::close_shared();
    clear_dir(&app_data())
}

pub fn run_case(case: &FixtureCase) -> Result<Value, String> {
    let home = FIXTURE_DIRS.home.path();
    reset_app_data()?;
    clear_dir(home)?;
    for (index, input) in case.manifest.inputs.iter().enumerate() {
        apply_input(case, home, input)
            .map_err(|error| format!("input[{index}] setup failed: {error}"))?;
    }
    let mut previous_env = Vec::new();
    for name in ISOLATED_ENV_VARS
        .iter()
        .copied()
        .chain(std::iter::once(case.manifest.home_env.as_str()))
    {
        previous_env.push((name, std::env::var_os(name)));
    }
    // SAFETY: Fixture tests are serial, so no other test reads env concurrently.
    unsafe {
        for name in ISOLATED_ENV_VARS {
            std::env::remove_var(name);
        }
        std::env::set_var("HOME", home);
        std::env::set_var("USERPROFILE", home);
        std::env::set_var("TZ", "UTC");
        std::env::set_var("APPDATA", home.join("AppData/Roaming"));
        std::env::set_var("LOCALAPPDATA", home.join("AppData/Local"));
        std::env::set_var(&case.manifest.home_env, home);
    }
    let result = (|| {
        let mut ctx = RefreshContext::new(Scope::Full);
        ctx.now = case.manifest.now;
        let snapshot =
            engine_bridge::refresh(&case.manifest.provider, &case.manifest.provider, ctx)
                .ok_or_else(|| {
                    format!(
                        "engine_bridge does not refresh provider {}",
                        case.manifest.provider
                    )
                })?;
        let output = engine_bridge::plugin_output(
            snapshot,
            &case.manifest.provider,
            &case.manifest.display_name,
            "icon.svg",
        );
        serde_json::to_value(output).map_err(|error| error.to_string())
    })();
    // SAFETY: Fixture tests are serial.
    unsafe {
        for (name, value) in previous_env.into_iter().rev() {
            match value {
                Some(value) => std::env::set_var(name, value),
                None => std::env::remove_var(name),
            }
        }
    }
    result
}
