export type SpendPeriod = "Today" | "Yesterday" | `${number} Days`
export const SPEND_PERIOD_SLOTS = ["first", "middle", "last"] as const
export type SpendPeriodSlot = (typeof SPEND_PERIOD_SLOTS)[number]
export type SpendPeriods = Record<SpendPeriodSlot, SpendPeriod>

export const MAX_SPEND_PERIOD_DAYS = 90
export const DEFAULT_CUSTOM_SPEND_PERIODS: SpendPeriods = {
  first: "Today",
  middle: "7 Days",
  last: "30 Days",
}

export const SPEND_PERIOD_PRESETS: readonly SpendPeriod[] = ["Today", "Yesterday", "7 Days", "14 Days", "30 Days", "90 Days"]

/** Sets one slot. If another slot already shows that period, the two trade places, so none repeats. */
export function withSpendPeriod(periods: SpendPeriods, slot: SpendPeriodSlot, period: SpendPeriod): SpendPeriods {
  const next = { ...periods, [slot]: period }
  const other = SPEND_PERIOD_SLOTS.find((key) => key !== slot && periods[key] === period)
  if (other) next[other] = periods[slot]
  return next
}

/** Replaces a repeated period, from older settings or an imported profile, with an unused default. */
export function uniqueSpendPeriods(periods: SpendPeriods): SpendPeriods {
  const next = { ...periods }
  SPEND_PERIOD_SLOTS.forEach((slot, index) => {
    if (!SPEND_PERIOD_SLOTS.slice(0, index).some((earlier) => next[earlier] === next[slot])) return
    const used = Object.values(next)
    next[slot] = Object.values(DEFAULT_CUSTOM_SPEND_PERIODS).find((period) => !used.includes(period))!
  })
  return next
}

export function spendPeriodFromDays(days: number): SpendPeriod | null {
  if (!Number.isInteger(days) || days < 1 || days > MAX_SPEND_PERIOD_DAYS) return null
  return days === 1 ? "Today" : `${days} Days`
}

function parseSpendPeriod(value: unknown): SpendPeriod | null {
  if (value === "Today" || value === "Yesterday") return value
  if (typeof value !== "string" || !/^[1-9][0-9]? Days$/.test(value)) return null
  return spendPeriodFromDays(Number.parseInt(value, 10))
}

export function normalizeSpendPeriods(value: unknown): SpendPeriods | null {
  if (!value || typeof value !== "object") return null
  const record = value as Record<string, unknown>
  const first = parseSpendPeriod(record.first)
  const middle = parseSpendPeriod(record.middle)
  const last = parseSpendPeriod(record.last)
  return first && middle && last ? uniqueSpendPeriods({ first, middle, last }) : null
}

/** Days to request from today's date, including both local calendar endpoints. */
export function retainedSpendDays(period: SpendPeriod | "Last 30 Days"): number {
  if (period === "Today") return 1
  if (period === "Yesterday") return 2
  if (period === "Last 30 Days") return 30
  return Number.parseInt(period, 10)
}
