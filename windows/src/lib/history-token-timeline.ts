import { familyName, providerFamily } from "@/lib/provider-family"
import { rankSpendRows, type SpendRow } from "@/lib/spend-rows"
import type { TotalSpendMetric } from "@/lib/total-spend"
import { isUsageDayKey, type UsageDailyRow } from "@/lib/usage-daily"

export const TOKEN_TIMELINE_RANGES = ["30 Days", "90 Days", "All Time"] as const
export type TokenTimelineRange = (typeof TOKEN_TIMELINE_RANGES)[number]

export type TokenTimelineBucket = {
  date: Date
  end: Date
  /** Tokens per provider family in this bucket (only families with tokens > 0). */
  values: Map<string, number>
  /** Provider families whose count in this bucket is a saturated lower bound. */
  saturated: Set<string>
  /** Provider families with ambiguous overlapping retained Antigravity observations. */
  historyOverlap?: Set<string>
  /** Known cost per provider family in this bucket (only families with a recorded cost). */
  costValues: Map<string, number>
  /** Provider families whose known cost in this bucket is incomplete (a lower bound). */
  costIncomplete: Set<string>
  /** Summed known cost for this bucket, or null when no row in it recorded a cost. */
  costUsd: number | null
  /** True when some tokens in this bucket have no recorded cost (or a saturated count). */
  costIsLowerBound: boolean
}

export type TokenTimelineProvider = {
  id: string
  name: string
  /** Range total across every bucket. */
  tokens: number
  saturated: boolean
  historyOverlap?: boolean
  /** Range known cost across every bucket, or null when no row recorded a cost. */
  costUsd: number | null
  /** True when some tokens for this provider have no recorded cost (or a saturated count). */
  costIsLowerBound: boolean
}

export type TokenTimeline = {
  weekly: boolean
  buckets: TokenTimelineBucket[]
  /** Providers ranked by range token total, descending. */
  providers: TokenTimelineProvider[]
  totalTokens: number
  saturated: boolean
  historyOverlap?: boolean
  costUsd: number | null
  costIsLowerBound: boolean
  /** Earliest day key with recorded usage (tokens or a known cost), or null when there is none. */
  firstUsageDayKey: string | null
}

export type TokenTimelineSpanEntry = {
  id: string
  name: string
  tokens: number
  saturated: boolean
  historyOverlap?: boolean
  /** Known cost in the span, or null when no row for this provider recorded a cost. */
  costUsd: number | null
  /** True when this provider's known cost in the span is incomplete (a lower bound). */
  costIsLowerBound: boolean
  /** Share of the span total for the selected metric, 0..1. */
  percent: number
}

export type TokenTimelineSpan = {
  totalTokens: number
  saturated: boolean
  historyOverlap?: boolean
  costUsd: number | null
  costIsLowerBound: boolean
  /** Providers with tokens in the span, ranked by tokens descending. */
  entries: TokenTimelineSpanEntry[]
}

/**
 * Saturation ceilings retained daily counts can land on exactly: the i32 ceiling
 * Windows log scanners saturate at, and the largest safe i64 JSON numbers carry.
 * A count sitting exactly on a ceiling is a lower bound, not an exact total.
 */
export const SATURATED_TOKEN_COUNTS = [2_147_483_647, Number.MAX_SAFE_INTEGER] as const

export function isSaturatedTokenCount(tokens: number): boolean {
  // Exact i32 ceiling (scanners saturate there); at or past the largest safe
  // integer the i64 ceiling has been reached and JSON numbers round above it.
  return tokens === SATURATED_TOKEN_COUNTS[0] || tokens >= SATURATED_TOKEN_COUNTS[1]
}

export function timelineDayKey(date: Date): string {
  const month = String(date.getMonth() + 1).padStart(2, "0")
  const day = String(date.getDate()).padStart(2, "0")
  return `${date.getFullYear()}-${month}-${day}`
}

