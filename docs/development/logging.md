# Logging

QuotaBar keeps a file log so you can capture what the app was doing and share it with support when
something misbehaves. Lines at or above your chosen level also go to the macOS unified log, so raising
the level to Debug surfaces the extra detail in both places (see [Debugging](debugging.md) for
`log stream`).

## Where the log file lives

```
~/Library/Logs/QuotaBar/QuotaBar.log
```

The easiest way to grab it: open Settings -> Advanced and use **Copy Log Path** (puts the path on the
clipboard) or **Reveal in Finder** (selects the file in a Finder window). No Terminal needed.

## Changing the log level (Settings -> Advanced)

The **Log Level** picker controls how much detail is written. Your choice persists across launches and
takes effect immediately — no restart.

| Level | What it captures |
|---|---|
| Error | Only failures. |
| Warning | Failures plus things that look wrong but recovered. |
| Info | The normal story: refresh start/end, per-provider results, cache and auth milestones. |
| Debug | Everything, including per-request and per-cache-check detail. |

The release default is **Info** — quiet but useful. **Debug** is opt-in; turn it on only while
reproducing a problem, since it is much noisier.

If a local usage log exists but cannot be read, QuotaBar writes one warning and skips it for that
refresh. It does not repeat the warning every five minutes; it warns again only if the file recovers
and later becomes unreadable again.

Any provider refresh that takes 10 seconds or longer writes a Warning-level `[refresh]` line with the
provider ID, elapsed milliseconds, and threshold. This is visible at the default Info setting, so a
slow local-log scan or network call can be identified from a normal support log without reproducing it
with Debug enabled. The warning is diagnostic only: other provider cards still update independently,
and the slow provider is allowed to finish.

## Subsystem tags

Every line is prefixed with a bracketed tag so the log is easy to grep:

`[refresh]` `[cache]` `[http]` `[auth]` `[keychain]` `[menubar]` `[updates]` `[config]`
`[subprocess]` `[localapi]`, plus per-provider tags like `[plugin:claude]` and `[auth:claude]`.

For example, to follow just the refresh cycle:

```sh
grep '\[refresh\]' ~/Library/Logs/QuotaBar/QuotaBar.log
```

## What is never logged

Secrets never reach the log. Access/refresh tokens, cookies, session tokens, and API keys are redacted
before any line is written (a sensitive value becomes `first4...last4`, or `[REDACTED]` when too short
to mask safely), and filesystem paths under your home directory are replaced with `[PATH]`. Response
bodies are never logged in full; on an HTTP error the app may record a redacted, truncated (≤500 byte)
preview at Debug to aid diagnosis — run through the same redaction first. The redaction rules match the
original app's, and a test suite guards them.

Windows support reports keep the existing 2 MiB log limit. They read only the captured file length
from one open handle and omit an incomplete final row rather than publishing a partial log entry.
Oversized logs remain omitted.

Windows HTTP logging omits the response-body preview entirely when a body exceeds the bounded
redaction input limit (12 KiB). Recognized credential fields in JSON response bodies are fully
masked before other patterns are applied.

## Write path

The shared file sink queues open, appends, and rotation on a serial background queue, so a slow disk
never blocks the UI or a refresh. Lines keep their order. Lines queued in one burst are written
together in one write when they fit under the size cap; a burst that crosses the cap falls back to
one-line-at-a-time rotation, so rotation points do not change. The app flushes the queue when it
quits, and the CLI flushes before it exits. Lines still in memory are lost if the process crashes
or is killed. If a disk stalls long enough to fill the pending buffer (1 MiB or 4,096 lines), new
file-only lines are omitted rather than growing memory indefinitely. A warning records the number
omitted in the file and unified log; individual messages still go to the unified log. Flush waits
for previously accepted lines, even if producers keep logging.

## File size cap

The log is capped at ~10 MB. When it fills up, the current file is rotated to `QuotaBar.1.log` and a
fresh `QuotaBar.log` starts, so a long-running session can never fill your disk (at most ~20 MB across
the live file and one archive). An oversize file left over from a previous session is rotated once at
launch.

> Note: the dev build and a released build both write to the same `QuotaBar.log`. Running them at the
> same time interleaves their lines — fine for normal use, worth knowing if you debug both at once.
