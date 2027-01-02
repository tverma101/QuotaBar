# Shared provider paths

The engine receives the user's home from the app. On Windows, the host also supplies the actual
Roaming and Local AppData known folders, including redirected profiles. Provider overrides come
through the host: a process value wins over a supported directory setting saved in the registry.
Secrets are not read from persisted environment settings.

This matrix records the shared engine and the existing Windows implementation. It is a migration
checklist; Hermes refreshes in the shared engine by default on Windows, OpenRouter, Copilot and Z.ai
can explicitly opt in, and `QUOTABAR_ENGINE_PROVIDERS` overrides the selection for rollback. Other
providers keep their existing Windows implementations until their credential, history, and fixture
work is complete.

## Root names

- **Home:** the configured user home.
- **Roaming:** the actual Windows Roaming AppData known folder. Without a host adapter, use
  nonblank APPDATA, then Home/AppData/Roaming.
- **Local:** nonblank LOCALAPPDATA, then the host's Local AppData known folder, then Home/AppData/Local.
- **App Support search:** for one relative filename, first existing of Roaming, Home/AppData/Roaming,
  Home/.config, Home/Library/Application Support. Duplicate paths are skipped.
- **XDG data:** XDG_DATA_HOME, otherwise Home/.local/share. Windows asks the host for persisted
  overrides. macOS keeps its process environment, matching its history change detector.

The primary Electron support root remains Home/Library/Application Support on macOS and the XDG
config root on Linux. Windows uses Roaming. A provider's compatibility search order is separate from
this primary root.

## Provider matrix

| Provider | macOS shared roots and overrides | Windows contract and migration status |
| --- | --- | --- |
| Antigravity | Home/.gemini/antigravity*/conversations, Home/.config/antigravity/conversations, and T3 provider conversation directories. | The same local history families already match. Official agy command lookup remains separate migration work; a path fix must not enable a new Windows command or login path. |
| Claude | CLAUDE_CONFIG_DIR selects CLI credentials and history; otherwise Home/.claude credentials and XDG config Claude/Home/.claude history. Cowork history is under the macOS Claude support directory. | CLI roots match. Shared and native history use the same three desktop layouts: Local Claude-Data, the packaged LocalCache/Roaming/Claude directory, and Roaming/Claude. Actual Local and Roaming known folders take precedence over environment fallbacks. Cowork discovery and account-scoped Desktop session indexes cover all three. Windows Desktop authentication remains unsupported; history roots do not grant access to a login. |
| Codex | Registered account homes first; otherwise CODEX_HOME, then Home/.config/codex and Home/.codex for auth. Logs use configured homes, CODEX_HOME, or Home/.codex. | Preserve these same account-scoped homes and sessions/archived_sessions. An explicit home must not borrow another profile's login. No AppData substitution. |
| Copilot | Home/.config/github-copilot/apps.json, hosts.json, then Home/.config/gh/hosts.yml and the GitHub CLI secure-store item. | Shared discovery now checks Local/github-copilot first, then the Unix editor root; apps.json precedes hosts.json within each root. GH_CONFIG_DIR selects one CLI root. Otherwise APPDATA/GitHub CLI (with Roaming fallback), then Home/.config/gh. The first existing CLI file owns the secure-store account. Windows engine discovery also retries rejected tokens and checks every editor token, then GitHub CLI config, QuotaBar's `QuotaBar-copilot` and legacy `OpenUsage-copilot` keychain caches, the GitHub CLI keychain, and the plugin state file (`plugins_data/copilot/auth.json`). Org billing state is stored per credential fingerprint, never shared between saved accounts. |
| Cursor | Primary platform support root/Cursor/User/globalStorage/state.vscdb. Grok Bot secrets use the same support root. | Stable DB discovery matches the native resolver: existing CURSOR_STATE_DB, then Roaming, Unix config, macOS compatibility, and home Roaming. Missing/blank overrides retain that fallback order. Nightly databases never supply Stable login. The live Windows Stable engine store can also read the CLI login, as described below. |
| Devin | XDG data devin/credentials.toml, then cognition/credentials.toml; Devin, Devin - Next, Windsurf state DBs under platform support. | Shared credentials follow the App Support search for devin first, then Local devin/cognition and the legacy Unix/home-Local files. Each desktop variant selects its first existing App Support state DB. History uses the same Windows locator as the existing native scanner. |
| Grok | Home/.grok/auth.json; GROK_HOME/sessions or Home/.grok/sessions. | Same roots; no AppData change needed. |
| Hermes | HERMES_HOME/state.db, otherwise Home/.hermes/state.db. | Shared discovery matches: explicit HERMES_HOME, then existing LOCALAPPDATA/hermes/state.db (Home/AppData/Local if unset), then Home/.hermes/state.db. A missing explicit override stays missing. |
| OpenCode | OPENCODE_DATA_DIR, XDG_DATA_HOME/opencode, or Home/.local/share/opencode for the primary auth/history folder. | Shared provider history uses the existing Windows locator, including Local/opencode fallback, QUOTABAR_OPENCODE_HISTORY_DIRS, and OPENCODE_DB. Explicit data or XDG roots suppress the default fallbacks. History-only roots never supply credentials. |
| OpenRouter | Home/.config/quotabar/openrouter.json, legacy openusage/openrouter.json, openrouter/key.json; then OPENROUTER_API_KEY/OPENROUTER_KEY. | Shared discovery now checks each filename through App Support search, then its original Unix path, before the next filename. |
| Z.ai | The OpenRouter config order with zai.json and zai/key.json; then ZAI_API_KEY/GLM_API_KEY. ZCode CLI SQLite stays under Home/.zcode; entitlement LevelDB uses the platform support root. | Shared API-key discovery now uses the same per-filename search as OpenRouter. ZCode's primary LevelDB root uses the Roaming known folder; home SQLite stays unchanged. The Windows plugin's ZCode local history and entitlement scan uses the shared engine scanner, with the same plugin JSON shape and shared disk cache as engine opt-in. Z.ai supports explicit engine opt-in; the bundled plugin remains the default. |

