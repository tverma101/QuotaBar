import { timelineDayKey } from "@/lib/history-token-timeline"
import { modelLabels } from "@/lib/model-labels"
import { foldFamilies, providerFamily } from "@/lib/provider-family"
import { isEstimatedUsageCost, isSaturatedTokenCount, isUsageDayKey, type UsageDailyRow } from "@/lib/usage-daily"

/** Totals behind the Modern "Usage History" screen, built from the local daily usage rows. */
export type UsagePeriodTotal = {
  cost: number
  tokens: number
  /** Any included row recorded a cost; without one the cost total is unknown, not $0. */
  costKnown: boolean
  hasEstimatedCost: boolean
  /** Some included usage has no recorded cost (or a saturated count), so cost is a lower bound. */
  costIncomplete: boolean
  /** Differing overlapping historical Antigravity observations: token lower bound, uncertain cost. */
  historyOverlap?: boolean
  /** A retained count is saturated, or the aggregate reached the JSON precision ceiling. */
  tokensLowerBound?: true
}

export type UsageModelTotal = UsagePeriodTotal & {
  id: string
  label: string
  /** Optional catalog-resolved name, preserved across account folding. */
  displayName?: string
}

export type ModelFilter = { family: string; id: string }

/** Filter actual attributed rows, leaving out older days with no model data.
 * Never estimate a model's fraction of a provider bill. */
export function rowsForModel(rows: UsageDailyRow[], filter: ModelFilter): UsageDailyRow[] {
  const selected: UsageDailyRow[] = []
  for (const row of rows) {
    if (providerFamily(row.instanceId) !== filter.family) continue
    const model = row.models?.find(m => m.name === filter.id)
    if (!model) continue
    selected.push({
      ...row, totalTokens: model.totalTokens, costUsd: model.costUsd, models: [model],
      inputTokens: null, outputTokens: null, costIncomplete: model.costIncomplete,
      tokenCountSaturated: isSaturatedTokenCount(model.totalTokens),
    })
  }
  return selected
}

export type UsageHistoryProvider = UsagePeriodTotal & {
  instanceId: string
  displayName: string
  today: UsagePeriodTotal
  /** Each account's own totals when this card stands for several Claude or Codex accounts. */
  accounts: UsageHistoryProvider[]
  models: UsageModelTotal[]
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
  return timelineDayKey(date)
}

function daysBack(now: Date, days: number): string {
  return timelineDayKey(new Date(now.getFullYear(), now.getMonth(), now.getDate() - days))
}

function add(total: UsagePeriodTotal, row: Pick<UsageDailyRow, "costUsd" | "totalTokens" | "costIncomplete" | "tokenCountSaturated" | "isPartial" | "source">) {
  const knownCost = row.costUsd != null && Number.isFinite(row.costUsd) ? row.costUsd : null
  const tokens = row.totalTokens != null && Number.isFinite(row.totalTokens) && row.totalTokens > 0 ? row.totalTokens : 0
  total.cost += knownCost ?? 0
  total.tokens += tokens
  const estimated = isEstimatedUsageCost(row)
  if (knownCost != null) {
    total.costKnown = true
    total.hasEstimatedCost ||= estimated
  }
  // A native row at i32::MAX may be saturated; an ordinary sum of separate rows
  // equaling that value is not evidence of scanner saturation. At the JSON
  // precision ceiling the aggregate is no longer reliably exact either.
  if (row.isPartial === true || row.tokenCountSaturated === true || isSaturatedTokenCount(tokens) || total.tokens >= Number.MAX_SAFE_INTEGER) {
    total.tokensLowerBound = true
  }
  if ((tokens > 0 && knownCost == null) || row.costIncomplete || (total.tokensLowerBound && estimated)) total.costIncomplete = true
  if (row.source === "antigravity_legacy_overlap") total.historyOverlap = true
}

const largestFirst = (a: UsageHistoryProvider, b: UsageHistoryProvider) =>
  b.cost - a.cost || b.tokens - a.tokens || a.displayName.localeCompare(b.displayName)

const empty = (): UsagePeriodTotal => ({ cost: 0, tokens: 0, costKnown: false, hasEstimatedCost: false, costIncomplete: false })

