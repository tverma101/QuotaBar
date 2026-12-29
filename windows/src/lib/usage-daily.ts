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
  source: string
  ingestedAtMs: number
}

/** Older scanners saturated at i32::MAX. JSON cannot carry every 64-bit integer exactly. */
export const SATURATED_TOKEN_COUNTS = [2_147_483_647, Number.MAX_SAFE_INTEGER] as const

export function isSaturatedTokenCount(tokens: number): boolean {
  return tokens === SATURATED_TOKEN_COUNTS[0] || tokens >= SATURATED_TOKEN_COUNTS[1]
}
