# Command Code

## Overview

- **Provider id:** `command-code`
- **Auth:** saved QuotaBar account API key, `COMMAND_CODE_API_KEY`, or Command Code's local `~/.commandcode/auth.json`
- **Metrics:** Monthly credits (progress), total spent, tokens used, models

## Authentication

If QuotaBar reports that you are not logged in, run `command-code login` in your terminal, then refresh the card. This full CLI name works across Windows, Linux, and macOS. On native Windows, the short alias is `cmdc`; `cmd` opens the Windows Command Prompt instead. See the [official Windows CLI guide](https://commandcode.ai/docs/windows).

For headless use, set `COMMAND_CODE_API_KEY` in QuotaBar's environment rather than signing in interactively.

See `plugins/command-code/plugin.js` for probe details.
