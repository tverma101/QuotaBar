# Shared engine account contract

Windows keeps the encrypted account store, account editing and Codex sign-in. The engine receives
credentials for one refresh. Provider family selects the runtime; Windows instance ID and label
select the card and saved history. Do not reinterpret Windows IDs such as `openrouter:work` as the
engine's identity-checked Claude/Codex `@` card IDs.

Hermes refreshes in the shared Windows engine by default. `QUOTABAR_ENGINE_PROVIDERS` overrides
the selection: it opts OpenRouter, Copilot or Z.ai in, and listing a subset (or an empty value)
rolls Hermes back to its retained plugin. See the
[rollout and rollback steps](rust-core.md#refreshing-a-windows-provider-in-the-engine).

## OpenRouter binding

The bridge checks that the supplied account has the requested instance and provider family. A saved
access token (or the existing session-key alias) becomes a typed, per-refresh
`AccountCredentials::OpenRouterApiKey`. Its debug output is redacted; it is not serialized into
`RefreshContext.config` or copied into process environment. Renaming the card changes its label,
not its key. Each alias is trimmed before selection, so a blank access token cannot hide a usable
session key in an older account store.

A saved key is exclusive, for both base and extra accounts. Invalid, empty or cancelled explicit
keys never retry through machine discovery. An extra account without a usable saved key fails with
a friendly error. Only the base account without a usable saved key may discover local config and
environment credentials, in the existing order. The engine has no OpenRouter credential writes,
rotation or local daily history to attach to an extra account.

This mapping uses the account context already loaded by the Windows caller. Existing encrypted
storage and publication fences remain in Windows. Synthetic tests now cover OpenRouter's complete
saved-account dispatch and acceptance path, including both account keys, errors, cancellation and
the absence of local history. [Local transport tests](http-transport.md) cover the host's routing
policy. Canonical descriptors and physical icons work independently of runtime plugin assets.
Process-isolated tests exercise the real global engine and HTTP client through a local rejecting
proxy, then restart without the selection to prove JavaScript rollback against the same saved accounts.
The explicit opt-in accepts the documented [fixture differences](../../fixtures/providers/openrouter/README.md#existing-legacy-differences).
Live endpoint TLS and remote proxies remain unverified; default cutover and plugin deletion are
separate work. The mapping is not a new account-store reader.

## Copilot binding

The bridge checks that the supplied account has the requested instance and provider family. A saved
access token (or the existing session-key alias) becomes a typed, per-refresh
`AccountCredentials::CopilotToken`. Its debug output is redacted; it is not serialized into
`RefreshContext.config` or copied into process environment. Renaming the card changes its label,
not its token. Each alias is trimmed before selection, so a blank access token cannot hide a usable
session key in an older account store.

A saved token is exclusive, for both base and extra accounts. Invalid, empty or cancelled explicit
tokens never retry through machine discovery. An extra account without a usable saved token fails
with a friendly saved-token error. Only the base account without a usable saved token may discover
Windows editor, GitHub CLI, keychain-cache and plugin state-file credentials in the retained
plugin's order; rejected candidates are retried and duplicates skipped. The engine does not write
or clear legacy Copilot caches; the retained plugin keeps those writes and clears until cutover.

Explicit saved tokens report the saved-token-invalid message on 401 and non-rate-limit 403
responses and a rate-limit error on GitHub's 403 secondary rate limits. Machine discovery reports
mixed 401/403 rejections as an invalid token and a 403-only rejection as denied access. Org billing
state is stored per credential fingerprint, so saved accounts never share remembered orgs or
cooldowns. Copilot has no local daily history; the engine neither reads nor writes one.

Synthetic tests cover saved-token binding, extra-account failures without discovery, two-account
isolation, cancellation, redaction and acceptance fences. The shared
[fixture corpus](../../fixtures/providers/copilot/README.md) compares engine facts and Windows
plugin presentation twice per saved account and records every legacy difference, including count
rounding, plan labels, org pagination, missing quantities, no-data results, rate-limit handling and
error wording. Process-isolated tests exercise the real global engine and HTTP client through a
local rejecting proxy, then restart without the selection to prove JavaScript rollback against the
same saved accounts. Canonical descriptors and physical icons work independently of runtime plugin
assets. Live endpoint TLS and remote proxies remain unverified; default cutover and plugin deletion
are separate work. The mapping is not a new account-store reader.

## Z.ai binding

The bridge supplies a typed, per-refresh Z.ai key and a machine-history policy. Saved access tokens
and the existing session-key alias take precedence over local config and environment keys. A saved
key is exclusive; invalid or empty explicit keys never retry local discovery. An extra account
requires a usable saved key. Only the base card without one may discover a local key. Credentials
stay out of JSON configuration and debug output. Neither the engine nor this binding rotates or
writes Z.ai keys.

The base card keeps its existing ZCode history and local entitlements. Extra cards never scan,
cache or display this machine's ZCode totals, plan or promotions, including in accounting-only
passes and after a base-card scan has warmed the cache. Live subscription cache entries remain
keyed by the selected API key. A credential for another provider family fails with an account-setup
error instead of triggering machine discovery.

Synthetic tests cover saved Z.ai accounts through runtime dispatch, the real provider and result
acceptance. A temporary ZCode database and entitlement prove that the base card emits local history
while extras exclude it even after caches warm. Cancellation, account edits and a JavaScript trap
cover rejected results and fallback. Invalid quota data cannot seed the subscription cache.

Z.ai supports explicit engine opt-in (`QUOTABAR_ENGINE_PROVIDERS=zai`); the bundled plugin remains
the default and rollback path. The shared synthetic
[quota fixtures](../../fixtures/providers/zai/README.md) compare response/window shapes, alias
priority, row ordering, deduplication, damaged siblings and errors against the retained plugin for
base and extra identities. The documented diagnostic and nondecimal-input differences remain
explicit. Process-isolated rollout tests drive the real global engine and HTTP client through a
local proxy that rejects CONNECT, then restart without the selection to prove routing returns to
the retained plugin while the same saved accounts remain; no live provider request is made. The
production rollout case has empty ZCode sources, so engine history payload emission is covered by
the synthetic dispatch tests. The bundled Windows plugin's ZCode local history and entitlement
adapter now uses the shared engine scanner and preserves the plugin JSON shape (`daily`, `plan`,
`damagedRows`, `entitlement`, including the public entitlement projection). Full history fixture
parity and live TLS and remote proxy qualification still gate default cutover. Model detail and
input/output preservation still need qualification before default cutover treats Z.ai history
persistence as qualified.

## Windows result acceptance

App probes and CLI `read` refreshes keep their selected saved account until publication. They
recheck its provider family, instance, credentials and Codex home under the same cross-process lock
used by account edits. The lock covers quota caching, history writes and app result events. Local
history collected after a refresh repeats the check before saving. Removal, clearing, replacement, a changed home or
an unreadable store rejects the result with an account-setup error. Renaming remains valid. An
unconfigured base card may still use local discovery; a missing extra card cannot.

A successful saved-token rotation advances the probe's expected credential only after the guarded
store write succeeds. A later unrelated replacement still rejects its result. Claude and Codex
verified history identities are staged during collection and published only with an accepted
successful result. Their generation check prevents an older probe from replacing a newer identity;
rejecting an old result does not erase a newer identity.

Use `CollectedProbe` and its acceptance callback when publication is deferred. Keep cache and history
writes inside that callback, which must not edit the account store. Dropping a collected probe saves
neither history nor verified identity. Direct runtime helpers perform their history acceptance
before returning. Legacy CLI list, probe, limits, live export, daemon and TUI workers load the base
card's current saved credentials, label and registered Codex home on every refresh. Their existing
inventory remains base cards only; use CLI `read` for saved extra instances. An absent base row still
creates a store-backed probe context, so adding a saved login before receiver acceptance rejects an
in-flight machine-discovery result. Unreadable stores and mismatched saved identities fail before
provider code runs. The TUI retains the same account guard through queued output, sparkline and
optional JSONL publication. Account-store checks and daily writes run on blocking workers; discarding
a queued result releases its guard. A paused dashboard or slow JSONL write can delay saved-account
reads and edits across providers until that publication finishes. Shutdown discards queued results
before stopping workers. Native login-source lifecycle requirements below still apply before further
engine cutovers.

## Provider matrix

This table records the behavior that Windows engine refresh must preserve. Hermes, OpenRouter,
Copilot and Z.ai have implemented mappings; other rows are requirements for later work.
All saved-account rotations must use the existing expected-credential update operation. A late
refresh must not recreate a removed account or overwrite a replacement credential.

| Family | Base account discovery | Extra or saved account | Rotation or clearing target | History ownership |
| --- | --- | --- | --- | --- |
| Antigravity | Local conversation history, plus `agy usage --json` on macOS | Extras are folders the user registered, shown on the one card; no Google credential binding | None | Machine-local base only; retain all public Google gates |
| Claude | Existing CLI, Keychain, Desktop and environment sources | Saved access/session and optional refresh token; bind account/org identity before history | Saved account store, or the exact local source; Desktop/environment stay read-only | Verified account/org; disable unattributed machine sessions and Pi history for extras |
| Codex | Registered home first, then saved token, then base discovery | Registered home must match its account; pasted extras must not borrow machine auth | Registered/local home or item, or saved account store | Registered-home ownership and verified identity; no unattributed shared rollouts for pasted extras |
| Copilot | Selected editor/GitHub account, existing plugin caches and Windows retry discovery | Saved access/session token is exclusive; missing extra fails without discovery | Source-specific cache only (still in the legacy plugin); never clear an injected account key as a machine cache | No local daily history; org cache scoped per credential |
| Cursor | Selected Stable/Nightly DB; Stable also has CLI Keychain/file discovery | Saved access/session plus refresh token; no borrowing Stable/Nightly login | Saved account store, or exact DB/Keychain source; preserve read-only sources | Token-derived identity; local augmentation base-only and variant roots/caches separate |
| Devin | Saved key, otherwise CLI TOML/IDE DB | Explicit saved key required | No token rotation | Machine history base-only, including accounting-only scopes |
| Grok | Saved token, otherwise local auth file | Saved access/refresh token required | Saved account store including expiry, or matching file entry with conflict check | Machine CLI history base-only; plan cache account scoped |
| Hermes | Local state DB | Reject extras | None | Machine-local base only; deferred rows saved after accepted publication |
| OpenCode | Saved key, otherwise local DB/auth file | Saved key required; map Windows `opencode-go` family deliberately | Preserve the owning key store | DB/gateway history base-only; extras get only their key's live data |
| OpenRouter | Saved key, otherwise config then environment | Typed key binding; extras require a saved key | No writes or rotation | Live key/account totals; no machine-history migration |
| Z.ai | Saved key, otherwise config/environment | Typed key binding behind explicit opt-in; extras require a saved key | No writes or rotation | Base-only ZCode history/entitlements; subscription cache keyed by API key |

## Configuration and host work still required

Reuse the existing Claude account/org, expected identity, Desktop policy and history-root config.
Codex needs its selected auth/log/peer homes, fallback policy and shared-attribution identity.
OpenCode needs its data directory, selected key inventory and gateway account mappings. These
non-secret settings belong in provider configuration; saved credential values do not.

The Windows host currently reuses platform keyring read/write/delete helpers. It does not yet
provide the full account-scoped lifecycle:

- `secure_exists` remains unavailable. An implementation must inspect attributes without reading a
  secret or prompting.
- Background reads must never prompt. Interaction budgets, deferred retries, blocked-item rechecks
  and cancellation need explicit outcomes before credential-bearing providers switch.
- A request ID on reads does not make writes safe. Saved-account writes need an explicit selected
  account and expected-credential comparison. Local writes must target the source that supplied the
  credential.
- Claude/Codex history needs verified identity completion, generation fencing and preservation of
  the Windows identity registry. The bridge must not treat an unverified snapshot as proof of
  account ownership.
- Explicit credentials alone cannot scope machine history. Devin's direct key refresh still reads
  local history in accounting scopes and appends it during full refresh. Cursor, Grok and OpenCode
  also need an explicit base/extra history policy before cutover; Z.ai's typed binding excludes
  machine history from extras.

Tests must use synthetic credentials, fake HTTP and temporary stores. Cover saved-key precedence,
missing and invalid extras without fallback, base discovery, two-account isolation, cancellation,
redaction, rename, deletion, replacement and correct rotation targets. Native credential-store and
application checks remain separate from pure mapping tests. See issues #342–#346 and the
[cross-platform consolidation plan](cross-platform-consolidation.md).
