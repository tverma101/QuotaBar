# Multi-account credentials

QuotaBar can track **more than one login per provider** (for example personal and work Cursor accounts). Each account is a separate row in Settings and on the dashboard, with its own probe instance id such as `cursor:work` or `openrouter:personal`.

**Scope (QuotaBar 1.3.1+):** every bundled provider except **Mock** supports **Add account** and **Set credentials** in Settings.

Providers that read only this PC's local history or login (**Antigravity**, **Antigravity CLI**, **Freebuff**, **Hermes**, **JetBrains AI Assistant**, and **Muse Code**) do not support extra accounts. An extra account row for one of these providers shows an error and does not copy the local data.

## Storage and security

| Layer | What happens |
| ----- | ------------ |
| **On disk** | `provider_accounts.json` under your QuotaBar app data dir is **AES-256-GCM encrypted** (envelope format `quotabar-provider-accounts-v1`). |
| **Master key** | Stored in the OS secret store when available: macOS Keychain, Windows Credential Manager, Linux Secret Service. Falls back to a `0600` file in app data only when no secret service exists. |
| **Migration** | Legacy plaintext `provider_accounts.json` is encrypted automatically on first load after upgrading. |
| **In memory** | Plugins receive injected credentials per probe; they are not written back to plugin-local SQLite by QuotaBar. |

> **Treat tokens like passwords.** Only paste them on a machine you trust. Revoke or rotate in the provider console if they leak.

Dev builds: if `VITE_PROVIDER_ACCOUNT_DEV_MOCK` is set, **Set credentials** saves placeholder tokens only — remove it and restart to store real values.

---

## Settings UI

Providers that only read this PC's own data (Antigravity, Antigravity CLI, Freebuff, Hermes, JetBrains AI
Assistant and Muse) have no saved logins, so Settings does not offer credentials or extra accounts for them.

| Action | When |
| ------ | ---- |
| **Set credentials** | Paste or replace tokens for that row (base provider or extra account). |
| **Remove Saved Credentials** | Inside **Set credentials** on the main row — deletes the pasted login and goes back to the one on this PC. |
| **Add account** | Base provider row only — creates `provider:label-slug` (e.g. `openrouter:work`). A label used by a removed account gets a new ID, so old history never joins the new account. |
| **Rename** | Extra account rows — display label only. |
| **Remove account** | Extra account rows — removes row and stored credentials. |

**Dashboard:** each account has its own card/widget group. **Modern layout** uses metric ids like `cursor:work::Credits` (double colon).

**After restart:** account metadata is merged from encrypted `provider_accounts.json` into plugin settings; probes resolve the correct base provider for each instance.

### Credential fields

| Field | Purpose |
| ----- | ------- |
| **Account label** | Display name (e.g. `Work`). Builds instance id: `cursor` + `Work` → `cursor:work`. |
| **Access token** | API key or bearer JWT (most providers). |
| **Refresh token** | OAuth providers — strongly recommended. |
| **Session key** | **Cursor / Cursor Nightly only** — same JWT as access token if you prefer this box. |

Empty fields after reopening **Set credentials** are normal (secrets are never shown again).

### Universal paste flow

For any provider below:

1. QuotaBar → **Settings** → provider row → **Add account** (or **Set credentials** on the base row).
2. Enter **Account label**.
3. Paste values per that provider's section (**Access token** = API key for key-based providers).
4. **Save** — the row probes independently.

Pasted credentials **override** env vars and local files for **that instance only**.
If multiple accounts refresh in the app at the same time, their rotated credentials are saved independently. Renaming an account preserves its latest stored credentials, even during a refresh. An edit cannot recreate an account that has already been removed.

---

## Shared engine contract

The shared Rust engine reads one account row through `RefreshContext.config`. The Windows bridge builds that config from `provider_accounts.json` and the probe context for all shared providers; `provider_accounts.json` and its encryption envelope stay unchanged. Order, disabled state, and labels stay in the shell's provider settings; the engine only receives per-account values. Plain base accounts keep the shared local login. A saved credential, an extra account, or a registered Codex home scopes the row with `cardID`/`providerID` = instance id.

