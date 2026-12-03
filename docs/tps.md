# Output Speed (TPS)

QuotaBar can show how fast a provider's model actually produced output, measured from the session
transcripts already on this Mac. The row reads like `63.2 tok/s · 24 turns`. It is **off by default**;
turn it on for a provider in **Customize**.

## What the number means

One reading is one completed model response: output tokens divided by the time from the request's
trigger to the last generated token. Thinking tokens count, because they are part of the output. The
wait for the first token counts too, because that is the delay you actually sit through. A response
that wrote text and then called a tool is still one request and is counted once.

The row shows the **median** over the last seven days, plus how many responses back it. A median keeps
one unusually long autonomous run from defining your speed. A short answer always reads slower than a
long one: every turn pays a fixed startup cost, so that cost is a larger share of a 60-token answer
than of a 3,000-token one. Compare the same kind of work, not a one-line reply against a long run.

## How each provider is measured

### Claude

- Claude writes one transcript line per streamed content block. The blocks of one request share a
  `requestId`, so QuotaBar groups them and reads the request's usage once.
- The end is the last block's timestamp. The start is the user prompt or tool result that triggered
  the request. QuotaBar follows the conversation's `parentUuid` chain past the `attachment`, `system`,
  and `progress` records Claude writes while an answer is already arriving; using the immediate parent
  as the start is a known way to produce impossible readings.
- A replayed copy in a subagent or sidechain file is folded into the main copy.
- A turn is left out when its trigger is missing (for example, cut off by the bounded tail read), it
  produced no output tokens, it took under 50 ms or over 15 minutes, or the result would exceed
  2,000 tokens per second. Those limits reject broken timestamp pairs instead of publishing them.

### Codex

- Codex records native timing. Reasoning and agent-message items carry their own start and end; tool
  items are the shell or MCP work between model calls and are not part of generation time.
- Output tokens come from `token_usage_record` (one per response). Older rollouts without it use the
  measured `token_count` deltas.
- A response without a matching item span is skipped rather than borrowing another response's window.
- When a rollout has no item spans at all, a single-response turn with no tool items falls back to the
  turn's own native start and end — the one shape where whole-turn time is model-active time.

## Efficient by construction

- Only the 24 most recently written transcripts are considered, and only their newest 1 MiB. A
  multi-gigabyte session costs the same as a small one.
- A file whose identity and modification stamps are unchanged is served from a bounded in-memory cache
  with zero file reads. A session that changed is re-read from its newest 1 MiB, never from its
  beginning.
- The scan reuses the file list the spend scan just discovered, so account ownership and peer-home
  filtering are not repeated.
- Measurement rides the existing local-history refresh. It never makes a network call and never delays
  the live quota meters.
- Only timestamps, token counts, model names, the recorded speed tier, request/turn identity, and the
  conversation links needed to find the trigger are used. Prompts, responses, tool output, and
  credentials are never extracted, logged, or sent anywhere.

## What it is not

- **Not a benchmark.** It describes this Mac, these sessions, and this network. It is not a universal
  model ranking.
- **Derived Claude timing includes local overhead** — queueing, prompt processing, and the stream's
  start — because Claude's transcript records no time to first token. Codex timing is native.
- **Fast and standard turns are mixed.** The transcript's speed tier is carried with each reading, but
  the row shows the combined median, so a recent fast-mode turn can raise it.
- **Seven days is a sample, not a history.** Very heavy use can leave older turns outside the newest
  24 transcripts; the sample count on the row says how many responses are behind the number.
- **Unknown formats are skipped, never guessed.** If a provider changes its transcript shape, affected
  turns stop contributing. With no readable turns left, the row has no value rather than an estimated
  or borrowed one.
- **Only native transcripts are measured.** Claude usage routed through pi and Codex requests seen
  only in FCC or Router ledgers count in spend but not in TPS; those sources do not use the transcript
  formats measured here. A run that writes no transcript (for example, Claude's
  `--no-session-persistence`) cannot be sampled.
- **Claude is scoped to the card's account.** The TPS scan uses the same account-owned files as that
  card's spend tiles. Codex uses the card's Codex home and the same peer-home attribution as its spend
  scan.

## Where it appears

The row is a normal Customize metric (`TPS`) for Claude and Codex. It is registered off by default and
sits after the Usage Trend row. When you enable it, it is always visible until you drag it below the
card's caret. Like other unbounded rows it can be starred for the menu bar; the strip shows the rate
alone so it stays short.