function merge(totals: UsagePeriodTotal[]): UsagePeriodTotal {
  const tokens = totals.reduce((sum, total) => sum + total.tokens, 0)
  const tokensLowerBound = totals.some((total) => total.tokensLowerBound) || tokens >= Number.MAX_SAFE_INTEGER
  return {
    cost: totals.reduce((sum, total) => sum + total.cost, 0),
    tokens,
    costKnown: totals.some((total) => total.costKnown),
    hasEstimatedCost: totals.some((total) => total.hasEstimatedCost),
    costIncomplete: totals.some((total) => total.costIncomplete || (tokensLowerBound && total.hasEstimatedCost)),
    ...(tokensLowerBound ? { tokensLowerBound: true } : {}),
    ...(totals.some(total => total.historyOverlap) ? { historyOverlap: true } : {}),
  }
}

function rankedModels(
  totals: Map<string, UsagePeriodTotal>,
  preferred?: Readonly<Record<string, string>>,
): UsageModelTotal[] {
  const labels = modelLabels(totals.keys(), preferred)
  return Array.from(totals, ([id, total]) => ({
    id,
    label: labels.get(id)!,
    displayName: preferred?.[id],
    ...total,
  })).sort((a, b) => b.tokens - a.tokens || b.cost - a.cost || a.id.localeCompare(b.id))
}

function combinedModels(accounts: UsageHistoryProvider[]) {
  const groups = new Map<string, UsageModelTotal[]>()
  const preferred: Record<string, string> = Object.create(null)
  for (const account of accounts) {
    for (const model of account.models) {
      const existing = groups.get(model.id)
      if (existing) existing.push(model)
      else groups.set(model.id, [model])
      if (model.displayName && !preferred[model.id]) preferred[model.id] = model.displayName
    }
  }
  return rankedModels(new Map(Array.from(groups, ([id, entries]) => [id, merge(entries)])), preferred)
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
  const models = new Map<string, Map<string, UsagePeriodTotal>>()
  const preferredByInstance = new Map<string, Record<string, string>>()

  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!
    const key = row.dayKey
    if (key > todayKey || !isUsageDayKey(key)) continue
    add(lifetime, row)
    if (!lifetime.sinceDayKey || key < lifetime.sinceDayKey) lifetime.sinceDayKey = key
    if (key === todayKey) add(today, row)
    if (key >= start7) add(days7, row)
    if (key >= start30) {
      add(days30, row)
      tokensByDay.set(key, (tokensByDay.get(key) ?? 0) + (row.totalTokens ?? 0))
    }
    let provider = providers.get(row.instanceId)
    if (!provider) {
      provider = { instanceId: row.instanceId, displayName: row.displayName, ...empty(), today: empty(), accounts: [], models: [] }
      providers.set(row.instanceId, provider)
    }
    if (row.models?.length) {
      let breakdown = models.get(row.instanceId)
      if (!breakdown) {
        breakdown = new Map()
        models.set(row.instanceId, breakdown)
      }
      for (let m = 0; m < row.models.length; m += 1) {
        const model = row.models[m]!
        let total = breakdown.get(model.name)
        if (!total) {
          total = empty()
          breakdown.set(model.name, total)
        }
        add(total, { ...model, source: row.source })
        if (model.displayName) {
          let preferred = preferredByInstance.get(row.instanceId)
          if (!preferred) {
            preferred = Object.create(null) as Record<string, string>
            preferredByInstance.set(row.instanceId, preferred)
          }
          preferred[model.name] = model.displayName
        }
      }
    }
    add(provider, row)
    if (key === todayKey) add(provider.today, row)
  }

  for (const [id, breakdown] of models) {
    providers.get(id)!.models = rankedModels(breakdown, preferredByInstance.get(id))
  }
  const daily: { dayKey: string; tokens: number }[] = new Array(30)
  const cursor = new Date(now.getFullYear(), now.getMonth(), now.getDate() - 29)
  for (let i = 0; i < 30; i += 1) {
    const key = timelineDayKey(cursor)
    daily[i] = { dayKey: key, tokens: tokensByDay.get(key) ?? 0 }
    cursor.setDate(cursor.getDate() + 1)
  }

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
        models: combinedModels(accounts),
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
  if (tokens >= 1_000_000_000_000) return `${trim(1_000_000_000_000)}T`
  if (tokens >= 1_000_000_000) return `${trim(1_000_000_000)}B`
  if (tokens >= 1_000_000) return `${trim(1_000_000)}M`
  if (tokens >= 1_000) return `${trim(1_000)}K`
  return String(lowerBound ? Math.floor(tokens) : Math.round(tokens))
}
