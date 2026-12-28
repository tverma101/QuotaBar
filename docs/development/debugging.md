# Debugging and Capturing Logs

How to run a local build and watch what the app is doing — useful when a provider misbehaves or you're
chasing a startup or refresh problem.

## Run a local build

The project script owns the build/run loop. From the repo root:

```sh
./script/build_and_run.sh          # build and launch the dev app from dist/
./script/build_and_run.sh build    # build and stage only, don't launch
./script/build_and_run.sh verify   # launch and confirm the process is running
```

The script builds a signed app bundle under `dist/` and launches it in place — nothing is installed to
`/Applications`. The dev build uses its own bundle id (`com.tverma101.quotabar.dev`), so it keeps its
own settings and keychain and never disturbs a released QuotaBar. It ships no update feed, so it never
checks for updates.

## Stream logs

To watch the app's logs live while you reproduce an issue:

```sh
./script/build_and_run.sh logs
```

This launches the dev app and then streams its unified logs. Under the hood it filters the system log to
the app's process, equivalent to:

```sh
log stream --info --style compact --predicate 'process == "QuotaBar"'
```

To read logs *after the fact* instead of live, use `log show` with a time window:

```sh
log show --last 10m --info --predicate 'process == "QuotaBar"'
```

## Log file

In addition to the unified log above, the app writes a file log to
`~/Library/Logs/QuotaBar/QuotaBar.log` — this is what to send with a support report. It is capped at
~10 MB with one `.1` archive. Raise the detail in **Settings -> Advanced -> Log Level** (use **Debug**
for full detail), then grab the file with **Copy Log Path** or **Reveal in Finder** in that same
section. See [Logging](logging.md) for the levels, subsystem tags, and the never-log-secrets guarantee.

## Account log lines

The launch-time account pass (which account is signed in at the Claude/Codex default home) leaves a
short trail in the log file:

- `accounts: claude default identity resolved (claude@<hash>)` — the default login named its account.
  The hash is derived from the account id, so two launches by the same account always match.
