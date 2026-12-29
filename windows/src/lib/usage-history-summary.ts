import { modelLabels } from "@/lib/model-labels"
import { foldFamilies, providerFamily } from "@/lib/provider-family"
import { isSaturatedTokenCount, type UsageDailyRow } from "@/lib/usage-daily"

/** Totals behind the Modern "Usage History" screen, built from the local daily usage rows. */
export type UsagePeriodTotal = {
  cost: number
  tokens: number
  /** Any included row recorded a cost; without one the cost total is unknown, not $0. */
  costKnown: boolean
  /** Some included usage has no recorded cost (or a saturated count), so cost is a lower bound. */
  costIncomplete: boolean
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
  const y = date.getFullYear()
  const m = String(date.getMonth() + 1).padStart(2, "0")
  const d = String(date.getDate()).padStart(2, "0")
  return `${y}-${m}-${d}`
}

function daysBack(now: Date, days: number): string {
  return dayKey(new Date(now.getFullYear(), now.getMonth(), now.getDate() - days))
}

function add(total: UsagePeriodTotal, row: Pick<UsageDailyRow, "costUsd" | "totalTokens" | "costIncomplete" | "tokenCountSaturated">) {
  const knownCost = row.costUsd != null && Number.isFinite(row.costUsd) ? row.costUsd : null
  const tokens = row.totalTokens != null && Number.isFinite(row.totalTokens) && row.totalTokens > 0 ? row.totalTokens : 0
  total.cost += knownCost ?? 0
  total.tokens += tokens
  if (knownCost != null) total.costKnown = true
  if (row.tokenCountSaturated || isSaturatedTokenCount(tokens) || isSaturatedTokenCount(total.tokens)) total.tokensLowerBound = true
  if ((tokens > 0 && knownCost == null) || row.costIncomplete || total.tokensLowerBound) total.costIncomplete = true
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
    tokensLowerBound: totals.some(total => total.tokensLowerBound) || undefined,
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

  for (const row of rows) {
    if (!/^\d{4}-\d{2}-\d{2}$/.test(row.dayKey) || row.dayKey > todayKey) continue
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
      provider = { instanceId: row.instanceId, displayName: row.displayName, ...empty(), today: empty(), accounts: [], models: [] }
      providers.set(row.instanceId, provider)
    }
    if (row.models?.length) {
      let breakdown = models.get(row.instanceId)
      if (!breakdown) {
        breakdown = new Map()
        models.set(row.instanceId, breakdown)
      }
      for (const model of row.models) {
        const total = breakdown.get(model.name) ?? empty()
        add(total, model)
        breakdown.set(model.name, total)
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
    if (row.dayKey === todayKey) add(provider.today, row)
  }

  for (const [id, breakdown] of models) {
    providers.get(id)!.models = rankedModels(breakdown, preferredByInstance.get(id))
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
        models: combinedModels(accounts),
      }),
    ).sort(largestFirst),
  }
}

/** "35M", "23.3M", "940K" — the macOS compact token style. */
export function formatCompactTokens(tokens: number): string {
  const trim = (value: number) => value.toFixed(1).replace(/\.0$/, "")
  if (tokens >= 1_000_000_000_000) return `${trim(tokens / 1_000_000_000_000)}T`
  if (tokens >= 1_000_000_000) return `${trim(tokens / 1_000_000_000)}B`
  if (tokens >= 1_000_000) return `${trim(tokens / 1_000_000)}M`
  if (tokens >= 1_000) return `${trim(tokens / 1_000)}K`
  return String(Math.round(tokens))
}
