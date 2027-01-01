# Command-Line Interface

QuotaBar ships a one-shot `quotabar` command for agents and scripts. It prints the documented
[`/v1/limits`](local-http-api.md#get-v1limits) JSON and exits; it never launches or leaves the menu-bar
app running. The output contains stable scalar limits and balances, not UI rows, colors, subtitles,
charts, or spend-history tiles.

```sh
quotabar                 # every enabled provider, refreshing stale cache entries
quotabar codex           # one provider, refreshing when its cache is stale
quotabar codex --force   # refresh through the shared provider engine, cache, print, exit
quotabar freebuff --diagnose --force # refresh and inspect backend metrics without opening the panel
```

The command and app import the same providers, authentication stores, pricing, refresh coordinator, and
snapshot cache. A normal read reuses snapshots less than five minutes old and refreshes missing or stale
ones. `--force` is the CLI equivalent of the app's manual refresh: it bypasses that freshness gate and
writes successful results to the same cache. The CLI applies the same settings migration and fresh-install
provider defaults, then honors the saved provider choices. Naming a provider is a one-action request for
that provider; it does not enable other providers whose local history may feed OpenCode. Credentials are
used locally and never appear in the output. Refreshes receive a shared per-provider order when they start,
so a slower older result cannot replace a newer app or CLI result. Meter-only and history-only writes merge
their updated data into the latest persisted snapshot.

A provider argument names providers by plain string matching, exactly like the
[local HTTP API](local-http-api.md): an exact provider ID names that provider, and a family ID
(`claude`, `codex`) names every account card of that family — with one account that's exactly the one
card, so existing usage keeps working unchanged as multi-account support arrives. The output envelope
contains every matched provider; an ID that names nothing exits with an error. There is no aliasing
or account-picking logic.

## Diagnose a Problem

`quotabar triage` (`quotabar-cli triage` on Windows and Linux) saves the facts a coding agent needs to find out why QuotaBar
is misbehaving. It sends nothing. See [Diagnose a Problem](triage.md).

## Installing or Moving the macOS App

Put QuotaBar in Applications before installing the Terminal Helper in Settings. If you move
QuotaBar after installing the helper and the old link is recognized, use **Remove Stale Link**
and then **Install** from the new app. The app does not delete an unrecognized link or regular file.

## Customize Providers

Use the same commands on macOS (`quotabar`) and Windows (`quotabar-cli.exe`). The desktop
app applies the settings and prints the updated provider state as JSON. Start QuotaBar on
macOS first. On Windows, run the CLI installed alongside QuotaBar.exe.

```sh
quotabar customize list
quotabar customize show muse
quotabar customize enable muse
quotabar customize disable muse
quotabar customize menu-bar muse hide
quotabar customize metric <metric-id> <show|hide|always|on-demand|pin|unpin>
```

`list` includes disabled providers. Copy the metric ID from `show` and quote IDs containing spaces.
Windows calls the menu bar the system tray. **Always**, **On Demand**, and metric pins control the
Modern Windows layout. Show and hide apply to provider dashboard metrics in both Windows layouts.

### Windows Desktop Settings

Run the installed Windows CLI alongside QuotaBar.exe. Changes take effect in the open dashboard.

```powershell
quotabar-cli.exe settings list
quotabar-cli.exe settings get token-speed-model-limit
quotabar-cli.exe settings set token-speed-model-limit 5
```

Token Speed shows 3 model rows by default. Use 3, 4, 5, 10, or 20. You can still expand each
card to see every model. Resetting desktop settings restores the default.

### Names, Moves, and Layout Files on macOS

These work on macOS only for now. Keep QuotaBar open; changes show right away, without a restart.

```sh
quotabar customize list --table
quotabar customize metric codex "7 Days" pin
quotabar customize move claude first
quotabar customize move codex "7 Days" after Weekly
quotabar customize reset codex
quotabar customize undo
quotabar customize export my-layout.json
quotabar customize import my-layout.json --check --table
quotabar customize import my-layout.json
```

- **Names:** use the names you see in QuotaBar or the IDs from `list` and `show`. Capital letters,
  spaces, and punctuation don't matter. A typo suggests the closest name.
- **Accounts:** `codex` means every Codex account. When one account's ID is just `claude`, that name
  changes only that account, and a note says so. Use `claude-family` for all Claude accounts.
- **Move:** accounts of one family move together. Moving a metric next to another one puts it in the
  same section, **Always Visible** or **On Demand**.
- **Undo:** steps back through layout changes since QuotaBar opened, the same as **⌘Z**. It doesn't
  cover settings, turning providers on or off, or menu bar visibility. `reset` clears it.
- **Export:** saves the order, metrics, stars, and settings. It never includes account names, sign-ins,
  API keys, or usage. It won't replace an existing file unless you add `--force`.
- **Import:** checks the whole file first, so a bad file changes nothing. Use `--check` to validate
  a file without applying it. Accounts that aren't on this Mac are skipped with a note. Layouts
  keep privacy, alerts, analytics, and Launch at Login local to each Mac. Older layouts that
  included privacy and alert settings skip those entries with a note. Layouts also save how
  individual metrics behave when you re-enable them or when they have no data. A layout import adds
  one undo step for changes to order, metric visibility, and stars.

When a metric name matches more than one row on an account, the family command stops and lists
the IDs you can use to select one row. If you are dragging a row in QuotaBar, finish the drag before
applying a layout edit from the CLI.

Output is JSON. Add `--table` for a readable view. Notes and errors go to standard error.

### Settings on macOS

```sh
quotabar settings list --table
quotabar settings get token-speed-focus --table
quotabar settings set theme dark
quotabar settings set middle-period 14-days
quotabar settings set token-speed-middle-period 14-days
quotabar settings set popover-opening-screen history
```

`settings list` shows each setting, its value, and the values it accepts. Use `settings get`
to read a single setting. Keep QuotaBar open so the CLI can apply changes through the app.
The global shortcut, iCloud Sync, and Codex auto reset can be changed in the app.

| What to customize | Setting | Values |
|---|---|---|
| Screen when opening the panel from the menu bar or global shortcut | `popover-opening-screen` | `dashboard`, `history`, `token-speed` |
| Selected Total Spend period | `spend-period-slot` | `first`, `middle`, `last` |
| Metric that spend figures and trends lead with | `spend-focus` | `tokens`, `api-cost` |
| Header chart in Usage History | `history-chart-range` | `30-days`, `90-days`, `all-time` |
| Number of model rows before expanding a card | `history-model-limit`, `token-speed-model-limit` | `3`, `4`, `5`, `10`, `20` |
| Full model identifiers in History and spend details | `show-full-model-ids` | `on`, `off` |
| Main figure in Token Speed | `token-speed-focus` | `speed`, `response-time` |
| Selected Token Speed period | `token-speed-period-slot` | `first`, `middle`, `last` |
| Date range for each Token Speed slot | `token-speed-first-period`, `token-speed-middle-period`, `token-speed-last-period` | `today`, `yesterday`, or 1–90 days, such as `14-days` |

Slot selection uses the position of the segment. Edit the dates separately using the period settings.

### Retained History and Menu Bar Visibility on macOS

```sh
quotabar customize history
quotabar customize history codex exclude
quotabar customize history codex include
quotabar customize history "grok build" exclude
quotabar customize menu-bar all hide
quotabar customize menu-bar all show
quotabar customize menu-bar codex-family hide
quotabar customize menu-bar codex-family show
```

`customize history` lists saved usage for providers and accounts whose sources are unavailable,
including the Grok Build accounts you have switched away from. Their usage is part of the one Grok Build card.
It shows the name, ID, first and last day, day count, token count, and whether the usage counts toward totals.
Use the name or ID with `include` or `exclude` while QuotaBar is running. Excluding it preserves the saved data.
Use the bundled helper at `/Applications/QuotaBar.app/Contents/Helpers/quotabar` if `quotabar` is outside your PATH.

## History scan mode and queue

```sh
quotabar scan mode                     # print the current mode
quotabar scan mode on-demand           # scan history only when requested
quotabar scan mode automatic           # restore scheduled history scans
quotabar scan enqueue                  # scan all enabled providers with history
quotabar scan enqueue codex            # scan enabled Codex accounts
quotabar scan status                   # inspect queued jobs, retry times, and unreadable entries
quotabar scan retry <request-id>        # make a failed request eligible again
quotabar scan claude-folders            # list additional Claude history folders
quotabar scan claude-folders set <folder> ...
quotabar scan muse-folders              # list additional Muse Code sessions folders
quotabar scan muse-folders set <folder> ...
quotabar scan opencode-providers        # list extra OpenCode provider IDs
quotabar scan opencode-providers set <provider-id> ...
```

Mode and queue changes persist across relaunches. On-demand mode keeps live quota checks running
and pauses recurring history, including the local history scans used for iCloud. The signed menu-bar
app runs the queued scans in the background, one request at a time. The CLI can queue a scan while
the app is closed. For an immediate one-shot refresh, use `quotabar <provider> --force`.

A provider or account ID that isn't available yet stays queued until QuotaBar knows and enables it.
One damaged or newer-format request file does not prevent the rest of the queue from running.
`scan status` reports those files and QuotaBar leaves their contents intact. An interrupted claim
becomes eligible five minutes after it started. If cancellation stops a claimed scan before any
work starts, it is eligible again immediately. If a request only partially succeeds, subsequent
attempts only scan the remaining providers. Failures retry after 15 minutes and then after one hour.
After three failures the job stays queued for an explicit retry. A successful request leaves the
queue. Worker errors preserve each affected provider's last good history.

Pass a Claude configuration folder or its `projects` directory to add history. QuotaBar uses
`.claude.json` to match the folder to its account and organization. If that account has no existing
live card, QuotaBar opens a history-only account card. The folder list lives in
`~/.quotabar/claude-history.json` and survives app updates. Set an empty list with
`quotabar scan claude-folders set`. Restart QuotaBar to discover newly configured accounts.
Run `quotabar scan enqueue claude` to request a fold.

For Muse Code, pass the `sessions` directories you want QuotaBar to include alongside its
usual history. The paths are stored in `~/.quotabar/muse-history.json` with owner-only permissions
and survive app updates. Run `quotabar scan muse-folders set` with no folders to clear the
list. On macOS, automatic history mode picks up changes while QuotaBar is running. Use
`quotabar scan enqueue muse` there to request a scan in either mode. On Windows, use
`quotabar-cli.exe scan muse-folders set <folder> ...` and refresh Muse Code in the app.

For OpenCode on macOS, pass extra `providerID` values from `opencode.db` (for example `subq`) to
include them in spend tiles, usage history, and local usage detection alongside `opencode-go` and
`opencode`. The list lives in `~/.quotabar/opencode-history.json` with owner-only permissions and
survives app updates. Go cap meters remain `opencode-go`-only. Run
`quotabar scan opencode-providers set` with no IDs to clear the list, then
`quotabar scan enqueue opencode` to request a scan. Windows has no equivalent command yet.

## Install on `PATH`

In QuotaBar, open **Settings → Tools & Support → Command Line** and click **Install…**. After the standard macOS
administrator prompt, `quotabar` is available globally in new terminal sessions. The installed symlink
points to the signed helper inside QuotaBar, so in-place app updates also update the command.

Exit codes are `0` for success, `2` for invalid arguments or an unknown provider, and `4` when a
refresh or local read fails.

## Extra Codex Accounts on macOS

Agents and scripts can add Codex accounts without opening Settings. Sign the account in with
Codex's own login first, then register its home:

```sh
CODEX_HOME=~/.codex-work codex login
quotabar accounts add codex ~/.codex-work
quotabar accounts list
quotabar accounts visibility codex <account-id> link-only
quotabar accounts visibility codex <account-id> automatic
quotabar accounts restore codex <account-id>
quotabar accounts remove codex ~/.codex-work
```

`add` checks that Codex saved a readable sign-in in that folder before registering it. The path must be
absolute or start with `~/`; a relative path is rejected instead of being read from the current
directory. The CLI never
reads the Keychain; if the home's sign-in lives only in the Keychain, use **Customize → Codex → Manage Accounts →
Use Existing Codex Home…** instead. QuotaBar stores only the folder path. A running QuotaBar reloads its
Codex cards right away. With two or more accounts they share one dashboard card unless **Combine
Accounts on Dashboard** is off. `remove` only stops tracking the folder; it never deletes Codex files.
Output is JSON, and errors exit nonzero.

Use the exact account ID from `accounts list` to control one Codex account. `link-only` keeps its
connection available in the background while hiding its card and menu-bar rows. `automatic`
returns it to the plan-based default. When QuotaBar first verifies a Free plan, it hides the account
and gives the link 30 days to upgrade. An expired link stops checking the account and appears as
`removed` in the CLI. Saved usage continues to count in Usage History and Total Spend. `restore`
starts a new check and keeps a still-Free account hidden for a new 30-day window. These commands
preserve the original Codex sign-in and files.

## Custom Provider Usage

Register a provider bundle once per subscription. Use the same provider ID for subscriptions you
want grouped in Token Speed. The IDs are stable identifiers for scripts. The display name is optional.
To link receipts to an existing provider card, use its provider ID, such as `cursor` or `devin`.
Use the same ID you used to add a JSON provider card. For Claude and Codex, use the family ID
`claude` or `codex`. A linked bundle follows the provider's enablement and display order.
Use `quotabar` on macOS or `quotabar-cli.exe` on Windows with the same arguments.

```sh
quotabar provider add my-provider personal --name "My Provider"
quotabar provider add my-provider team
quotabar provider list
```

Send completed usage receipts from your agent or existing proxy as JSON Lines. Use the timestamp
of the first output token and the completion timestamp from the same response, in Unix
milliseconds. Use the output-token count reported for that response. Skip responses that did
not report an output count or a measured interval. The collector accepts durations from 200 ms
to 5 minutes and output counts from 1 to 10 million. The example below is a historical receipt
that illustrates the format. Send current receipts to see them in Token Speed.

```sh
printf '%s\n' '{"responseId":"response-1","model":"my-model","firstOutputMs":1795262398000,"finishedMs":1795262400000,"outputTokens":120}' |
  quotabar provider receive my-provider team
```

`model` may be omitted when the provider did not identify it. Give each response a stable ID
within its subscription. For Freebuff in-flight steps, use `<hosted run id>:<step id>` so
QuotaBar can match the step to the run the history API reports. An identical retry is counted once. If a retry changes any usage field,
the CLI rejects that batch and preserves the earlier receipt. The receiver accepts a live pipe,
commits complete batches as they arrive, and prints recorded and duplicate counts when stdin
closes. On error it exits nonzero. Previous batches remain committed, so retrying a stream with
the same response IDs is safe.

Open **Token Speed** in QuotaBar and refresh it if it is already open. The bundle shows a
combined reading with a model breakdown. When the provider also has native timing, the receipt
reading has a **Receipts** label and keeps its own count. On macOS, `quotabar --diagnose-tps` reports timing
coverage for the installed provider IDs, the `receiptTargetID` each provider accepts, and separate
receipt rates for each subscription. The receiver stores timing, model, and output counts in
`~/.quotabar/provider-usage.sqlite3`. The agent or proxy continues to call its own endpoint.
Receipts carry neither prompts nor API credentials.

For Freebuff timing receipts, use the provider ID `freebuff` or an ID beginning with `freebuff-` or `freebuff_`.
Token Speed uses the saved Freebuff catalog, or a built-in list until one is saved, to display known model names, including legacy IDs.
Unknown IDs use their model slug. The original receipts stay intact.

## Local ChatGPT and Codex History

Add named Codex-compatible transcript homes without adding a subscription login or changing code:

```sh
quotabar provider history set chatgpt --name ChatGPT --home ~/.local/share/chatgpt/codex-home
quotabar provider history set chatgpt --home /path/to/first/home --home /path/to/second/home
quotabar provider history set chatgpt --name "My ChatGPT"
quotabar provider history set chatgpt --cost estimates
quotabar provider history set chatgpt --cost none
quotabar provider history list
quotabar provider history remove chatgpt
```

These homes contribute tokens, estimated dollars, and measured TPS to the existing Codex card and
history. Estimates use the shared model pricing catalog and represent API-equivalent value, not
billed spend. Use `--cost none` for tokens only, or `--cost estimates` to restore estimates (the
default). Sources start enabled when registered and add no subscription quota meters. Keep Combine Accounts on Dashboard on
to share a card. Changes reload in the running app without rebuilding or restarting.

A home contains native Codex `sessions` or `archived_sessions`. Repeating `set` preserves the source
ID and customization. Omitted fields keep their values; supplied homes replace the list. `list`
returns names, canonical folders, cost modes, and the provider IDs accepted by `customize`. Removing a source
leaves the logs and retained history intact. Use `quotabar customize history` to exclude old totals.

Each source ID gets one row in the Codex usage breakdown. Register separate IDs to see adapters
separately while keeping one Codex card:

```sh
quotabar provider history set chatgpt-personal --name "ChatGPT (Personal)" --home /path/to/personal/codex-home
quotabar provider history set chatgpt-work --name "ChatGPT (Work)" --home /path/to/work/codex-home
```

Repeating `--home` on one source combines those folders into one breakdown row. Rows appear when
they have usage in the selected period; an older account can appear in 30 Days but not 7 Days.
See [Codex](providers/codex.md#local-chatgpt-history-sources) for details.

## Provider Cards on macOS

Add a service QuotaBar doesn't support yet from a JSON file. See [Provider cards](provider-cards.md).

```sh
quotabar provider card new https://api.example.com/v1/usage   # asks for the key, checks, and adds
quotabar provider card add my-service.json
quotabar provider card list
quotabar provider card remove my-service
```

## Extra Antigravity Accounts on macOS

Show limits for more of your own Antigravity accounts on the same card:

```sh
quotabar provider account add antigravity Work
quotabar provider account add antigravity Lab --home ~/agy-lab
quotabar provider account list
quotabar provider account remove antigravity Work
```

`add` prints a sign-in command to run once. The list is saved in
`~/.quotabar/antigravity-accounts.json`, so it survives app updates, and a running app picks up
changes right away. `remove` keeps the account's folder and sign-in. See
[Antigravity](providers/antigravity.md#more-than-one-account).

## Custom Provider Quotas on macOS

Freebuff supports a local quota recipe on its existing card. The Token Speed subscriptions
above are managed separately.

```sh
quotabar provider quota set freebuff ~/freebuff-quota.json
quotabar provider quota list
quotabar provider quota remove freebuff
```

The CLI stores a validated copy in `~/.quotabar/provider-quotas/`, where it survives app
updates. The app and CLI use it on their next refresh. Run `quotabar freebuff --force` to
refresh immediately and read the available quota and balance values.

A version 1 recipe provides a session path and optional request headers. For hosted
history, add an optional `history` object with the same fields. QuotaBar appends the
history resource and pagination to that path.

```json
{
  "version": 1,
  "session": {
    "path": "/example/session",
    "headers": { "X-Example-Format": "v2" },
    "timeZoneHeader": "X-Example-Timezone"
  }
}
```

Keep credentials out of the recipe. QuotaBar uses the existing Freebuff sign-in, sends
read-only requests to Freebuff's origin, and disallows redirects. Removing the recipe
returns the card to saved measurements on the next refresh.

## Windows

The per-user installer includes `quotabar-cli.exe`. It does not change `PATH`.

```powershell
& "$env:LOCALAPPDATA\QuotaBar\quotabar-cli.exe" read codex
& "$env:LOCALAPPDATA\QuotaBar\quotabar-cli.exe" read codex --force --diagnose
```

Omit the provider to read all enabled providers. On Windows, `read` reuses the tray app's
fresh cache and refreshes missing or stale data in-process. It returns the last good snapshot
when a refresh fails, with an error and a nonzero exit code. The tray app remains the only
writer of the usage snapshot cache. Windows diagnostics (`quotabar.windows.diagnostics.v1`)
include provider snapshots, freshness, warnings and errors.

Live CLI commands and the terminal dashboard use each base card's saved credentials and registered
Codex home from the app. They reload that selection on every refresh. An unreadable account store
shows an error instead of switching to this PC's login. Changes to the login before the probe's
receiver accepts it reject the old quota and daily history. Their provider inventory still contains
base cards only; use `read` to select a saved extra account.

Live probes also retain daily usage when Save History is enabled in the desktop app. The CLI
saves rows after its timeout receiver accepts a successful result; the dashboard saves them in the
background so keyboard input stays responsive.
Failed probes and results rejected by the timeout receiver do not save daily rows. Turning Save History
off stops new daily writes. This is separate from the dashboard's optional JSONL snapshot history.
The dashboard keeps the account selection locked until it applies queued usage to its card, sparkline
and optional JSONL file. A slow or paused dashboard can delay saved-account changes during that step.
Closing the dashboard discards queued results and releases those locks. Snapshot-write failures keep
the usage visible and show an error in the status line.

## Headless Panel on macOS

`quotabar headless-panel` opens an invisible copy of the panel on your saved usage, clicks and hovers
by label, and saves screenshots. Your real panel, settings, and pointer are untouched. See
[Check the Interface Headlessly](development/debugging.md#check-the-interface-headlessly).

## Backend Diagnostics

`--diagnose` prints `quotabar.diagnostics.v1` JSON instead of scalar limits. The report contains
normalized snapshots and token coverage, resolved widget values, enabled and pinned metric IDs,
active session clocks, separate quota/history ages, and explicit findings. It uses the app's
provider, widget, and menu-bar data paths without rendering views. `--force` requests a fresh read;
without it, the normal shared-cache rules apply. Warnings and errors produce exit status 4, while
still returning the report. Diagnostic output includes usage and model names; review it before sharing.

If macOS grants a provider's Keychain item to the app but not its CLI helper, the installed app
executable supports the same headless path:

```sh
/Applications/QuotaBar.app/Contents/MacOS/QuotaBar --diagnose freebuff --force
```

This exits before starting SwiftUI, the menu-bar controller, servers, or timers. It can run beside
the normal app and uses its existing silent credential access. Refresh errors stay visible even
when usable older snapshots or newly scanned local history remain available.
