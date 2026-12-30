import { familyName, providerFamily } from "@/lib/provider-family"
import { rankSpendRows, type SpendRow } from "@/lib/spend-rows"
import type { TotalSpendMetric } from "@/lib/total-spend"
import { isEstimatedUsageCost, isSaturatedTokenCount, isUsageDayKey, type UsageDailyRow } from "@/lib/usage-daily"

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
  /** Families whose known cost includes estimates or unverified legacy exports. */
  estimatedCost: Set<string>
  /** Summed known cost for this bucket, or null when no row in it recorded a cost. */
  costUsd: number | null
  /** True when some tokens in this bucket have no recorded cost (or a saturated count). */
  costIsLowerBound: boolean
  hasEstimatedCost: boolean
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
  hasEstimatedCost: boolean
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
  hasEstimatedCost: boolean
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
  hasEstimatedCost: boolean
  /** Share of the span total for the selected metric, 0..1. */
  percent: number
}

export type TokenTimelineSpan = {
  totalTokens: number
  saturated: boolean
  historyOverlap?: boolean
  costUsd: number | null
  costIsLowerBound: boolean
  hasEstimatedCost: boolean
  /** Providers with tokens in the span, ranked by tokens descending. */
  entries: TokenTimelineSpanEntry[]
}

export { isSaturatedTokenCount, SATURATED_TOKEN_COUNTS } from "@/lib/usage-daily"

const TWO_DIGITS: readonly string[] = Array.from({ length: 100 }, (_, i) => String(i).padStart(2, "0"))
const DAYS_IN_MONTH = [0, 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]

function daysInMonth(year: number, month: number): number {
  if (month === 2 && ((year % 4 === 0 && year % 100 !== 0) || year % 400 === 0)) return 29
  return DAYS_IN_MONTH[month] ?? 0
}

function formatYmd(year: number, month: number, day: number): string {
  return `${year}-${TWO_DIGITS[month]!}-${TWO_DIGITS[day]!}`
}

export function timelineDayKey(date: Date): string {
  return formatYmd(date.getFullYear(), date.getMonth() + 1, date.getDate())
}

function fromKey(key: string): Date {
  const year = Number(key.slice(0, 4))
  const month = Number(key.slice(5, 7))
  const day = Number(key.slice(8, 10))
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
  hasEstimatedCost: boolean
}

export function indexTokenTimeline(rows: UsageDailyRow[], today: Date) {
  const todayKey = timelineDayKey(today)
  const byDay = new Map<string, Map<string, DayProviderTotal>>()
  const details = new Map<string, UsageDailyRow[]>()
  const names = new Map<string, string>()
  const instanceFamilies = new Map<string, string>()
  const invalid = new Set<string>()
  let first: string | undefined
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!
    const key = row.dayKey
    if (key > todayKey || invalid.has(key)) continue
    let values = byDay.get(key)
    if (!values && !isUsageDayKey(key)) {
      invalid.add(key)
      continue
    }
    const tokens =
      row.totalTokens != null && Number.isFinite(row.totalTokens) && row.totalTokens > 0 ? row.totalTokens : 0
    const knownCost = row.costUsd != null && Number.isFinite(row.costUsd) ? row.costUsd : null
    if (tokens <= 0 && knownCost == null) continue
    const saved = details.get(key)
    if (saved) saved.push(row)
    else details.set(key, [row])
    let family = instanceFamilies.get(row.instanceId)
    if (family === undefined) {
      family = providerFamily(row.instanceId)
      instanceFamilies.set(row.instanceId, family)
      names.set(family, familyName(family) ?? row.displayName)
    } else if (!names.has(family)) {
      names.set(family, familyName(family) ?? row.displayName)
    }
    const saturated = tokens > 0 && (row.tokenCountSaturated === true || isSaturatedTokenCount(tokens))
    if (!values) {
      values = new Map<string, DayProviderTotal>()
      byDay.set(key, values)
      if (!first || key < first) first = key
    }
    const prior = values.get(family)
    const estimated = isEstimatedUsageCost(row)
    if (prior) {
      prior.tokens += tokens
      if (saturated || isSaturatedTokenCount(prior.tokens)) prior.saturated = true
      if (row.source === "antigravity_legacy_overlap") prior.historyOverlap = true
      if (knownCost != null && estimated) prior.hasEstimatedCost = true
      if (knownCost != null) prior.costUsd = (prior.costUsd ?? 0) + knownCost
      if ((saturated && estimated) || row.costIncomplete === true || (tokens > 0 && knownCost == null)) {
        prior.costIsLowerBound = true
      }
    } else {
      values.set(family, {
        tokens,
        saturated,
        ...(row.source === "antigravity_legacy_overlap" ? { historyOverlap: true } : {}),
        costUsd: knownCost,
        hasEstimatedCost: knownCost != null && estimated,
        costIsLowerBound: (saturated && estimated) || row.costIncomplete === true || (tokens > 0 && knownCost == null),
      })
    }
  }
  return { byDay, details, names, first, today, ranges: new Map<TokenTimelineRange, TokenTimeline>() }
}

