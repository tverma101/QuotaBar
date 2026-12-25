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


/** Only a source-proven Cursor CSV cost is confirmed billing. Legacy cursor_billing
 * rows lack the source distinction; never upgrade them to billed retrospectively. */
export function isEstimatedUsageCost(row: UsageDailyRow): boolean {
  return row.source !== "cursor_billing_csv"
}
