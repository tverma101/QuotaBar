import { foldFamilies, providerFamily } from "@/lib/provider-family"
import { rankSpendRows, type SpendAmount, type SpendRow } from "@/lib/spend-rows"
import type { MetricLine, ModelSpendBreakdown, PluginOutput } from "@/lib/plugin-types"
import type { UsageDailyRow } from "@/lib/usage-daily"
import { retainedSpendDays, type SpendPeriod } from "@/lib/spend-periods"

export const TOTAL_SPEND_PERIODS = ["Today", "Yesterday", "Last 30 Days"] as const
export type TotalSpendPeriod = SpendPeriod | "Last 30 Days"
export const RETAINED_SPEND_PERIODS: readonly TotalSpendPeriod[] = ["Today", "Yesterday", "7 Days", "Last 30 Days"]

/** The two amounts a spend card shows together; the one in focus ranks the providers. */
export type TotalSpendMetric = "cost" | "tokens"

/** Persist key for Cost — matches upstream AppStorage raw value `apiSpend`. */
export type TotalSpendMetricStored = "apiSpend" | "tokens"

export function totalSpendPeriodLabel(period: TotalSpendPeriod): string {
  return period === "Last 30 Days" ? "30 Days" : period
}

export const TOTAL_SPEND_METRIC_TITLE: Record<TotalSpendMetric, string> = {
  cost: "API Cost",
  tokens: "Tokens",
}

/** A stored choice this build no longer offers (the retired Cost/MTok) reads as cost. */
export function metricFromStored(raw: string | null | undefined): TotalSpendMetric {
  return raw === "tokens" ? "tokens" : "cost"
}

export function metricToStored(metric: TotalSpendMetric): TotalSpendMetricStored {
  return metric === "cost" ? "apiSpend" : metric
}

export function otherMetric(metric: TotalSpendMetric): TotalSpendMetric {
  return metric === "cost" ? "tokens" : "cost"
}

export type TotalSpendProvider = {
  id: string
  displayName: string
  brandColor?: string
}

export type TotalSpendSlice = {
  provider: TotalSpendProvider
  amountUSD: number
  tokenCount: number
  estimated: boolean
  costKnown?: boolean
  costIncomplete?: boolean
  tokensLowerBound?: boolean
}

export type TotalSpend = {
  period: TotalSpendPeriod
  slices: TotalSpendSlice[]
}

const SPEND_LABELS = new Set<string>(TOTAL_SPEND_PERIODS)

/** Dollar amount from a `$12.34` / `$12.34 · 1.2M tokens` style value. */
export function parseDollarsFromValue(value: string): number {
  const match = String(value ?? "").match(/\$([0-9]+(?:\.[0-9]+)?)/)
  if (!match) return 0
  const n = Number(match[1])
  return Number.isFinite(n) && n > 0 ? n : 0
}

/** Token count from `1.2M tokens` / `12,345 tokens` style value when breakdown is absent. */
export function parseTokensFromValue(value: string): number {
  const text = String(value ?? "")
  const mTok = text.match(/([0-9]+(?:\.[0-9]+)?)\s*M\s*tokens/i)
  if (mTok) {
    const n = Number(mTok[1])
    return Number.isFinite(n) && n > 0 ? n * 1_000_000 : 0
  }
  const kTok = text.match(/([0-9]+(?:\.[0-9]+)?)\s*K\s*tokens/i)
  if (kTok) {
    const n = Number(kTok[1])
    return Number.isFinite(n) && n > 0 ? n * 1_000 : 0
  }
  const raw = text.match(/([0-9][0-9,]*(?:\.[0-9]+)?)\s*tokens/i)
  if (raw) {
    const n = Number(raw[1].replace(/,/g, ""))
    return Number.isFinite(n) && n > 0 ? n : 0
  }
  return 0
}

function sumBreakdownCost(breakdown: ModelSpendBreakdown[] | undefined): number {
  if (!breakdown?.length) return 0
  let sum = 0
  for (const row of breakdown) {
    if (row.costUsd != null && Number.isFinite(row.costUsd) && row.costUsd > 0) {
      sum += row.costUsd
    }
  }
  return sum
}

function sumBreakdownTokens(breakdown: ModelSpendBreakdown[] | undefined): number {
  if (!breakdown?.length) return 0
  let sum = 0
  for (const row of breakdown) {
    if (Number.isFinite(row.tokens) && row.tokens > 0) sum += row.tokens
  }
  return sum
}

