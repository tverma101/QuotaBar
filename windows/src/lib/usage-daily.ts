/** Rows from `list_usage_daily` (camelCase JSON). */
export type UsageDailyRow = {
  instanceId: string
  dayKey: string
  displayName: string
  totalTokens: number | null
  inputTokens: number | null
  outputTokens: number | null
  costUsd: number | null
  /** True when the scanner saturated this count at a ceiling; the value is a lower bound. */
  tokenCountSaturated?: boolean | null
  source: string
  ingestedAtMs: number
}

/** Saturation ceilings for retained rows from native log scanners and the JSON bridge. */
export const SATURATED_TOKEN_COUNTS = [2_147_483_647, Number.MAX_SAFE_INTEGER] as const

export function isSaturatedTokenCount(tokens: number): boolean {
  // Legacy scanners saturate at the i32 ceiling; i64 counts at or beyond the
  // largest safe JS integer may lose precision through the JSON bridge.
  return tokens === SATURATED_TOKEN_COUNTS[0] || tokens >= SATURATED_TOKEN_COUNTS[1]
}

/** Validate the same local calendar-day keys accepted by usage history charts. */
export function isUsageDayKey(key: string): boolean {
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(key)
  if (!match) return false
  const year = Number(match[1]), month = Number(match[2]), day = Number(match[3])
  // The renderer's local Date-based chart keys use an unpadded year.
  if (year < 1000) return false
  const date = new Date(year, month - 1, day)
  return date.getFullYear() === year && date.getMonth() === month - 1 && date.getDate() === day
}