/** Read only the local calendar days in a pin or a short range. The same
 * validated rows feed the hero, provider cards, and model totals. */
export function selectedUsageRows(
  index: ReturnType<typeof indexTokenTimeline>, range: TokenTimelineRange, pin: TokenTimelineBucket | null,
): UsageDailyRow[] {
  if (!pin && range === "All Time") {
    const selected: UsageDailyRow[] = []
    for (const dayRows of index.details.values()) {
      for (let i = 0; i < dayRows.length; i += 1) selected.push(dayRows[i]!)
    }
    return selected
  }
  const end = pin?.end ?? index.today
  const start = pin?.date ?? offset(end, range === "30 Days" ? -29 : -89)
  const count = dayNumber(end) - dayNumber(start) + 1
  const selected: UsageDailyRow[] = []
  let year = start.getFullYear()
  let month = start.getMonth() + 1
  let day = start.getDate()
  let monthDays = daysInMonth(year, month)
  for (let step = 0; step < count; step += 1) {
    const rows = index.details.get(formatYmd(year, month, day))
    if (rows) {
      for (let i = 0; i < rows.length; i += 1) selected.push(rows[i]!)
    }
    day += 1
    if (day > monthDays) {
      day = 1
      month += 1
      if (month > 12) {
        month = 1
        year += 1
      }
      monthDays = daysInMonth(year, month)
    }
  }
  return selected
}

export function buildTokenTimeline(rows: UsageDailyRow[], today: Date, range: TokenTimelineRange): TokenTimeline {
  return tokenTimelineFromIndex(indexTokenTimeline(rows, today), range)
}

export function tokenTimelineFromIndex(index: ReturnType<typeof indexTokenTimeline>, range: TokenTimelineRange): TokenTimeline {
  const cached = index.ranges.get(range)
  if (cached) return cached
  const timeline = buildIndexedTimeline(index, range)
  index.ranges.set(range, timeline)
  return timeline
}

