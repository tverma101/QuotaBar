# Antigravity CLI

QuotaBar on Windows and Linux reads local Antigravity conversation history to show Today, Yesterday,
Last 30 Days, and Usage Trend. Public builds do not read Google sign-in credentials, probe the local
language server, or make direct Google quota requests. Only the base Antigravity CLI provider
can read this machine-local history; additional account instances cannot repeat it.

Legacy OAuth exchange has been removed. Existing legacy cached access credentials are read-only
and cannot be renewed by QuotaBar. Use Antigravity or its official CLI directly to sign in again.

See [Antigravity on macOS](../../../docs/providers/antigravity.md) for the official
`agy usage --json` engine path attempted on macOS; public quota meters are currently hidden there too.
