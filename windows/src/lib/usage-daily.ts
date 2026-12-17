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

/** Cursor billing exports are provider-recorded; other retained costs are log estimates. */
export function isEstimatedUsageCost(row: UsageDailyRow): boolean {
  return row.source !== "cursor_billing"
}
