# Provider paths on macOS and Windows

The shared engine resolves each provider's files from the configured home directory
(`paths::configure`). Windows passes `%USERPROFILE%`; macOS passes the user's home folder.
Environment values come from the host (`host::env_var`). On Windows the host checks the process
environment first, then a path saved in the registry (`windows_environment::persisted_path`).

## Path helpers

`Rust/quotabar-engine/src/paths.rs` holds the shared rules:

- `Platform` selects macOS, Windows, or Linux. Tests pass it explicitly, so macOS tests cover
  Windows rules without reading real user folders.
- `known_roaming_app_data` and `known_local_app_data` read the redirected Windows known folders
  through the host. They return `None` on other systems, and a test host can return `None` so
  fixtures never read the developer's folders. External CLI launch (Antigravity's `agy`) is also
  gated by the host and disabled in fixture hosts.
- `roaming_app_data_for` and `local_app_data_for` choose the known folder first, then
  `%APPDATA%` / `%LOCALAPPDATA%`, then `~/AppData/Roaming` / `~/AppData/Local`.
- `app_support_candidates_for` mirrors the Windows plugin host's `firstExistingAppSupport` order:
  redirected Roaming AppData, `~/AppData/Roaming`, `~/.config`, then
  `~/Library/Application Support`. macOS and Linux keep `~/.config`,
  `~/Library/Application Support`, then `~/AppData/Roaming`. Relative paths with `..`, a drive
  prefix, or an empty segment are rejected.
- `config_paths_for` keeps the existing `~/.config` paths on macOS/Linux. On Windows it tries each
  Windows app-support candidate for the first filename before moving to the next filename.

## Provider matrix

| Provider | macOS / Linux roots | Windows roots and fallback order | Environment overrides |
| --- | --- | --- | --- |
| Antigravity | `~/.gemini/antigravity*/conversations`, `~/.config/antigravity/conversations`, `~/.t3/userdata/providers/antigravity/<instance>/antigravity-acp/conversations` | Same profile-relative roots under `%USERPROFILE%` | `PATH` for the official `agy` CLI; Windows also checks `%LOCALAPPDATA%\Programs\Antigravity\agy.exe` and nearby folders |
| Claude | Credentials: `~/.claude`; logs: `$XDG_CONFIG_HOME/claude` (default `~/.config/claude`), `~/.claude`, and Cowork folders under `~/Library/Application Support/Claude` | Same CLI roots under `%USERPROFILE%`. Desktop: `%LOCALAPPDATA%\Claude-Data\claude_pzs8sxrjxfjjc`, `%LOCALAPPDATA%\Packages\Claude_pzs8sxrjxfjjc\LocalCache\Roaming\Claude`, redirected Roaming AppData `Claude`, with profile fallbacks (`~/AppData/Roaming`, `~/.config`, `~/Library/Application Support`) only when resolving the app-support fallback | `CLAUDE_CONFIG_DIR` (first), `XDG_CONFIG_HOME`; `CLAUDE_CONFIG_DIR` is also read from the saved Windows environment |
| Codex | `CODEX_HOME`, else `~/.config/codex`, then `~/.codex` for `auth.json`; logs, Router, and FCC files live under `~/.codex` and `~/.fcc` | Same profile-relative roots under `%USERPROFILE%` | `CODEX_HOME` (first; also saved in the Windows environment), `OPENUSAGE_CODEX_PROXY_USAGE_DB`, `FCC_USAGE_DB`, `OPENUSAGE_CODEX_ROUTER_USAGE_EVENTS`, `CODEX_ROUTER_STATE_DIR`, `MODEL_ROUTER_STATE_DIR`, `MODEL_ROUTER_CHATGPT_ACCOUNT_POOL` |
| Copilot | `~/.config/github-copilot/apps.json`, then `hosts.json`; `~/.config/gh/hosts.yml` or the `gh:github.com` credential item | Editor: `%LOCALAPPDATA%\github-copilot\apps.json` / `hosts.json`, else `~/.config/github-copilot` files. GitHub CLI: saved `GH_CONFIG_DIR`, else redirected Roaming AppData `GitHub CLI\hosts.yml`, `~/AppData/Roaming/GitHub CLI\hosts.yml`, then `~/.config/gh/hosts.yml` | `GH_CONFIG_DIR` (also saved in the Windows environment); `gh:github.com` credential item |
| Cursor | `~/Library/Application Support/Cursor/User/globalStorage/state.vscdb` on macOS; `~/.config/Cursor/...` on Linux; Keychain items `cursor-access-token` and `cursor-refresh-token` | App-support candidates for `Cursor/User/globalStorage/state.vscdb` (redirected Roaming, `~/AppData/Roaming`, `~/.config`, `~/Library/Application Support`), first existing else redirected Roaming. Plaintext CLI login checks `Cursor/auth.json` then `cursor/auth.json` through the same candidates | None in the engine; the native Windows scanner also accepts `CURSOR_STATE_DB` |
| Devin | Credentials: `$XDG_DATA_HOME/devin/credentials.toml` (default `~/.local/share`), then `cognition/credentials.toml`; IDE state: platform app support for `Devin`, `Devin - Next`, `Windsurf` | Credentials: app-support candidates for `devin/credentials.toml`, then `%LOCALAPPDATA%\devin`, `%LOCALAPPDATA%\cognition`, `~/.local/share/devin`, `~/AppData/Local/devin`, `~/.local/share/cognition`, `~/AppData/Local/cognition`. IDE state: app-support candidates for `Devin`, `Devin - Next`, then `Windsurf`. CLI history: XDG, Roaming, `~/.local/share`, then Local AppData | `XDG_DATA_HOME` (also saved in the Windows environment) |
| Grok | `~/.grok/auth.json`; logs under `$GROK_HOME/sessions` or `~/.grok/sessions` | Same `%USERPROFILE%\.grok` paths | `GROK_HOME` for session logs |
| Hermes | `$HERMES_HOME/state.db`, else `~/.hermes/state.db` | `$HERMES_HOME/state.db` first; then `%LOCALAPPDATA%\hermes\state.db` when that file exists; else `~/.hermes/state.db` | `HERMES_HOME` (first; also saved in the Windows environment) |
| OpenCode | `$OPENCODE_DATA_DIR`, else `$XDG_DATA_HOME/opencode`, else `~/.local/share/opencode`; extra history folders from config | Same primary folder. On Windows with no explicit override, history also scans `%LOCALAPPDATA%\opencode` after the primary folder; primary credentials stay on `~/.local/share/opencode` | `OPENCODE_DATA_DIR`, `XDG_DATA_HOME` (both saved in the Windows environment); `QUOTABAR_OPENCODE_HISTORY_DIRS` in the Windows plugin host |
| OpenRouter | `~/.config/quotabar/openrouter.json`, `~/.config/openusage/openrouter.json`, `~/.config/openrouter/key.json` | For each filename, app-support candidates in order: redirected Roaming AppData, `~/AppData/Roaming`, `~/.config`, `~/Library/Application Support`. A saved key goes to the Roaming AppData path first | `OPENROUTER_API_KEY`, `OPENROUTER_KEY` |
| Z.ai | API key: `~/.config/quotabar/zai.json`, `~/.config/openusage/zai.json`, `~/.config/zai/key.json`. ZCode: `~/.zcode/cli/db/db.sqlite`; LevelDB under application support `ZCode/session/Local Storage/leveldb` | API key uses the same per-filename app-support candidates as OpenRouter. ZCode SQLite stays `%USERPROFILE%\.zcode\cli\db\db.sqlite`; LevelDB checks app-support candidates for `ZCode/session/Local Storage/leveldb`, first existing else redirected Roaming AppData | `ZAI_API_KEY`, `GLM_API_KEY`; `XDG_DATA_HOME` |

