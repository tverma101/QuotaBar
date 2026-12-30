# Command Code

## Overview

- **Provider id:** `command-code`
- **Auth:** saved QuotaBar account API key, `COMMAND_CODE_API_KEY`, or Command Code's local `~/.commandcode/auth.json`
- **Metrics:** Monthly credits (progress), total spent, tokens used, models

## Authentication

A saved QuotaBar account API key takes precedence. Additional configured accounts must use their own saved key and never inherit the machine's environment or CLI credentials. Only the base account without a saved key tries `COMMAND_CODE_API_KEY` before the local auth file.

If the base account reports that you are not logged in, run `command-code login` in your terminal, then refresh the card. This full CLI name works across Windows, Linux, and macOS. On native Windows, the short alias is `cmdc`; `cmd` opens the Windows Command Prompt instead. See the [official Windows CLI guide](https://commandcode.ai/docs/windows).

For headless use, set `COMMAND_CODE_API_KEY` in QuotaBar's environment rather than signing in interactively. If an explicitly saved key is rejected, update that account's saved key in QuotaBar instead.

See `plugins/command-code/plugin.js` for probe details.

The monthly credits meter requires both a measured used amount and a remaining balance. Missing or nonnumeric values do not invent a quota percentage; other valid usage fields remain available.
