/** Model IDs are opaque. Only shorten them for display after grouping. */
export type DailyModel = {
  name: string
  displayName?: string
  totalTokens: number
  costUsd: number | null
  costIncomplete?: boolean
}

/** Rows from `list_usage_daily` (camelCase JSON). */
export type UsageDailyRow = {
  instanceId: string
  dayKey: string
  displayName: string
  totalTokens: number | null
  inputTokens: number | null
  outputTokens: number | null
  costUsd: number | null
  models?: DailyModel[]
  costIncomplete?: boolean
  /** True when the scanner saturated this count at a ceiling; the value is a lower bound. */
  tokenCountSaturated?: boolean | null
  /** True when the source day is still incomplete, such as an active local session. */
  isPartial?: boolean | null
  source: string
  ingestedAtMs: number
}

/** Older scanners saturated at i32::MAX. JSON cannot carry every 64-bit integer exactly. */
export const SATURATED_TOKEN_COUNTS = [2_147_483_647, Number.MAX_SAFE_INTEGER] as const

export function isSaturatedTokenCount(tokens: number): boolean {
  return tokens === SATURATED_TOKEN_COUNTS[0] || tokens >= SATURATED_TOKEN_COUNTS[1]
}

const DAYS_IN_MONTH = [0, 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]

/** Original archival rows use exact decimal strings for native i64 values. */
export type RawUsageDailyRow = Omit<UsageDailyRow, "totalTokens" | "inputTokens" | "outputTokens" | "ingestedAtMs"> & {
  totalTokens: string | null
  inputTokens: string | null
  outputTokens: string | null
  ingestedAtMs: string
}

export type UsageDailyExport = {
  projected: UsageDailyRow[]
  original: RawUsageDailyRow[]
}

/** Validate the same local calendar-day keys accepted by usage history charts (allocation-free). */
export function isUsageDayKey(key: string): boolean {
  if (key.length !== 10 || key.charCodeAt(4) !== 45 || key.charCodeAt(7) !== 45) return false
  const y0 = key.charCodeAt(0) - 48
  const y1 = key.charCodeAt(1) - 48
  const y2 = key.charCodeAt(2) - 48
  const y3 = key.charCodeAt(3) - 48
  const m0 = key.charCodeAt(5) - 48
  const m1 = key.charCodeAt(6) - 48
  const d0 = key.charCodeAt(8) - 48
  const d1 = key.charCodeAt(9) - 48
  if ((y0 | y1 | y2 | y3 | m0 | m1 | d0 | d1) < 0 ||
      y0 > 9 || y1 > 9 || y2 > 9 || y3 > 9 || m0 > 9 || m1 > 9 || d0 > 9 || d1 > 9) {
    return false
  }
  const year = y0 * 1000 + y1 * 100 + y2 * 10 + y3
  // The renderer's local Date-based chart keys use an unpadded year.
  if (year < 1000) return false
  const month = m0 * 10 + m1
  if (month < 1 || month > 12) return false
  const day = d0 * 10 + d1
  const maxDay = month === 2 && ((year % 4 === 0 && year % 100 !== 0) || year % 400 === 0) ? 29 : DAYS_IN_MONTH[month]!
  return day >= 1 && day <= maxDay
}

/** Only a source-proven Cursor CSV cost is confirmed billing. Legacy cursor_billing
 * rows lack the source distinction; never upgrade them to billed retrospectively. */
export function isEstimatedUsageCost(row: Pick<UsageDailyRow, "source">): boolean {
  return row.source !== "cursor_billing_csv"
}