function buildIndexedTimeline(index: ReturnType<typeof indexTokenTimeline>, range: TokenTimelineRange): TokenTimeline {
  const { byDay, names, first, today } = index
  const start = range === "30 Days" ? offset(today, -29) : range === "90 Days" ? offset(today, -89) : first ? fromKey(first) : today
  const length = dayNumber(today) - dayNumber(start)
  // Daily buckets for the 30/90-day ranges; right-anchored weekly buckets for
  // All Time once the recorded span reaches 90 inclusive days. The 90 Days
  // range itself always stays daily.
  const weekly = range === "All Time" && length + 1 >= 90
  const group = weekly ? 7 : 1
  const buckets: TokenTimelineBucket[] = []
  let year = start.getFullYear()
  let month = start.getMonth() + 1
  let day = start.getDate()
  let monthDays = daysInMonth(year, month)
  for (let cursor = 0; cursor <= length;) {
    const count = cursor === 0 ? length % group + 1 : group
    const bucketDate = new Date(year, month - 1, day)
    let endYear = year
    let endMonth = month
    let endDay = day
    const values = new Map<string, number>()
    const saturated = new Set<string>()
    const historyOverlap = new Set<string>()
    const costValues = new Map<string, number>()
    const costIncomplete = new Set<string>()
    const estimatedCost = new Set<string>()
    let costUsd: number | null = null
    let costIsLowerBound = false
    for (let step = 0; step < count; step += 1) {
      endYear = year
      endMonth = month
      endDay = day
      const dayTotals = byDay.get(formatYmd(year, month, day))
      if (dayTotals) {
        for (const [id, total] of dayTotals) {
          if (total.tokens > 0) values.set(id, (values.get(id) ?? 0) + total.tokens)
          if (total.saturated) saturated.add(id)
          if (total.historyOverlap) historyOverlap.add(id)
          if (total.hasEstimatedCost) estimatedCost.add(id)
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
      day += 1
      if (day > monthDays) {
        day = 1
        month += 1
        if (month > 12) {
          month = 1
          year += 1
        }
        monthDays = daysInMonth(year, month)
      }
    }
    // A bucket sum that crosses a saturation ceiling is a lower bound too.
    for (const [id, tokens] of values) {
      if (isSaturatedTokenCount(tokens)) saturated.add(id)
    }
    buckets.push({
      date: bucketDate,
      end: count === 1 ? bucketDate : new Date(endYear, endMonth - 1, endDay),
      values,
      saturated,
      costValues,
      costIncomplete,
      estimatedCost,
      costUsd,
      costIsLowerBound,
      ...(historyOverlap.size ? { historyOverlap } : {}),
      hasEstimatedCost: estimatedCost.size > 0,
    })
    cursor += count
  }

  const totals = new Map<string, number>()
  const costTotals = new Map<string, number>()
  const costKnownProviders = new Set<string>()
  const costIncompleteProviders = new Set<string>()
  const estimatedCostProviders = new Set<string>()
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
    for (const id of bucket.estimatedCost) estimatedCostProviders.add(id)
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
        hasEstimatedCost: estimatedCostProviders.has(id),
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
    hasEstimatedCost: estimatedCostProviders.size > 0,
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
    hasEstimatedCost: boolean,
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
    hasEstimatedCost,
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
        makeEntry(provider.id, provider.tokens, provider.saturated, provider.costUsd, provider.costIsLowerBound, provider.hasEstimatedCost, timeline.totalTokens, timeline.costUsd, provider.historyOverlap),
      )
      .sort(metric === "cost" ? byCost : byTokens)
    return {
      totalTokens: timeline.totalTokens,
      saturated: timeline.saturated,
      ...(timeline.historyOverlap ? {historyOverlap:true} : {}),
      costUsd: timeline.costUsd,
      costIsLowerBound: timeline.costIsLowerBound,
      hasEstimatedCost: timeline.hasEstimatedCost,
      entries,
    }
  }
  const bucket = timeline.buckets[bucketIndex]
  if (!bucket) {
    return { totalTokens: 0, saturated: false, costUsd: null, costIsLowerBound: false, hasEstimatedCost: false, entries: [] }
  }
  let total = 0
  for (const tokens of bucket.values.values()) total += tokens
  const entries =
    metric === "cost"
      ? [...bucket.costValues]
          .filter(([, cost]) => cost > 0)
          .map(([id, cost]) =>
            makeEntry(id, bucket.values.get(id) ?? 0, bucket.saturated.has(id), cost, bucket.costIncomplete.has(id), bucket.estimatedCost.has(id), total, bucket.costUsd, bucket.historyOverlap?.has(id)),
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
              bucket.estimatedCost.has(id),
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
    hasEstimatedCost: bucket.hasEstimatedCost,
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
      estimated: entry.hasEstimatedCost, ...(entry.historyOverlap ? {uncertain:true} : {}) } : null,
  }))
  return rankSpendRows(rows, focus)
}