function isEstimatedLine(line: Extract<MetricLine, { type: "text" }>): boolean {
  const hay = `${line.subtitle ?? ""} ${line.value ?? ""}`
  if (/estimated/i.test(hay)) return true
  // Log-derived spend tiles carry modelBreakdown without a billing CSV path — treat as estimated
  // when the value/subtitle does not already say so but breakdown is the only source of dollars.
  return false
}

function findSpendLine(
  lines: MetricLine[] | undefined,
  period: TotalSpendPeriod,
): Extract<MetricLine, { type: "text" }> | null {
  const label = period === "30 Days" ? "Last 30 Days" : period
  if (!lines || !SPEND_LABELS.has(label)) return null
  for (const line of lines) {
    if (line.type === "text" && line.label === label) return line
  }
  return null
}

function localDayKey(now: Date, daysBack: number): string {
  const date = new Date(now.getFullYear(), now.getMonth(), now.getDate() - daysBack)
  return [date.getFullYear(), String(date.getMonth() + 1).padStart(2, "0"), String(date.getDate()).padStart(2, "0")].join("-")
}

function retainedSpendSlices(
  period: TotalSpendPeriod, rows: UsageDailyRow[], now: Date,
): Map<string, TotalSpendSlice> {
  const first = localDayKey(now, retainedSpendDays(period) - 1)
  const last = localDayKey(now, period === "Yesterday" ? 1 : 0)
  const slices = new Map<string, TotalSpendSlice>()
  for (const row of rows) {
    if (row.dayKey < first || row.dayKey > last) continue
    const costKnown = row.costUsd != null && Number.isFinite(row.costUsd)
    const tokens = row.totalTokens != null && Number.isFinite(row.totalTokens) ? Math.max(0, row.totalTokens) : 0
    if (!costKnown && tokens === 0) continue
    const slice = slices.get(row.instanceId) ?? {
      provider: { id: row.instanceId, displayName: row.displayName },
      amountUSD: 0, tokenCount: 0, estimated: false, costKnown: false,
    }
    if (costKnown) {
      slice.amountUSD += Math.max(0, row.costUsd ?? 0)
      slice.costKnown = true
      slice.estimated ||= row.source !== "cursor_billing"
    }
    slice.tokenCount += tokens
    slice.tokensLowerBound ||= row.tokenCountSaturated === true
    slice.costIncomplete ||= (!costKnown && tokens > 0) || row.tokenCountSaturated === true
    slices.set(row.instanceId, slice)
  }
  return slices
}

/**
 * Providers that emit at least one Today / Yesterday / Last 30 Days spend tile with dollars or tokens.
 * Capability-based: a provider stays spend-capable even when those rows are hidden in Customize.
 */
export function spendCapableProviders(
  providers: TotalSpendProvider[],
  outputs: Map<string, PluginOutput | null | undefined> | Record<string, PluginOutput | null | undefined>,
): TotalSpendProvider[] {
  const get = (id: string) =>
    outputs instanceof Map ? outputs.get(id) : outputs[id]
  return providers.filter((provider) => {
    const output = get(provider.id)
    if (!output?.lines) return false
    for (const line of output.lines) {
      if (line.type !== "text" || !SPEND_LABELS.has(line.label)) continue
      const dollars =
        sumBreakdownCost(line.modelBreakdown) || parseDollarsFromValue(line.value)
      const tokens =
        sumBreakdownTokens(line.modelBreakdown) || parseTokensFromValue(line.value)
      if (dollars > 0 || tokens > 0) return true
      // Zero-token placeholder lines still mark the provider as spend-capable.
      if (line.modelBreakdown != null || /\$|token/i.test(line.value)) return true
    }
    return false
  })
}

export function extractSliceFromLine(
  provider: TotalSpendProvider,
  line: Extract<MetricLine, { type: "text" }>,
): TotalSpendSlice | null {
  const fromBreakdownCost = sumBreakdownCost(line.modelBreakdown)
  const fromBreakdownTokens = sumBreakdownTokens(line.modelBreakdown)
  const amountUSD = Math.max(0, fromBreakdownCost || parseDollarsFromValue(line.value))
  const tokenCount = Math.max(0, fromBreakdownTokens || parseTokensFromValue(line.value))
  if (amountUSD <= 0 && tokenCount <= 0) return null

  const estimated =
    isEstimatedLine(line) ||
    (fromBreakdownCost <= 0 && amountUSD > 0 && /estimated/i.test(`${line.subtitle ?? ""} ${line.value}`)) ||
    // Prefer estimate when dollars came only from log-style breakdown without an explicit non-estimate note
    (Boolean(line.modelBreakdown?.length) &&
      fromBreakdownCost > 0 &&
      /estimated/i.test(`${line.subtitle ?? ""}`))

  return {
    provider,
    amountUSD,
    tokenCount,
    estimated: Boolean(estimated || /estimated/i.test(`${line.subtitle ?? ""} ${line.value ?? ""}`)),
  }
}

