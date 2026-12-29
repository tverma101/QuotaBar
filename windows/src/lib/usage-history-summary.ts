import { foldFamilies } from "@/lib/provider-family"
import { isUsageDayKey, type UsageDailyRow } from "@/lib/usage-daily"

/** Totals behind the Modern "Usage History" screen, built from the local daily usage rows. */
export type UsagePeriodTotal = {
  cost: number
  tokens: number
  /** Any included row recorded a cost; without one the cost total is unknown, not $0. */
  costKnown: boolean
  /** Some included usage has no recorded cost (or a saturated count), so cost is a lower bound. */
  costIncomplete: boolean
  /** Differing overlapping historical Antigravity observations: token lower bound, uncertain cost. */
  historyOverlap?: boolean
}

export type UsageHistoryProvider = UsagePeriodTotal & {
  instanceId: string
  displayName: string
  today: UsagePeriodTotal
  /** Each account's own totals when this card stands for several Claude or Codex accounts. */
  accounts: UsageHistoryProvider[]
}

export type UsageHistorySummary = {
  lifetime: UsagePeriodTotal & { sinceDayKey: string | null }
  today: UsagePeriodTotal
  days7: UsagePeriodTotal
  days30: UsagePeriodTotal
  /** Last 30 days, oldest first, with empty days filled in. */
  daily: { dayKey: string; tokens: number }[]
  providers: UsageHistoryProvider[]
}

function dayKey(date: Date): string {
  const y = date.getFullYear()
  const m = String(date.getMonth() + 1).padStart(2, "0")
  const d = String(date.getDate()).padStart(2, "0")
  return `${y}-${m}-${d}`
}

function daysBack(now: Date, days: number): string {
  return dayKey(new Date(now.getFullYear(), now.getMonth(), now.getDate() - days))
}

function add(total: UsagePeriodTotal, row: UsageDailyRow) {
  const knownCost = row.costUsd != null && Number.isFinite(row.costUsd) ? row.costUsd : null
  const tokens = row.totalTokens ?? 0
  total.cost += knownCost ?? 0
  total.tokens += tokens
  if (knownCost != null) total.costKnown = true
  if ((tokens > 0 && knownCost == null) || row.tokenCountSaturated === true) total.costIncomplete = true
  if (row.source === "antigravity_legacy_overlap") total.historyOverlap = true
}

const largestFirst = (a: UsageHistoryProvider, b: UsageHistoryProvider) =>
  b.cost - a.cost || b.tokens - a.tokens || a.displayName.localeCompare(b.displayName)

const empty = (): UsagePeriodTotal => ({ cost: 0, tokens: 0, costKnown: false, costIncomplete: false })

function merge(totals: UsagePeriodTotal[]): UsagePeriodTotal {
  return {
    cost: totals.reduce((sum, total) => sum + total.cost, 0),
    tokens: totals.reduce((sum, total) => sum + total.tokens, 0),
    costKnown: totals.some((total) => total.costKnown),
    costIncomplete: totals.some((total) => total.costIncomplete),
    ...(totals.some(total => total.historyOverlap) ? { historyOverlap: true } : {}),
  }
}

export function summarizeUsageHistory(rows: UsageDailyRow[], now: Date = new Date()): UsageHistorySummary {
  const todayKey = dayKey(now)
  const start7 = daysBack(now, 6)
  const start30 = daysBack(now, 29)
  const lifetime = { ...empty(), sinceDayKey: null as string | null }
  const today = empty()
  const days7 = empty()
  const days30 = empty()
  const tokensByDay = new Map<string, number>()
  const providers = new Map<string, UsageHistoryProvider>()

  for (const row of rows) {
    if (!isUsageDayKey(row.dayKey) || row.dayKey > todayKey) continue
    add(lifetime, row)
    if (!lifetime.sinceDayKey || row.dayKey < lifetime.sinceDayKey) lifetime.sinceDayKey = row.dayKey
    if (row.dayKey === todayKey) add(today, row)
    if (row.dayKey >= start7) add(days7, row)
    if (row.dayKey >= start30) {
      add(days30, row)
      tokensByDay.set(row.dayKey, (tokensByDay.get(row.dayKey) ?? 0) + (row.totalTokens ?? 0))
    }
    let provider = providers.get(row.instanceId)
    if (!provider) {
      provider = { instanceId: row.instanceId, displayName: row.displayName, ...empty(), today: empty(), accounts: [] }
      providers.set(row.instanceId, provider)
    }
    add(provider, row)
    if (row.dayKey === todayKey) add(provider.today, row)
  }

  const daily = Array.from({ length: 30 }, (_, i) => {
    const key = daysBack(now, 29 - i)
    return { dayKey: key, tokens: tokensByDay.get(key) ?? 0 }
  })

  return {
    lifetime,
    today,
    days7,
    days30,
    daily,
    providers: foldFamilies(
      Array.from(providers.values()).sort(largestFirst),
      (provider) => provider.instanceId,
      (family, name, accounts) => ({
        instanceId: family,
        displayName: name,
        ...merge(accounts),
        today: merge(accounts.map((account) => account.today)),
        accounts,
      }),
    ).sort(largestFirst),
  }
}

/** Above the safe integer boundary the native JSON bridge can round upward.
 * A marked lower bound is conservative at that boundary rather than claiming extra tokens. */
export function conservativeTokenDisplayValue(tokens: number, lowerBound: boolean): number {
  return lowerBound ? Math.floor(Math.min(tokens, Number.MAX_SAFE_INTEGER)) : tokens
}

/** "35M", "23.3M", "940K" — the macOS compact token style. */
export function formatCompactTokens(tokens: number, lowerBound = false): string {
  tokens = conservativeTokenDisplayValue(tokens, lowerBound)
  // A displayed lower bound must never round above the measured count. Truncate
  // in integer-token units (one tenth of the selected magnitude) before formatting.
  const trim = (unit: number) => (lowerBound ? Math.floor(tokens / (unit / 10)) / 10 : tokens / unit)
    .toFixed(1).replace(/\.0$/, "")
  if (tokens >= 1_000_000_000) return `${trim(1_000_000_000)}B`
  if (tokens >= 1_000_000) return `${trim(1_000_000)}M`
  if (tokens >= 1_000) return `${trim(1_000)}K`
  return String(lowerBound ? Math.floor(tokens) : Math.round(tokens))
}
