# Command Code

## Overview

- **Provider id:** `command-code`
- **Auth:** Command Code Studio session / API credentials on the local machine
- **Metrics:** Monthly credits (progress), total spent, tokens used, models

See `plugins/command-code/plugin.js` for probe details.

The monthly credits meter requires both a measured used amount and a remaining balance. Missing or nonnumeric values do not invent a quota percentage; other valid usage fields remain available.