## Approved differences from the Windows plugins

- **Copilot editor files:** the engine stores one editor root. It uses `%LOCALAPPDATA%\github-copilot`
  when that folder has `apps.json` or `hosts.json`, else `~/.config/github-copilot`. The plugin checks
  every file in every root, so a malformed local file can still fall through to a valid config file;
  the engine reports the malformed file instead of silently skipping it.
- **Copilot GitHub CLI config:** when no candidate file exists, the engine keeps the historical
  `~/.config/gh/hosts.yml` path. If a Roaming AppData `GitHub CLI\hosts.yml` exists, it wins.
- **Cursor CLI login:** plaintext `Cursor/auth.json` fallback is Windows-only in the engine. macOS
  and Linux keep the existing state database and Keychain lookup. The CLI owns the file, so a
  refreshed token stays in memory and is never written back.
- **Devin history:** Windows also scans Roaming and Local AppData for CLI history; macOS and Linux
  keep the existing `$XDG_DATA_HOME` root.
- **Z.ai / OpenRouter:** when no config file exists, the engine's saved-key path is the redirected
  Roaming AppData location on Windows, while the plugin saved to `~/.config`. Both read the same
  candidate list.
- **macOS:** the engine does not add new `Library/Application Support` fallbacks for API keys or
  editable configs. Existing macOS paths stay unchanged.

## Checks

```sh
cd Rust && cargo test --locked --offline -p quotabar-engine --lib
cargo check --locked --offline --target x86_64-pc-windows-gnu -p quotabar-engine   # Windows cfg
```

The Windows host's `EngineHost::env_var` applies process-environment precedence and then falls
back to `quotabar_engine::windows_environment::persisted_path`. Path tests use temporary folders
and never read the developer's real home or usage history.
