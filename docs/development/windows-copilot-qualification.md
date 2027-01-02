# Windows Copilot engine qualification

Qualification date: 2027-01-02. Base commit: `e9e23d2a453886ce542385a7b94ec1895cd54a34`.
The CLI runs used that base. The saved-account live test used that base plus the
`copilot_live_tests` module added by this PR; after test-input hardening, the direct live case and
the full release `quotabar-core` suite also passed at commit
`48358c582920731cbb0fb788268dd2bb115c9baa` on the same VM.

This note records live TLS and remote proxy results for the Windows/CLI Copilot engine preview.
The preview stays explicit opt-in (`QUOTABAR_ENGINE_PROVIDERS=copilot`); the bundled plugin stays
the default and rollback path. No default-selection change was made for this qualification.

## Setup

- Windows 11 Pro 10.0.26300 QA VM with private address `10.0.0.5` and no public address. The VM was
  deallocated after the run.
- Release `quotabar-cli` built from the base commit on the VM. The release `quotabar-core` test
  binary built the same base plus this PR's `copilot_live_tests` module. Each scenario ran in a
  fresh process because the shared HTTP policy freezes at first use.
- Synthetic GitHub CLI token in a temporary `GH_CONFIG_DIR\hosts.yml` for the CLI probe and
  `QUOTABAR_LIVE_COPILOT_TOKEN` for the live test. It is not a licensed Copilot credential.
- Separate Node proxy process bound only to `10.0.0.5`: HTTP CONNECT (port 18080, Basic auth),
  HTTPS proxy (port 18443, Basic auth, certificate for `10.0.0.5` from a temporary test CA),
  SOCKS5 (port 11080, RFC 1929 auth) and self-signed TLS interception (port 18085). Throwaway
  credentials were used for proxy auth. The proxy logged transport metadata only, never request
  payloads. The test CA was trusted in the machine root store only for the trusted HTTPS-proxy
  scenario and removed afterwards.
- CLI runs used `quotabar-cli --json probe copilot` with `QUOTABAR_ENGINE_PROVIDERS=copilot` and
  the host proxy setting in the user config. The saved-account path used the opt-in ignored test
  `engine_bridge::copilot_live_tests::live_copilot_transport`.

## Results

| Scenario | Client | Route | Observed result |
| --- | --- | --- | --- |
| Direct | CLI, test | No proxy | GitHub returned 401; mapped to the saved-token invalid error. TLS and the live request succeeded. |
| HTTP proxy, valid auth | CLI, test | `http://10.0.0.5:18080` | Same 401 error; proxy logged `CONNECT api.github.com:443`, auth ok, 635 / 5088 bytes. |
| HTTP proxy, wrong auth | CLI | Same proxy, wrong password | Proxy returned 407; shared connection error; no direct fallback. |
| HTTPS proxy, untrusted CA | CLI | `https://10.0.0.5:18443` before trusting the test CA | Client rejected the proxy certificate; shared connection error; no CONNECT reached the proxy. |
| HTTPS proxy, valid auth | CLI | Same URL after trusting the test CA | Same 401 error; proxy logged `https-connect api.github.com:443`, auth ok, 635 / 5088 bytes. |
| HTTPS proxy, wrong auth | CLI | Same URL, wrong password | Proxy rejected auth inside TLS; shared connection error. |
| SOCKS5 proxy, valid auth | CLI, test | `socks5://10.0.0.5:11080` | Same 401 error; proxy tunneled to `20.29.134.17:443` (IPv4 type), 635 / 5087 bytes. |
| SOCKS5 proxy, wrong auth | CLI | Same proxy, wrong password | Proxy rejected RFC 1929 auth; shared connection error. |
| Unreachable proxy | CLI, test | `http://10.0.0.5:18081` | Connection failed; shared connection error; proxy saw no traffic. |
| Untrusted TLS interception | CLI, test | HTTP CONNECT proxy on 18085, self-signed `api.github.com` certificate | Client rejected the certificate (`ERR_SSL_TLSV1_ALERT_UNKNOWN_CA`); shared connection error. |

The synthetic token did not appear in CLI output, test output or proxy logs in any scenario.

