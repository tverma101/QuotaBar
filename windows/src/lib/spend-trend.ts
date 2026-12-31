import { timelineDayKey } from "@/lib/history-token-timeline"
import type { TotalSpendMetric } from "@/lib/total-spend"
import type { UsageDailyRow } from "@/lib/usage-daily"

export type SpendTrendDay = { date: Date; value: number }

/** One total per calendar day in the chosen metric, oldest first and ending today. */
export function dailySpendTrend(rows: UsageDailyRow[], metric: TotalSpendMetric, days: number, now: Date): SpendTrendDay[] {
  const totals = new Map<string, number>()
  for (const row of rows) {
    const value = (metric === "tokens" ? row.totalTokens : row.costUsd) ?? 0
    if (value > 0) totals.set(row.dayKey, (totals.get(row.dayKey) ?? 0) + value)
  }
  return Array.from({ length: days }, (_, index) => {
    const date = new Date(now.getFullYear(), now.getMonth(), now.getDate() - (days - 1 - index))
    return { date, value: totals.get(timelineDayKey(date)) ?? 0 }
  })
}
