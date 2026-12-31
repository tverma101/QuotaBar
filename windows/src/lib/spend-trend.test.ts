import { expect, it } from "vitest"
import { splitSpendText } from "@/lib/spend-text"
import { dailySpendTrend, spendTrendBars } from "@/lib/spend-trend"
import type { UsageDailyRow } from "@/lib/usage-daily"

const row = (dayKey: string, totalTokens: number | null, costUsd: number | null) => ({ instanceId: "claude", dayKey, totalTokens, costUsd }) as UsageDailyRow

it("sums each day across providers, fills gaps with zero and ends today", () => {
  const rows = [row("2026-12-30", 5, 1), row("2026-12-30", 7, null), row("2026-12-28", 3, 2), row("2026-12-01", 99, 9)]
  const now = new Date(2026, 11, 30, 9)
  expect(dailySpendTrend(rows, "tokens", 3, now).map((day) => day.value)).toEqual([3, 0, 12])
  expect(dailySpendTrend(rows, "cost", 3, now).map((day) => day.value)).toEqual([2, 0, 1])
})

it("follows the selected period and marks the days in the total", () => {
  const now = new Date(2026, 11, 30, 9)
  const rows = Array.from({ length: 90 }, (_, back) => {
    const date = new Date(2026, 11, 30 - back)
    return row(`${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, "0")}-${String(date.getDate()).padStart(2, "0")}`, 1, 1)
  })
  const bars = (period: Parameters<typeof spendTrendBars>[2]) => spendTrendBars(rows, "tokens", period, now)
  const sum = (period: Parameters<typeof spendTrendBars>[2]) =>
    bars(period).filter((bar) => bar.counted).reduce((total, bar) => total + bar.value, 0)

  expect(bars("7 Days")).toHaveLength(7)
  expect(bars("7 Days")[0]!.date).toEqual(new Date(2026, 11, 24))
  expect(bars("Today").map((bar) => bar.counted).lastIndexOf(true)).toBe(29)
  expect(bars("Yesterday").map((bar) => bar.counted).lastIndexOf(true)).toBe(28)
  expect(bars("Yesterday")).toHaveLength(30)
  expect(bars("90 Days")).toHaveLength(30)
  expect(bars("45 Days")).toHaveLength(23)
  for (const [period, days] of [["Today", 1], ["Yesterday", 1], ["7 Days", 7], ["30 Days", 30], ["45 Days", 45], ["90 Days", 90]] as const) {
    expect(sum(period), period).toBe(days)
  }
})

it("splits both amounts, keeps marks, and leaves a missing one null", () => {
  expect(splitSpendText("≈$1.50 · 2.1M tokens")).toEqual({ tokens: "2.1M", cost: "≈$1.50" })
  expect(splitSpendText("$42.10")).toEqual({ tokens: null, cost: "$42" })
  expect(splitSpendText("No usage")).toEqual({ tokens: null, cost: null })
})