| Provider | Instance example | Engine config fields | Saved credential | Rotation / history |
| -------- | ---------------- | -------------------- | ---------------- | ------------------ |
| Claude | `claude:work` | `cardID`, `providerID`, `displayName`, `accountLabel`, `credentialSource`, `allowsUnattributedSessions=false`, `allowsUnattributedPiUsage=false` | `credential`, `accessToken`, `refreshToken`, `sessionKey`, `expiresAt` | Extra accounts never claim shared history; rotated tokens go to the owning Windows account row, not a shared login. |
| Codex | `codex:work` | `cardID`, `providerID`, `expectedIdentityKey`, `initialAccountIdentityKey`, `candidateAuthHomes`, `additionalAuthHomes`, `keychainAuthHomes`, `logHomes`, `allowsKeychainFallback=false`, `allowsUnattributedPiUsage` | same common fields | Registered home keeps its own home, keychain account, logs, and identity (`codex_home.account_id`). |
| Cursor / Cursor Nightly | `cursor:work` | `cardID`, `providerID`, `credentialSource`, `effectiveAccessToken` | `credential`, `accessToken`, `refreshToken`, `sessionKey`, `expiresAt` | `effectiveAccessToken` is `accessToken`, falling back to `sessionKey` (same as the plugin). |
| Devin | `devin:work` | `cardID`, `providerID`, `credentialSource` | `credential`, `accessToken`, `refreshToken`, `expiresAt` | Access token is the session token. |
| Grok | `grok:work` | `cardID`, `providerID`, `credentialSource` | `credential`, `accessToken`, `refreshToken`, `expiresAt` | Extra accounts keep their own token pair. |
| OpenRouter / Z.ai | `openrouter:work`, `zai:work` | `cardID`, `providerID`, `credentialSource` | `credential`, `apiKey`, `accessToken`, `expiresAt` | `apiKey` is the effective saved token. |
| Copilot | `copilot:work` | `cardID`, `providerID`, `credentialSource` | `credential`, `apiKey`, `accessToken`, `expiresAt` | `apiKey` is the saved GitHub token. |
| OpenCode / OpenCode Go | `opencode:work`, `opencode-go:work` | `cardID`, `providerID`, `credentialSource`, `activeKeyID` (when saved) | `credential`, `apiKey`, `accessToken`, `expiresAt` | Saved key scopes the active key to the instance. |
| Antigravity / Hermes | base only | `cardID`, `providerID`, `credentialSource=local` | none | Local history only. The bridge rejects an extra account instead of repeating this PC's history. Google login reads stay denied. |

`credentialSource` is `saved` when pasted credentials exist and `local` otherwise. The `credential` object is the canonical value; flat fields are aliases for provider code that reads one token. Clearing saved credentials deletes the base account row, so the next probe uses `local` again. Renaming an account keeps its stored credentials. A late rotation after an account was renamed keeps the new label; after removal, `update_credential_at_path` returns no update and never recreates the row. The engine persists rotated Claude, Codex, Cursor, and Grok saved-account tokens through `Host::save_saved_credential`, which writes the owning row atomically with compare-and-swap checks.

`EngineHost` exposes the same OS credential adapter as the plugin host and the encrypted account store:

- `NotFound` means the item is absent. A locked or unavailable store returns `Failed`, never `NotFound`.
- `InteractionRequired`, `Denied`, `Deferred`, and `Cancelled` pass through to the engine. A background read never opens a prompt on a store that can prompt. Windows Credential Manager never prompts, so both background and manual reads are silent there.
- A cancelled engine refresh returns `Cancelled` before touching the credential store.
- Google/Antigravity credentials return `Denied` for reads and `Failed` for writes or deletes, matching the plugin host and public-build rules.
- `secure_exists` checks credential attributes only. It checks the service-only layout and the signed-in user's layout, including the Windows go-keyring and keytar target names.

