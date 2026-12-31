import { expect, it } from "vitest"
import { splitSpendText } from "@/lib/spend-text"
import { dailySpendTrend } from "@/lib/spend-trend"
import type { UsageDailyRow } from "@/lib/usage-daily"

const row = (dayKey: string, totalTokens: number | null, costUsd: number | null) => ({ instanceId: "claude", dayKey, totalTokens, costUsd }) as UsageDailyRow

it("sums each day across providers, fills gaps with zero and ends today", () => {
  const rows = [row("2026-12-30", 5, 1), row("2026-12-30", 7, null), row("2026-12-28", 3, 2), row("2026-12-01", 99, 9)]
  const now = new Date(2026, 11, 30, 9)
  expect(dailySpendTrend(rows, "tokens", 3, now).map((day) => day.value)).toEqual([3, 0, 12])
  expect(dailySpendTrend(rows, "cost", 3, now).map((day) => day.value)).toEqual([2, 0, 1])
})

it("splits both amounts, keeps marks, and leaves a missing one null", () => {
  expect(splitSpendText("≈$1.50 · 2.1M tokens")).toEqual({ tokens: "2.1M", cost: "≈$1.50" })
  expect(splitSpendText("$42.10")).toEqual({ tokens: null, cost: "$42" })
  expect(splitSpendText("No usage")).toEqual({ tokens: null, cost: null })
})
