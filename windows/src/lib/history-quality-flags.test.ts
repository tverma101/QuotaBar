import { expect, it } from "vitest"
import { buildTokenTimeline } from "./history-token-timeline"
import { aggregateTotalSpend, totalSpendRows } from "./total-spend"
import type { UsageDailyRow } from "./usage-daily"
import { summarizeUsageHistory } from "./usage-history-summary"

const now = new Date(2026, 6, 15, 12)
const day: UsageDailyRow = {
  instanceId: "hermes", displayName: "Hermes", dayKey: "2026-07-15",
  totalTokens: 100, inputTokens: null, outputTokens: null, costUsd: 0.5,
  source: "local_logs", ingestedAtMs: 0,
}

it.each(["isPartial", "tokenCountSaturated"] as const)(
  "keeps a saved %s day qualified across history and Total Spend", (flag) => {
    for (const enabled of [true, false]) {
      const rows = [{ ...day, [flag]: enabled }]
      const summary = summarizeUsageHistory(rows, now)
      expect(summary.today.tokensLowerBound === true).toBe(enabled)
      expect(summary.today.costIncomplete).toBe(enabled)
      const timeline = buildTokenTimeline(rows, now, "30 Days")
      expect(timeline.buckets.at(-1)!.saturated.has("hermes")).toBe(enabled)
      const spend = aggregateTotalSpend({
        period: "Today", providers: [{ id: "hermes", displayName: "Hermes" }],
        outputs: {}, dailyRows: rows, now,
      })
      const entry = totalSpendRows(spend, "tokens")[0]!
      expect(entry.tokens?.lowerBound === true).toBe(enabled)
      expect(entry.cost?.lowerBound === true).toBe(enabled)
      expect(entry.cost?.value).toBe(0.5)
    }
  },
)
