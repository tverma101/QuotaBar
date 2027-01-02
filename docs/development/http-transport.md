# Shared engine HTTP transport

The embedding app selects HTTP policy before the first engine or pricing client is created.
The native macOS app keeps its existing redirect, address-family and proxy behavior. The
desktop/CLI host selects its existing plugin policy on Windows, Linux and macOS:

- Return redirects to the provider without following them.
- Bind outgoing connections to IPv4, matching the plugin host's workaround for unusable IPv6 routes.
- Reuse the plugin host's resolved app proxy, including fallback from the QuotaBar config to the
  legacy config. Both paths use the same cached proxy and loopback exclusions.

Configuration freezes at first client use. Desktop/CLI startup logs and stops if another caller
initialized the client before host configuration; it cannot silently run with a different policy.
A client construction failure produces a friendly transport error and an error log. It never
creates a replacement client that discards the selected policy.

The normal client still validates TLS certificates. The separate relaxed TLS client remains
restricted to explicit loopback requests and receives the same routing policy. Timeouts and
cancellation still abort the in-flight request without starting a retry.

## Verification and limits

Local socket tests cover redirects with a native-following control, authenticated proxy routing,
direct loopback bypass, IPv4 restriction with an IPv6 native control, construction failures,
timeouts and cancellation. Process-isolated tests check that first configuration or client use
freezes policy. Proxy resolver tests exercise primary precedence and legacy fallback for missing,
disabled, malformed and unreadable primary configuration.

The tests use synthetic credentials and local listeners. OpenRouter's live endpoint and remote
proxy behavior remain unqualified. Copilot's explicit preview was qualified separately on a
Windows 11 VM with the release CLI against the live endpoint: direct TLS, authenticated remote
HTTP CONNECT, HTTPS and SOCKS5 proxies, wrong proxy credentials, an unreachable proxy and rejection
of untrusted TLS or HTTPS-proxy certificates; see the
[qualification note](windows-copilot-qualification.md). A live successful response still needs a
licensed token. OpenRouter and Copilot also have process-isolated runtime tests using the
production global engine and real HTTP client against a local proxy that rejects CONNECT. They
verify failure routing, saved-account retention and restart rollback without opening TLS or
contacting the provider. Hermes refreshes in the shared engine by default on Windows, OpenRouter
and Copilot support explicit engine opt-in, and `QUOTABAR_ENGINE_PROVIDERS` overrides the
selection; other providers still use their plugins by default.
