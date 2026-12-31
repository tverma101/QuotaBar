import { timelineDayKey } from "@/lib/history-token-timeline"
import { retainedSpendDays, type SpendPeriod } from "@/lib/spend-periods"
import type { TotalSpendMetric } from "@/lib/total-spend"
import type { UsageDailyRow } from "@/lib/usage-daily"

export type SpendTrendDay = { date: Date; value: number }
/** One bar: a day, or the first of a few neighbouring days in a long period. */
export type SpendTrendBar = SpendTrendDay & { /** Last day covered. */ end: Date; /** Part of the card's total. */ counted: boolean }

const MONTH = 30

/**
 * The bars for the period the card shows. Several days draw exactly those days, grouped past 30 so a bar
 * never gets too thin to see. A single day would be one lone bar, so it keeps the month around it.
 */
export function spendTrendBars(rows: UsageDailyRow[], metric: TotalSpendMetric, period: SpendPeriod, now: Date): SpendTrendBar[] {
  if (period === "Today" || period === "Yesterday") {
    const counted = MONTH - (period === "Yesterday" ? 2 : 1)
    return dailySpendTrend(rows, metric, MONTH, now).map((day, index) => ({ ...day, end: day.date, counted: index === counted }))
  }
  const days = dailySpendTrend(rows, metric, retainedSpendDays(period), now)
  const size = Math.ceil(days.length / MONTH)
  const bars: SpendTrendBar[] = []
  // From today backwards, so the newest bar always spans a full group.
  for (let end = days.length; end > 0; end -= size) {
    const group = days.slice(Math.max(0, end - size), end)
    bars.unshift({ date: group[0]!.date, end: group[group.length - 1]!.date, value: group.reduce((sum, day) => sum + day.value, 0), counted: true })
  }
  return bars
}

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