- `accounts: codex default identity unresolved — …` — a login exists but its account can't be named
  with certainty this launch (an auth file without an account id, or a keychain credential whose
  secret we don't read at launch). The card works as before; it just can't participate in
  account-aware features yet.
- `stale account cache discarded for claude` — the account at the default home changed between
  launches, so the previous account's cached snapshot was dropped instead of painting under the new
  login.
- `account identity read skipped for claude, codex: login shell cold and no shell-environment
  snapshot exists yet` — the login-shell capture failed after its one bounded retry, so the named
  families were left unread this launch; a successful later launch persists a snapshot for fallback.

## Check the Interface Headlessly

`quotabar headless-panel` runs a second, invisible panel on this Mac's saved usage. Use it to see a
change working without touching the real panel, the pointer, or the keyboard. It works from a plain
build, or from an installed app as `quotabar headless-panel`.

```sh
swift build --disable-index-store
.build/debug/quotabar-cli headless-panel --dark --out /tmp/panel \
  open history click Codex shot accounts \
  open speed hover "Over Time@0.3,0.5" shot readout
```

| Step | What it does |
|---|---|
| `open SCREEN` | Goes to `usage`, `history`, `speed`, `customize`, or `settings` |
| `click TEXT` | Clicks the control whose label is, starts with, or contains the text. After a menu opens, clicks its entries by title |
| `menu TEXT` | Opens an element's right-click menu |
| `hover TEXT[@X,Y]` | Rests the pointer on an element; X and Y run 0–1 across it |
| `list` | Prints everything on the screen |
| `shot NAME` | Saves the whole panel, at full height, as a PNG, plus `NAME-popup.png` for an open tooltip, popover, or alert |
| `wait SECONDS` | Lets something finish |

Each step waits for the screen to settle. If a label isn't found, the error lists what is on screen.

- **Nothing is saved or sent.** The run is sandboxed: no internet access, no file writes outside the
  `--out` and temporary folders, and settings changes last only for that run. It shows the usage the
  app last saved and never refreshes providers.
- **Images show real data**, which can include account emails. Mask them before sharing.
- **Nothing appears on screen.** Every window the run opens is fully transparent, menus are read
  instead of shown, and file pickers cancel.
- **Not covered:** the menu-bar icon itself, opening and closing the panel, dragging, and typing.

`HeadlessPanelTests` covers reading, clicking, hovering, and the sandbox. `script/test_suites.sh --build`
also opens every screen, so CI fails if an app change breaks the command.

## Capture the Panel Without Focus

This opens the real panel of a running development app. To check the interface, use the headless
panel above; use this only for problems with the panel window itself.

Start the development app with capture enabled, then request the current panel or open a mode
without making QuotaBar the foreground app.

```sh
open -g --env QUOTABAR_PANEL_DIAGNOSTICS=1 dist/QuotaBar.app
swift script/diagnose_panel.swift --peek tps
swift script/diagnose_panel.swift
```

If the development app was already running, quit it before launching with the capture environment
variable. Use `--peek quota` for the quota dashboard, or omit `--peek` to capture whichever screen
is already open. The JSON includes the panel’s pixel dimensions, key-window state, whether the
frontmost app changed, and the path to the PNG in your macOS temporary directory. The tool captures
only QuotaBar’s panel. It needs a graphical login session, and draws through AppKit without a Screen
Recording grant. A first TPS capture can show the loading state. Run the capture again to see the
finished rows.

For the TPS backend alone, run the packaged CLI’s `quotabar --diagnose-tps`. It reads local timing
directly and returns output tokens, measured seconds, sample counts, and provider and model rates
as JSON. The `providerCoverage` map shows native timing and receipt availability by dashboard
provider ID. Custom bundles include separate subscription rates. Rate fields are absent when there is
no measurement. Add `--warm-cache` to prime the cache and report a second scan in the same process.
The report counts parsed transcript files and Antigravity databases alongside cache hits.

## Tips

To refresh or open the running app's real panel without clicking the menu bar, use its control command.
To check the interface, use the [headless panel](#check-the-interface-headlessly) instead.

```sh
./script/diagnose.sh show
./script/diagnose.sh show freebuff
./script/diagnose.sh refresh freebuff
./script/diagnose.sh close
```

Omit the provider ID to refresh all enabled providers. Diagnostic refresh bypasses the snapshot cache
and failure backoff, keeps Keychain prompts disabled, and never enables a provider or changes layout.
`BUNDLE_ID=com.tverma101.quotabar.dev` targets a running development build. The commands use local
distributed notifications; the HTTP API stays read-only.

- **A provider shows an error.** Reproduce with `logs` running, then check that provider's page in
  `docs/providers/` for what its error states mean and where it reads credentials from.
- **Nothing updates.** Refresh runs on a timer and respects the cache; see
  [Refreshing & caching](../refreshing.md) for when a network call actually happens. Use the per-provider
  "Refresh" in the row's context menu to force one.
- **Permissions / keychain prompts on every rebuild.** The script signs with a stable Apple Development
  identity so **Always Allow** grants survive rebuilds of the same bundle ID. Development and production
  are separate app identities, so each needs its own initial grant. The build script requires a stable
  signing identity by default; ad hoc signing is available only with `ALLOW_ADHOC_SIGNING=1` and cannot
  preserve grants across rebuilds. Background reads, existence checks, and credential writes disable
  both legacy Keychain UI and local authentication UI. The legacy switch is shared across providers,
  so native operations are serialized while it is set. An explicit Refresh gets one dialog budget,
  and a cancelled item is retried only by a later explicit Refresh. Repeated dialogs within one action
  indicate a regression in the shared gate. This also covers Claude Desktop's Safe Storage key.
- **Inspect the local API.** With the app running, `curl 127.0.0.1:6736/v1/usage` shows the same usage
  snapshots the UI uses — handy to confirm whether a problem is in fetching/mapping or in the UI.