export function aggregateTotalSpend(args: {
  period: TotalSpendPeriod
  providers: TotalSpendProvider[]
  outputs: Map<string, PluginOutput | null | undefined> | Record<string, PluginOutput | null | undefined>
  dailyRows?: UsageDailyRow[]
  now?: Date
}): TotalSpend {
  const get = (id: string) =>
    args.outputs instanceof Map ? args.outputs.get(id) : args.outputs[id]
  const slices: TotalSpendSlice[] = []
  const retained = retainedSpendSlices(args.period, args.dailyRows ?? [], args.now ?? new Date())
  for (const provider of args.providers) {
    const line = findSpendLine(get(provider.id)?.lines, args.period)
    const saved = retained.get(provider.id)
    retained.delete(provider.id)
    const slice = (line ? extractSliceFromLine(provider, line) : null) ??
      (saved ? { ...saved, provider } : null)
    if (slice) slices.push(slice)
  }
  slices.push(...retained.values())
  return { period: args.period, slices }
}

/** One line per provider with both amounts, Claude and Codex accounts folded, ranked by the focus. */
export function totalSpendRows(total: TotalSpend, focus: TotalSpendMetric): SpendRow[] {
  const rows = total.slices.map((slice): SpendRow => ({
    id: slice.provider.id,
    name: slice.provider.displayName,
    color: adaptiveTotalSpendColor(providerFamily(slice.provider.id), slice.provider.brandColor),
    tokens: slice.tokenCount > 0 ? { value: slice.tokenCount, ...(slice.tokensLowerBound ? { lowerBound: true } : {}) } : null,
    cost: slice.amountUSD > 0 || slice.costKnown
      ? { value: slice.amountUSD, ...(slice.costIncomplete ? { lowerBound: true } : {}) } : null,
  }))
  const folded = foldFamilies(rows, (row) => row.id, (family, name, accounts) => ({
    id: family,
    name,
    color: accounts[0]!.color,
    tokens: sumAmounts(accounts.map((account) => account.tokens)),
    cost: sumAmounts(accounts.map((account) => account.cost)),
    accounts: rankSpendRows(accounts, focus),
  }))
  return rankSpendRows(folded, focus)
}

/** Null when nothing contributed, so a card shows a dash instead of zero. */
export function sumAmounts(amounts: SpendAmount[]): SpendAmount {
  const known = amounts.filter((amount) => amount != null)
  if (known.length === 0) return null
  return {
    value: known.reduce((sum, amount) => sum + amount.value, 0),
    lowerBound: known.some((amount) => amount.lowerBound),
  }
}

/** Stable brand tints for the ring (provider id → hex). Near-black brands use a mid gray on dark cards. */
export const TOTAL_SPEND_PALETTE: Record<string, string> = {
  claude: "#DE7356",
  codex: "#10A37F",
  cursor: "#A3A3A3",
  grok: "#8E8E93",
  opencode: "#6E6E73",
  "opencode-go": "#6E6E73",
  openrouter: "#6467F2",
  antigravity: "#4285F4",
  copilot: "#A855F7",
  devin: "#34D399",
  freebuff: "#F59E0B",
  muse: "#EC4899",
  amp: "#F34E3F",
  factory: "#48484A",
  kimi: "#0A66FF",
  minimax: "#F5433C",
  zai: "#2D2D2D",
}

const FALLBACK_PALETTE = ["#34C759", "#5856D6", "#FF2D55", "#A2845E"]

export function totalSpendColor(providerId: string, brandColor?: string): string {
  if (brandColor && brandColor.trim()) return brandColor
  const known = TOTAL_SPEND_PALETTE[providerId]
  if (known) return known
  let hash = 0
  for (let i = 0; i < providerId.length; i++) {
    hash = (hash * 31 + providerId.charCodeAt(i)) & 0xffff
  }
  return FALLBACK_PALETTE[hash % FALLBACK_PALETTE.length]
}

/** Near-black / near-white brand colors (Cursor) follow the label color, like macOS. */
export function adaptiveTotalSpendColor(providerId: string, brandColor?: string): string {
  const color = totalSpendColor(providerId, brandColor)
  const hex = /^#([0-9a-f]{6})$/i.exec(color.trim())?.[1]
  if (!hex) return color
  const [r, g, b] = [0, 2, 4].map((i) => parseInt(hex.slice(i, i + 2), 16) / 255)
  const luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
  return luminance < 0.12 || luminance > 0.92 ? "var(--foreground)" : color
}
