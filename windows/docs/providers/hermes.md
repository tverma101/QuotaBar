# Hermes

On Windows, Hermes refreshes through the shared Rust engine (`Rust/quotabar-engine/src/providers/hermes/`)
by default; the legacy plugin and duplicate gateway fold are deleted. OpenCode-billed Hermes history
is attributed by the engine's OpenCode gateway fold.

Enable Hermes in QuotaBar to see Today, This Week, This Month, and Usage Trend for the local Hermes Agent installation. QuotaBar reads `state.db` from `HERMES_HOME` when set. Otherwise, it checks `%LOCALAPPDATA%\hermes`, then `%USERPROFILE%\.hermes`. The database is read-only and no network request is made.

Tokens include input, output and cache reads/writes. Hermes already counts reasoning as output. An active session may still be writing its usage, and a period without complete recorded pricing shows tokens without a dollar total. Usage billed through OpenCode is excluded from Hermes and counted on the OpenCode card instead when both providers are enabled. For OpenCode-billed sessions, QuotaBar uses Hermes' recorded cost when available. Otherwise the OpenCode card can show an estimate.
