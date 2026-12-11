# Muse Code

QuotaBar reads local Muse Code completions for token history. It starts with the standard Muse data
directory (`$XDG_DATA_HOME/muse/sessions` or `~/.local/share/muse/sessions`). If that directory has no
recent completions, it checks the Muse homes already recorded in T3 Code's local cache. QuotaBar
does not start T3 Code or copy its credentials. Local token history is not a subscription allowance
and does not include billed dollars. The History tab and Muse metrics in Customize use these counts.

In automatic history mode, changes to Muse session logs queue a Muse-only history refresh at
most once a minute. QuotaBar also catches up once when it starts or when you enable Muse.
On-demand mode keeps history scans manual. These scans leave any saved quota meters in place.

Usage from the OpenCode app stays with OpenCode. If you run a separate Muse-to-OpenCode Go bridge,
set `QUOTABAR_OPENCODE_MUSE_SESSIONS` to its dedicated sessions directory so the same logs are not
counted in both cards.

Sign in to Meta through the Muse Code CLI, then turn on **Muse Code** in QuotaBar's Customize
screen. The card shows the subscription's **Session** (5-hour) and **Weekly** limits. It is
separate from OpenCode: Muse models billed through an OpenCode API key still count toward
OpenCode, not this card.

QuotaBar runs the installed Muse Code CLI (1.4.13 or newer) with `muse usage --json` and auto-update disabled. The command does not run a model turn. QuotaBar does not read the Keychain, copy your login, or fetch a separate API key. If Muse does not report an allowance or a window, QuotaBar does not invent a meter.

Session, Weekly, and Today appear by default, with no menu-bar pins. Today can show tokens even when the CLI reports no subscription allowance. Enable other history rows in Customize.
