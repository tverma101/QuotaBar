# Hermes

Enable Hermes in QuotaBar to see Today, This Week, This Month, and Usage Trend for the local Hermes Agent installation. QuotaBar reads `state.db` from `HERMES_HOME` when set. Otherwise, it checks `%LOCALAPPDATA%\hermes`, then `%USERPROFILE%\.hermes`. The database is read-only and no network request is made.

Tokens include input, output and cache reads/writes. Hermes already counts reasoning as output. An active session may still be writing its usage, and a period without complete recorded pricing shows tokens without a dollar total. Usage billed through OpenCode is excluded from Hermes and counted on the OpenCode card instead when both providers are enabled. For OpenCode-billed sessions, QuotaBar uses Hermes' recorded cost when available. Otherwise the OpenCode card can show an estimate.

With Save History enabled, the desktop app and CLI retain daily usage after accepting a successful refresh. Saved
days keep their price coverage and active-session qualifications, so unfinished usage stays marked
as a lower bound. Disabling Save History prevents new writes; retention and Clear History apply.
