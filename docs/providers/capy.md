# Capy

QuotaBar shows token usage from the [Capy](https://capy.ai) app on macOS. No API key is needed, and
free models count too.

## What it shows

| Row | Shows | Needs a key |
|---|---|---|
| Today, This Month | Tokens, and what they would cost at public API prices | No |
| 30 Days (On Demand) | The same, including today | No |
| 7 Days, Usage Trend | Off by default; turn them on in **Customize** | No |
| Billed This Month (On Demand) | What Capy billed | Yes |
| Balance (On Demand) | Remaining Capy credit, when your account has one | Yes |

The dollar amounts next to tokens are estimates, not charges. A free model still shows what its tokens
would cost at its normal price.

**Token Speed** also shows how fast each Capy model replies. The time runs from sending a request to its
finished reply, so it includes reading the prompt. After 80 replies, the card adds an estimate of the
writing speed alone.

## Turn it on

Turn on **Capy** in **Customize**. QuotaBar finds the chats Capy saved on this Mac.

To also see billing, create a key in Capy under **Settings → API** and paste it into the Capy card's API
Key section. If billing can't load, your local usage stays on the card.

## What it counts

- **Chats on this Mac.** Capy saves a chat here when you open it in the app. Chats you only used on
  another device or on the web aren't counted until you open them here.
- **Finished replies.** Each counts once. Tokens include cached input and reasoning. The small requests
  Capy makes to name a chat aren't included.
- **Not imported Claude Code or Codex chats.** Their own cards already count them.

New replies appear within about a minute while QuotaBar is open, or up to 10 minutes while it's closed.

Capy clears old chats from this Mac. QuotaBar keeps their token counts for a year, without any chat text.

## When something is wrong

- **No Capy chats found:** open the Capy app and a chat, then refresh.
- **Some Capy chats could not be read:** QuotaBar tries again on the next refresh. If it stays, a Capy
  update may have changed how it saves chats.

The Windows app doesn't support Capy yet.