## Configuration precedence and writes

OpenRouter and Z.ai preserve filename priority. For example, an existing Unix quotabar/openrouter.json
still wins over a native legacy openusage/openrouter.json. Within one filename, only the first
existing App Support file and the original Unix file are read, matching the Windows plugin.

Saving a key updates the first selected primary file. A fresh profile keeps the existing Unix save
location; this change does not move files. Removing a saved key also removes shadowed compatibility
copies at the supported filenames, so an older key cannot return on the next refresh. Environment
keys remain environment-owned. macOS read, save, and delete paths keep their original order.

Copilot's explicit GH_CONFIG_DIR does not fall through to other CLI files. An inline token can be
used directly; secure-store lookup requires the selected file's username for an explicit profile.
Editor credentials retain their usual precedence. Normal CLI lookup keeps its existing service-only
secure-store fallback when no account is available.

Devin keeps credentials and history discovery separate. Windows history searches an explicit
XDG_DATA_HOME, Roaming, Home/.local/share, then Local. Measured sessions take precedence over export-only
transcripts across those roots, and only one root is read. Missing sources return to the normal
fallback root so stale session checkpoints can be cleared. An existing credentials file remains
authoritative even if it contains no usable key; another compatibility copy cannot supply that login.

OpenCode's provider and local-accounting paths use the same Windows history root resolver. Configured
additional directories contribute history only; the selected primary directory still owns auth.json.
A custom relative OPENCODE_DB filename resolves against that primary directory, never a fallback
profile. Setup detection checks those same history sources and the same hosted-provider filter.
Migrated message IDs count once across database copies; hardlinked aliases count as one physical
file, using the filename with a live SQLite WAL. Multiple databases use exact rows for reconciliation;
single-database scans retain their incremental aggregates. Old native totals are invalidated so
previously duplicated totals cannot survive a restart. macOS keeps its existing discovery roots.

## Verification and remaining work

### Cursor CLI credentials

Only the live Windows Stable engine store enables CLI-file discovery. An explicit database store
does not inherit this fallback, and macOS keeps its existing credential order. Usable database and
Keychain credentials precede the CLI file. Encrypted Windows database fields are discarded
individually, so a readable refresh token remains usable without borrowing another login.

The CLI file follows the existing native Cursor resolver: Roaming, Home/.config,
Home/Library/Application Support, then Home/AppData/Roaming. Each root checks Cursor/auth.json
before cursor/auth.json. The first existing file owns the selection; an empty, malformed or
unreadable copy cannot borrow a shadowed login. The retained plugin instead checks each filename
through its App Support search. Conflicting compatibility copies therefore remain a documented
parity difference to resolve before cutover.

CLI credentials never inherit the database account's membership label. A refresh can renew its
access token in memory, including repeated renewals in one probe, but never writes to the CLI file,
database or Keychain. Each accepted renewal revalidates the original file selection and contents.
Removal, replacement, or a newly preferred primary credential rejects the late result. Cancellation
before acceptance also rejects it. Debug output omits tokens, credential fingerprints and file paths.

This prepares credential discovery only. Saved-account binding, identity-safe history publication
and complete provider fixtures still block Cursor cutover. The shared engine currently serves Hermes
by default and OpenRouter, Copilot and Z.ai on explicit opt-in.

Path tests use temporary homes and fake redirected known folders. They run Windows search branches
on macOS and Linux as well as Windows, including conflicting editor/config files, missing explicit
CLI profiles, filename priority, and key save/delete. Windows also checks that its engine host and
plugin host use the same known-folder adapter.

Issue #341 remains open for the pending rows and full per-provider Windows fixture coverage. The
remaining credential capabilities are tracked in #342; history integration and provider cutover are
tracked separately. Root discovery alone does not establish that a provider is ready to switch.