**Rollback:** `provider_accounts.json` stays in the same format and location. All 11 shared providers refresh through the engine by default. `QUOTABAR_ENGINE_PROVIDERS` is a diagnostic allowlist: when set, only listed shared providers are served, and unlisted shared providers are unavailable because their legacy plugins and scanners are deleted. To roll back a cutover, revert the bridge mapping and restore the provider's legacy code; saved accounts and history stay in the same format.

---

## Step-by-step by provider

### Amp

1. Sign in to [Amp](https://ampcode.com/) and copy your API key (or read `~/.local/share/amp/secrets.json` → `apiKey@https://ampcode.com/`).
2. **Add account** → paste key in **Access token**.
3. The base account can use `AMP_API_KEY`, then the CLI secrets file. Additional accounts require their own saved key. See [amp.md](./amp.md).

### Antigravity, Antigravity CLI and Antigravity IDE

Public builds do not support Google account credential injection or live quota access. Do not export,
copy, or paste Antigravity OAuth credentials into QuotaBar. Use Antigravity or its official CLI to
sign in directly. Public QuotaBar reads local conversation history only on Windows; the legacy
OAuth exchange has been removed.

### Claude (Claude Code)

1. Sign in with the Anthropic account in **Claude Code** (`~/.claude/.credentials.json`).
2. Under **`claudeAiOauth`**, copy `accessToken` → **Access token**, `refreshToken` → **Refresh token**.
3. **Add account** → paste; set label (e.g. `Work`).
4. Second account: another OS user / machine with its own `~/.claude`. See [claude.md](./claude.md).

### Codex

1. Sign in with **Codex CLI** (`codex login` or ChatGPT OAuth flow).
2. Read auth JSON (first match wins):
   - `$CODEX_HOME/auth.json`
   - `~/.config/codex/auth.json`
   - `~/.codex/auth.json`
3. Copy `tokens.access_token` → **Access token**, `tokens.refresh_token` → **Refresh token**.
4. Second account: separate `CODEX_HOME` or machine. API-key-only auth does not support usage probe. See [codex.md](./codex.md).

### Command Code

1. Create an API key in the Command Code dashboard.
2. **Add account** → paste in **Access token**.
3. The base account can use `COMMAND_CODE_API_KEY`, then the CLI auth file. Additional accounts require their own saved key. See [command-code.md](./command-code.md).

### Copilot

1. Authenticate **GitHub CLI**: `gh auth login` (scopes for Copilot), or copy a PAT with Copilot access.
2. Token sources: `gh:github.com` keychain entry, or `auth.json` fallback — see [copilot.md](./copilot.md).
3. **Add account** → **Access token** = GitHub token (`gho_…` / `github_pat_…`).
4. Second account: `gh auth login` under another OS user, or paste a second PAT.

### CrofAI

1. Get API key from CrofAI.
2. **Add account** → **Access token** = key.
3. Env fallback: `CROFAI_API_KEY`. See [crofai.md](./crofai.md).

### Cursor

1. Sign in to **Cursor** desktop for the target account.
2. Read `state.vscdb` (globalStorage):
   - **macOS:** `~/Library/Application Support/Cursor/User/globalStorage/state.vscdb`
   - **Linux:** `~/.config/Cursor/User/globalStorage/state.vscdb`
   - **Windows:** `%APPDATA%\Cursor\User\globalStorage\state.vscdb`
3. ```bash
   sqlite3 "/path/to/state.vscdb" "SELECT value FROM ItemTable WHERE key = 'cursorAuth/accessToken' LIMIT 1;"
   sqlite3 "/path/to/state.vscdb" "SELECT value FROM ItemTable WHERE key = 'cursorAuth/refreshToken' LIMIT 1;"
   ```
4. **Add account** → paste access + refresh; label e.g. `Work`.
5. **Or** Cursor CLI: `agent login` → keychain `cursor-access-token` / `cursor-refresh-token`.
6. Second account on same PC: separate OS user / VM / machine (one login per `state.vscdb`). See [cursor.md](./cursor.md).

### Cursor Nightly

Same as **Cursor**; Linux path: `~/.config/Cursor Nightly/User/globalStorage/state.vscdb`.

### DeepSeek

1. Create API key at [DeepSeek platform](https://platform.deepseek.com/).
2. **Add account** → **Access token** = key.
3. Env fallback: `DEEPSEEK_API_KEY`. See [deepseek.md](./deepseek.md).

### Devin

1. Run `devin auth login` or sign in to Devin desktop.
2. Copy session token from:
   - Linux/macOS: `~/.local/share/devin/credentials.toml`
   - Windows: `%LOCALAPPDATA%\devin\credentials.toml`
   - Or Devin app `state.vscdb` (`windsurfAuthStatus`) — see [devin.md](./devin.md).
3. **Add account** → **Access token** = session token.

### Factory (Droid)

The account Droid is signed in to on this PC needs no setup. For another account:

1. Get an access token from that account's Factory login.
2. **Add account** → **Access token** = that token. See [factory.md](./factory.md).

Do not paste the refresh token of a login Droid still uses: QuotaBar renews added accounts, which signs
that Droid out.

### Fireworks AI

1. Create key at [Fireworks](https://fireworks.ai/).
2. **Add account** → **Access token** = key.
3. Env fallback: `FIREWORKS_API_KEY`. See [fireworks-ai.md](./fireworks-ai.md).

### Grok

1. Run `grok login` for the target account.
2. Read `~/.grok/auth.json` — copy access token (and refresh if present).
3. **Add account** → paste tokens.
4. Second account: another profile/machine with its own `~/.grok`. See [grok.md](./grok.md).

### JetBrains AI Assistant

Settings UI only — **credential injection not wired yet**. Usage still comes from local JetBrains auth when available.

### Kimi Code

1. Sign in with Kimi Code CLI (`~/.kimi-code/credentials/kimi-code.json`).
2. Copy `access_token` / `refresh_token` from that file.
3. **Add account** → paste. See [kimi.md](./kimi.md).

### Kiro

1. Sign in to **Kiro** (AWS CodeWhisperer-backed).
2. Token file: `~/.aws/sso/cache/kiro-auth-token.json`, or read from Kiro `state.vscdb` key `kiro.kiroAgent` — see [kiro.md](./kiro.md).
3. **Add account** → **Access token** (+ refresh if applicable).

### MiniMax

1. Create API key (global or CN endpoint per your plan).
2. **Add account** → **Access token** = key.
3. Env fallback: `MINIMAX_API_KEY`, `MINIMAX_CN_API_KEY`. See [minimax.md](./minimax.md).

### Neuralwatt

1. Create API key in Neuralwatt dashboard.
2. **Add account** → **Access token** = key.
3. Env fallback: `NEURALWATT_API_KEY`. See [neuralwatt.md](./neuralwatt.md).

### Ollama

1. If your Ollama Cloud / remote endpoint uses a key, copy it.
2. **Add account** → **Access token** = key (local-only Ollama may work without a key).
3. Env fallback: `OLLAMA_API_KEY`, `OLLAMA_HOST`. See [ollama.md](./ollama.md).

### OpenCode Go

1. Create API key in OpenCode Go settings.
2. **Add account** → **Access token** = key.
3. See [opencode-go.md](./opencode-go.md).

### OpenRouter

1. Create key at [openrouter.ai/keys](https://openrouter.ai/keys).
2. **Add account** → **Access token** = `sk-or-…` key (common multi-account use case: personal + work keys).
3. Each extra account needs its own saved key. For the base account QuotaBar also checks local OpenRouter config files (including `%APPDATA%\quotabar\openrouter.json` on Windows) before `OPENROUTER_API_KEY` and `OPENROUTER_KEY`. Missing credit totals or cap remaining amounts do not show as measured balances or limits.

### Perplexity

1. Sign in to the **Perplexity** app (macOS cache is the default auto source).
2. For Linux/Windows or a second account: capture the `Authorization: Bearer …` token from browser devtools or the app's cached API request.
3. **Add account** → **Access token** = bearer token. See [perplexity.md](./perplexity.md).

### Synthetic

1. Get `syn_…` API key from Synthetic, or from `~/.quotabar/config.json` (`synthetic.apiKey`).
2. **Add account** → **Access token** = key.
3. Env fallback: `SYNTHETIC_API_KEY`. See [synthetic.md](./synthetic.md).

### Z.ai (GLM)

1. Create key at Z.ai / GLM platform.
2. **Add account** → **Access token** = key.
3. Env fallback: `ZAI_API_KEY`, `GLM_API_KEY`. See [zai.md](./zai.md).

### Mock

No credentials — dev/testing only.

---

## Quick reference matrix

| Provider | Paste in **Access token** | **Refresh token** | Env / file fallback |
| -------- | ------------------------- | ----------------- | ------------------- |
| Amp | API key | — | Base only: `AMP_API_KEY`, then CLI secrets file |
| Antigravity | — (unsupported) | — | Local conversation history only |
| Antigravity CLI | — (compatibility alias) | — | Use combined Antigravity local history |
| Antigravity IDE | — (not bundled) | — | Use local Antigravity history |
| Claude | OAuth access | OAuth refresh | `~/.claude/.credentials.json` |
| Codex | OAuth access | OAuth refresh | `~/.codex/auth.json`, etc. |
| Command Code | API key | — | Base only: `COMMAND_CODE_API_KEY`, then CLI auth file |
| Copilot | GitHub token | — | `gh auth` keychain |
| CrofAI | API key | — | `CROFAI_API_KEY` |
| Cursor / Nightly | JWT access | JWT refresh | `state.vscdb`, CLI keychain |
| DeepSeek | API key | — | `DEEPSEEK_API_KEY` |
| Devin | Session token | — | `credentials.toml`, `state.vscdb` |
| Factory | OAuth access | OAuth refresh | `~/.factory/auth.v2.json` |
| Fireworks AI | API key | — | `FIREWORKS_API_KEY` |
| Grok | CLI access | CLI refresh | `~/.grok/auth.json` |
| JetBrains AI Assistant | — (not wired) | — | Local IDE auth |
| Kimi | OAuth access | OAuth refresh | `~/.kimi-code/credentials/…` |
| Kiro | SSO / access | refresh if any | `kiro-auth-token.json`, `state.vscdb` |
| MiniMax | API key | — | `MINIMAX_API_KEY` |
| Neuralwatt | API key | — | `NEURALWATT_API_KEY` |
| Ollama | API key (if any) | — | `OLLAMA_API_KEY` |
| OpenCode Go | API key | — | plugin config |
| OpenRouter | API key | — | `OPENROUTER_API_KEY` |
| Perplexity | Bearer token (macOS) / session cookie (Windows, Linux) | — | macOS app cache / pasted `next-auth` cookie |
| Synthetic | API key | — | `SYNTHETIC_API_KEY` |
| Z.ai | API key | — | `ZAI_API_KEY` / `GLM_API_KEY` |

Plugins read **injected credentials first** (`readProviderCredential` / `readInjectedCredential`), then env vars and local auth files.

---

## Troubleshooting

| Symptom | Likely cause |
| ------- | ------------- |
| Account row missing after dev restart | Update to 1.3.1+ — bootstrap merges `provider_accounts.json` into settings. |
| Extra account shows `…` forever | Probe not running or bad tokens — re-save credentials; check instance id on dashboard. |
| Main account works, Work does not | Work tokens from wrong profile/machine — re-copy from where Work is logged in. |
| Save does nothing in dev | `VITE_PROVIDER_ACCOUNT_DEV_MOCK` enabled — disable and restart. |

---

## Fork vs upstream

This document describes **QuotaBar** ([tverma101/QuotaBar](https://github.com/tverma101/QuotaBar), `feat/linux-windows-native-support`, releases **1.3.x**). [Upstream OpenUsage](https://github.com/robinebers/openusage) may differ until ports are merged.