The opt-in live test passed all five saved-account scenarios (direct, valid-auth HTTP proxy,
valid-auth SOCKS5 proxy, unreachable proxy and untrusted TLS interception). It exercised real
saved-account encryption, `provider_accounts`, the production engine and the real HTTP client; the
output passed account acceptance with no local history payloads. The proxy scenarios produced the
expected proxy events (2 each for HTTP, SOCKS5 and interception), and the test asserted the same
401 or transport classification as the CLI runs. The test checks result classification rather than
proxy use by itself; proxy routing was verified through the proxy logs and unreachable-proxy case.
The release CLI exercised the HTTPS proxy scheme separately because trusting the test CA on the
test host is a setup step.

After the test-input hardening (trimmed token, early expectation validation and broader output
leak checks), the direct saved-account scenario passed again on the same VM at commit
`48358c58`. The full release `quotabar-core` library suite also passed there with provider
overrides unset: 504 passed, 4 ignored.

## Limits

- A live successful usage response (HTTP 200) was not tested because this environment has no
  licensed Copilot credential. The 23 shared fixtures cover successful paid/free mapping, org
  billing and pagination. The ignored test accepts `QUOTABAR_LIVE_EXPECT=success` for a licensed
  token, but that mode only checks for no probe error and non-empty lines; it does not assert a
  specific plan, quota rows or org billing output.
- GitHub's org billing endpoints were not reached live; only the user endpoint returned 401.
- `QUOTABAR_LIVE_PROXY_URL` uses explicit loopback exclusions matching the plugin host, but the
  ignored test was not run over an HTTPS proxy or with the test CA; the release CLI covered the
  HTTPS proxy scheme.
- The proxy ran on the VM's own non-loopback private address, not on a separate machine. Loopback
  exclusions are covered by local transport tests.
- The proxy did not decrypt provider traffic, so TLS success is evidenced by the live 401 response
  classification and the proxy's TLS byte counts, not by inspecting decrypted payloads.

## Default cutover assessment

Recommendation: **keep Copilot as explicit opt-in for now; default cutover is worthwhile once the
gates below close.** Default cutover would move Windows and CLI Copilot refresh to the same shared
engine path already used on macOS and remove the long-term duplicate refresh implementation. The
account isolation, rollback, TLS and HTTP/HTTPS/SOCKS proxy risks for that move are now qualified
for transport failures and authentication responses. Four gates remain before a responsible default
switch:

1. **Live success smoke with a licensed token.** Run the ignored live test with
   `QUOTABAR_LIVE_EXPECT=success` or an equivalent CLI probe for a paid/free account and an
   org-managed account on Windows. That mode only checks for no probe error and non-empty lines, so
   also inspect the output for the expected plan, quota values and org billing rows before closing
   this gate.
2. **Legacy cache ownership.** The engine never writes or clears the retained plugin's keychain
   token cache or state file, and it never clears legacy cache entries. Making the engine the
   default stops those plugin writes. Decide whether stopping them is acceptable (likely yes, since
   the engine rediscovers editor and GitHub CLI credentials without the cache), document the
   behavior, and confirm rollback still finds credentials through the plugin.
3. **Accept the documented behavior differences.** The
   [Copilot fixture corpus](../../fixtures/providers/copilot/README.md#existing-legacy-differences)
   lists 11 legacy presentation and error differences: missing overage count, fractional overage
   and personal-credit rounding, plan label casing, org pagination, missing org quantities,
   no-data badge removal, 403 rate-limit classification, and 401/429/503/JSON wording or
   categories. Its
   [credential-discovery differences](../../fixtures/providers/copilot/README.md#credential-discovery-differences)
   section also records base-account changes: 401/403 retry and denied wording, stopping on a 403
   rate limit instead of trying later candidates, not clearing legacy caches, missing-credential
   and transport wording, and per-credential org-state caching with cooldowns. Gate 2 covers the
   cache writes; the remaining discovery and org-state changes also need an explicit release-note
   or parity decision.
4. **Switch the default with rollback intact.** Add `copilot` to the Windows/CLI default provider
   selection only after the gates above, update the selection tests and docs, and keep
   `QUOTABAR_ENGINE_PROVIDERS` as the rollback switch. Keep the bundled plugin until the default
   path has shipped without regression, then remove it in separate work.

Until these gates close, the qualified state is explicit opt-in. No further code changes are
needed for the preview itself.