function fromKey(key: string): Date {
  const [year, month, day] = key.split("-").map(Number)
  return new Date(year, month - 1, day)
}

function offset(date: Date, days: number): Date {
  return new Date(date.getFullYear(), date.getMonth(), date.getDate() + days)
}

function dayNumber(date: Date): number {
  return Date.UTC(date.getFullYear(), date.getMonth(), date.getDate()) / 86_400_000
}

type DayProviderTotal = {
  tokens: number
  saturated: boolean
  historyOverlap?: boolean
  costUsd: number | null
  costIsLowerBound: boolean
}

export function buildTokenTimeline(rows: UsageDailyRow[], today: Date, range: TokenTimelineRange): TokenTimeline {
  const todayKey = timelineDayKey(today)
  const byDay = new Map<string, Map<string, DayProviderTotal>>()
  const names = new Map<string, string>()
  for (const row of rows) {
    if (row.dayKey > todayKey || !isUsageDayKey(row.dayKey)) continue
    const tokens =
      row.totalTokens != null && Number.isFinite(row.totalTokens) && row.totalTokens > 0 ? row.totalTokens : 0
    const knownCost = row.costUsd != null && Number.isFinite(row.costUsd) ? row.costUsd : null
    if (tokens <= 0 && knownCost == null) continue
    const family = providerFamily(row.instanceId)
    names.set(family, familyName(family) ?? row.displayName)
    const saturated = tokens > 0 && (row.tokenCountSaturated === true || isSaturatedTokenCount(tokens))
    const values = byDay.get(row.dayKey) ?? new Map<string, DayProviderTotal>()
    const prior = values.get(family)
    const nextTokens = (prior?.tokens ?? 0) + tokens
    values.set(family, {
      tokens: nextTokens,
      // A same-day sum that crosses a saturation ceiling is a lower bound too.
      saturated: (prior?.saturated ?? false) || saturated || isSaturatedTokenCount(nextTokens),
      ...(prior?.historyOverlap || row.source === "antigravity_legacy_overlap" ? {historyOverlap:true} : {}),
      costUsd: prior?.costUsd == null && knownCost == null ? null : (prior?.costUsd ?? 0) + (knownCost ?? 0),
      costIsLowerBound: (prior?.costIsLowerBound ?? false) || saturated || (tokens > 0 && knownCost == null),
    })
    byDay.set(row.dayKey, values)
  }
  const first = [...byDay.keys()].sort()[0]
  const start = range === "30 Days" ? offset(today, -29) : range === "90 Days" ? offset(today, -89) : first ? fromKey(first) : today
  const length = dayNumber(today) - dayNumber(start)
  // Daily buckets for the 30/90-day ranges; right-anchored weekly buckets for
  // All Time once the recorded span reaches 90 inclusive days. The 90 Days
  // range itself always stays daily.
  const weekly = range === "All Time" && length + 1 >= 90
  const group = weekly ? 7 : 1
  const buckets: TokenTimelineBucket[] = []
  for (let index = 0; index <= length;) {
    const count = index === 0 ? length % group + 1 : group
    const values = new Map<string, number>()
    const saturated = new Set<string>()
    const historyOverlap = new Set<string>()
    const costValues = new Map<string, number>()
    const costIncomplete = new Set<string>()
    let costUsd: number | null = null
    let costIsLowerBound = false
    for (let step = index; step < index + count; step += 1) {
      const day = byDay.get(timelineDayKey(offset(start, step)))
      for (const [id, total] of day ?? []) {
        if (total.tokens > 0) values.set(id, (values.get(id) ?? 0) + total.tokens)
        if (total.saturated) saturated.add(id)
        if (total.historyOverlap) historyOverlap.add(id)
        if (total.costUsd != null) {
          costUsd = (costUsd ?? 0) + total.costUsd
          costValues.set(id, (costValues.get(id) ?? 0) + total.costUsd)
        }
        if (total.costIsLowerBound) {
          costIsLowerBound = true
          costIncomplete.add(id)
        }
      }
    }
    // A bucket sum that crosses a saturation ceiling is a lower bound too.
    for (const [id, tokens] of values) {
      if (isSaturatedTokenCount(tokens)) saturated.add(id)
    }
    buckets.push({ date: offset(start, index), end: offset(start, index + count - 1), values, saturated, costValues, costIncomplete, costUsd, costIsLowerBound,
      ...(historyOverlap.size ? {historyOverlap} : {}) })
    index += count
  }

  const totals = new Map<string, number>()
  const costTotals = new Map<string, number>()
  const costKnownProviders = new Set<string>()
  const costIncompleteProviders = new Set<string>()
  const saturatedProviders = new Set<string>()
  const overlapProviders = new Set<string>()
  let totalTokens = 0
  let rangeCostUsd: number | null = null
  let rangeCostIsLowerBound = false
  for (const bucket of buckets) {
    for (const [id, tokens] of bucket.values) {
      totals.set(id, (totals.get(id) ?? 0) + tokens)
      totalTokens += tokens
    }
    for (const [id, cost] of bucket.costValues) {
      costTotals.set(id, (costTotals.get(id) ?? 0) + cost)
      costKnownProviders.add(id)
    }
    for (const id of bucket.costIncomplete) costIncompleteProviders.add(id)
    for (const id of bucket.saturated) saturatedProviders.add(id)
    for (const id of bucket.historyOverlap ?? []) overlapProviders.add(id)
    if (bucket.costUsd != null) rangeCostUsd = (rangeCostUsd ?? 0) + bucket.costUsd
    if (bucket.costIsLowerBound) rangeCostIsLowerBound = true
  }
  const providerIds = new Set([...totals.keys(), ...costKnownProviders])
  const providers = [...providerIds]
    .map((id) => {
      const tokens = totals.get(id) ?? 0
      return {
        id,
        name: names.get(id) ?? id,
        tokens,
        // A range sum that crosses a saturation ceiling is a lower bound too.
        saturated: saturatedProviders.has(id) || isSaturatedTokenCount(tokens),
        ...(overlapProviders.has(id) ? {historyOverlap:true} : {}),
        costUsd: costKnownProviders.has(id) ? (costTotals.get(id) ?? 0) : null,
        costIsLowerBound: costIncompleteProviders.has(id),
      }
    })
    .filter((provider) => provider.tokens > 0 || provider.costUsd != null)
    .sort((a, b) => b.tokens - a.tokens || a.name.localeCompare(b.name))

  return {
    weekly,
    buckets,
    providers,
    totalTokens,
    saturated: providers.some((provider) => provider.saturated) || isSaturatedTokenCount(totalTokens),
    ...(overlapProviders.size ? {historyOverlap:true} : {}),
    costUsd: rangeCostUsd,
    costIsLowerBound: rangeCostIsLowerBound,
    firstUsageDayKey: first ?? null,
  }
}

