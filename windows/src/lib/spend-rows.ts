import { formatCompactMoney, formatShortMoney } from "@/lib/locale-format"
import type { TotalSpendMetric } from "@/lib/total-spend"
import { formatCompactTokens } from "@/lib/usage-history-summary"

/** One amount on a spend card. Null means the source has nothing for it, which is never zero. */
export type SpendAmount = { value: number; lowerBound?: boolean; uncertain?: boolean; estimated?: boolean } | null

/** One provider's line: both amounts, plus its accounts when it stands for several. */
export type SpendRow = {
  id: string
  name: string
  color: string
  tokens: SpendAmount
  cost: SpendAmount
  accounts?: SpendRow[]
}

export function formatSpendAmount(amount: SpendAmount, metric: TotalSpendMetric, short = false): string {
  if (!amount) return "—"
  const value = metric === "cost" ? (short ? formatShortMoney : formatCompactMoney)(amount.value) : formatCompactTokens(amount.value, amount.lowerBound === true)
  if (amount.uncertain) return `~${value}`
  return `${amount.lowerBound ? "≥" : ""}${metric === "cost" && amount.estimated ? "≈" : ""}${value}`
}

/** Largest first by the metric in focus, then the providers that only have the other amount. */
export function rankSpendRows(rows: SpendRow[], focus: TotalSpendMetric): SpendRow[] {
  const other = focus === "cost" ? "tokens" : "cost"
  const value = (row: SpendRow, metric: TotalSpendMetric) => row[metric]?.value ?? -1
  return [...rows].sort(
    (a, b) => value(b, focus) - value(a, focus) || value(b, other) - value(a, other) || a.name.localeCompare(b.name),
  )
}
