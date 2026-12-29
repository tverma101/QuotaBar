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