/**
 * The figures to show for one bucket, or for the whole range when
 * `bucketIndex` is null. Entries rank by the selected metric within the span
 * and only include providers with a positive amount for that metric.
 */
export function tokenTimelineSpan(
  timeline: TokenTimeline,
  bucketIndex: number | null,
  metric: TotalSpendMetric = "tokens",
): TokenTimelineSpan {
  const names = new Map(timeline.providers.map((provider) => [provider.id, provider.name]))
  const makeEntry = (
    id: string,
    tokens: number,
    saturated: boolean,
    costUsd: number | null,
    costIsLowerBound: boolean,
    totalTokens: number,
    totalCostUsd: number | null,
    historyOverlap?: boolean,
  ): TokenTimelineSpanEntry => ({
    id,
    name: names.get(id) ?? id,
    tokens,
    saturated,
    ...(historyOverlap ? {historyOverlap:true} : {}),
    costUsd,
    costIsLowerBound,
    percent:
      metric === "cost"
        ? costUsd != null && totalCostUsd != null && totalCostUsd > 0
          ? costUsd / totalCostUsd
          : 0
        : totalTokens > 0
          ? tokens / totalTokens
          : 0,
  })
  const byTokens = (a: TokenTimelineSpanEntry, b: TokenTimelineSpanEntry) =>
    b.tokens - a.tokens || a.name.localeCompare(b.name)
  const byCost = (a: TokenTimelineSpanEntry, b: TokenTimelineSpanEntry) =>
    (b.costUsd ?? 0) - (a.costUsd ?? 0) || a.name.localeCompare(b.name)

  if (bucketIndex == null) {
    const entries = timeline.providers
      .filter((provider) => (metric === "cost" ? (provider.costUsd ?? 0) > 0 : provider.tokens > 0))
      .map((provider) =>
        makeEntry(provider.id, provider.tokens, provider.saturated, provider.costUsd, provider.costIsLowerBound, timeline.totalTokens, timeline.costUsd, provider.historyOverlap),
      )
      .sort(metric === "cost" ? byCost : byTokens)
    return {
      totalTokens: timeline.totalTokens,
      saturated: timeline.saturated,
      ...(timeline.historyOverlap ? {historyOverlap:true} : {}),
      costUsd: timeline.costUsd,
      costIsLowerBound: timeline.costIsLowerBound,
      entries,
    }
  }
  const bucket = timeline.buckets[bucketIndex]
  if (!bucket) {
    return { totalTokens: 0, saturated: false, costUsd: null, costIsLowerBound: false, entries: [] }
  }
  let total = 0
  for (const tokens of bucket.values.values()) total += tokens
  const entries =
    metric === "cost"
      ? [...bucket.costValues]
          .filter(([, cost]) => cost > 0)
          .map(([id, cost]) =>
            makeEntry(id, bucket.values.get(id) ?? 0, bucket.saturated.has(id), cost, bucket.costIncomplete.has(id), total, bucket.costUsd, bucket.historyOverlap?.has(id)),
          )
          .sort(byCost)
      : [...bucket.values]
          .filter(([, tokens]) => tokens > 0)
          .map(([id, tokens]) =>
            makeEntry(
              id,
              tokens,
              bucket.saturated.has(id) || isSaturatedTokenCount(tokens),
              bucket.costValues.get(id) ?? null,
              bucket.costIncomplete.has(id),
              total,
              bucket.costUsd,
              bucket.historyOverlap?.has(id),
            ),
          )
          .sort(byTokens)
  return {
    totalTokens: total,
    // The token total includes every bucket provider, even entries omitted by cost ranking.
    saturated: bucket.saturated.size > 0 || isSaturatedTokenCount(total),
    ...(bucket.historyOverlap?.size ? {historyOverlap:true} : {}),
    costUsd: bucket.costUsd,
    costIsLowerBound: bucket.costIsLowerBound,
    entries,
  }
}

/** The span's providers with both amounts, ranked by the focus; either amount alone earns a line. */
export function tokenTimelineRows(
  timeline: TokenTimeline,
  bucketIndex: number | null,
  focus: TotalSpendMetric,
  colorOf: (id: string) => string,
): SpendRow[] {
  const entries = new Map(
    (["tokens", "cost"] as const)
      .flatMap((metric) => tokenTimelineSpan(timeline, bucketIndex, metric).entries)
      .map((entry) => [entry.id, entry]),
  )
  const rows = [...entries.values()].map((entry): SpendRow => ({
    id: entry.id,
    name: entry.name,
    color: colorOf(entry.id),
    tokens: entry.tokens > 0 ? { value: entry.tokens, lowerBound: entry.saturated || entry.historyOverlap === true } : null,
    cost: entry.costUsd != null ? { value: entry.costUsd, lowerBound: entry.costIsLowerBound && !entry.historyOverlap,
      ...(entry.historyOverlap ? {uncertain:true} : {}) } : null,
  }))
  return rankSpendRows(rows, focus)
}
