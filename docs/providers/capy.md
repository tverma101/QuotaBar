# Capy

QuotaBar shows token usage from the [Capy](https://capy.ai) app on macOS. No API key is needed, and
free models count too.

## What it shows

| Row | Shows | Needs a key |
|---|---|---|
| Usage Trend | Tokens or estimated cost for each day | No |
| Today, 7 Days, 30 Days | Tokens, and what they would cost at public API prices | No |
| This Month | The same; off by default, turn it on in **Customize** | No |
| Billed This Month | What Capy billed | Yes |
| Balance | Remaining Capy credit, when your account has one | Yes |

The dollar amounts next to tokens are estimates, not charges. A free model still shows what its tokens
would cost at its normal price. For DeepSeek V4.1 Flash, that is DeepSeek's own price, which doubles in
weekday peak hours. Models appear without Capy's vendor prefix or its "-ads" label for free models.

**Token Speed** also shows how fast each Capy model writes. Capy only records how long a whole reply took,
so once a model has 80 replies, QuotaBar estimates the wait before writing and leaves it out. That speed is
marked **est.** Until then it is marked **incl. wait** and reads lower.

## Turn it on

Turn on **Capy** in **Customize**. QuotaBar finds the chats Capy saved on this Mac.

To also see billing, create a key in Capy under **Settings → API** and paste it into the Capy card's API
Key section. If billing can't load, your local usage stays on the card.

## What it counts

- **Chats on this Mac.** Capy saves a chat here when you open it in the app. Chats you only used on
  another device or on the web aren't counted until you open them here.
- **Finished replies.** Each counts once. Tokens include cached input and reasoning. Small requests to name a chat
  count when Capy includes them in the thread total.
- **Thread totals.** QuotaBar also reads the usage summary Capy saves locally. It adds only
  the difference above the replies, subtasks, and any earlier summaries already counted. If Capy first saves a total
  for an older thread today, the missing amount appears today.
- **Subtasks.** When a chat reports a subtask’s running total, QuotaBar counts the increase since
  its previous report. Opening the subtask later won’t count those tokens twice. A **≥** means
  the recorded total may be incomplete. Work between reports is dated when Capy reports it.
  Token Speed uses only timed replies. Price estimates may use the mix of cached and new
  tokens from similar subtasks when Capy saves only a total.
- **Not imported Claude Code or Codex chats.** Their own cards already count them.

With automatic refresh on, QuotaBar watches for changes to Capy’s local history. It checks
changes about every 15 seconds while usage is visible and within five minutes when hidden.
It reads only the files that changed, within the [CPU limit for scans](../refreshing.md#cpu-limits-for-scans).

Capy clears old chats from this Mac. QuotaBar keeps their token counts for a year, without any chat text.

## When something is wrong

- **No Capy chats found:** open the Capy app and a chat, then refresh.
- **A finished subtask still shows ≥:** open that subtask in Capy and refresh QuotaBar so it can
  read any newly saved replies. Capy may have saved only an earlier report in the parent chat.
- **Some Capy chats could not be read:** QuotaBar tries again on the next refresh. If it stays, a Capy
  update may have changed how it saves chats. The log names the files and the reason. Images saved
  beside chats are skipped and don't cause this message.

The Windows app doesn't support Capy yet.
