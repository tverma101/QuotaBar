import { isTauri } from "@tauri-apps/api/core"
import { isEstimatedUsageCost, type RawUsageDailyRow, type UsageDailyRow } from "@/lib/usage-daily"
import { conservativeTokenDisplayValue } from "@/lib/usage-history-summary"

export type UsageHistoryExportRow = {
  capturedAtMs: number
  instanceId: string
  displayName: string
  primaryPercent: number
  plan: string | null
}

const CSV_BOM = "\uFEFF"

function csvEscape(value: string): string {
  if (/[",;\t\n\r]/.test(value)) {
    return `"${value.replace(/"/g, '""')}"`
  }
  return value
}

/** CSV quoting protects delimiters, not spreadsheet evaluation. Prefix formula-
 * looking text (including leading whitespace) without touching numeric cells. */
function spreadsheetText(value: string): string {
  return /^(?:[\t\r\n]|[\s\u0000-\u001f\u007f]*[=+\-@＝＋－＠])/u.test(value) ? "'" + value : value
}

function csvText(value: string): string {
  return csvEscape(spreadsheetText(value))
}

/** Comments are single physical records even for multiline stored labels. */
function metadataText(value: string): string {
  return value.replace(/\r/g, "\\r").replace(/\n/g, "\\n")
}

/** Quote every cell so LibreOffice/Calc does not glue `21.06` + `Pro` into one column. */
function csvCell(value: string): string {
  return `"${value.replace(/"/g, '""')}"`
}

/** Match Settings table / charts (one decimal, 0–100). */
export function formatUsagePercent(n: number): string {
  if (!Number.isFinite(n)) return ""
  return (Math.round(n * 10) / 10).toFixed(1)
}

function withCsvBom(content: string): string {
  return `${CSV_BOM}${content}`
}

function joinCsvLines(lines: string[]): string {
  return withCsvBom(lines.join("\r\n"))
}

function commentLine(text: string): string {
  return `# ${text}`
}

function sumTokens(rows: UsageDailyRow[]): number {
  return rows.reduce((sum, row) => sum + (row.totalTokens ?? 0), 0)
}

function sumCost(rows: UsageDailyRow[]): number | null {
  let total = 0
  let any = false
  for (const row of rows) {
    if (row.costUsd != null && Number.isFinite(row.costUsd)) {
      total += row.costUsd
      any = true
    }
  }
  return any ? total : null
}

function dayRange(rows: UsageDailyRow[]): { from: string | null; to: string | null } {
  if (rows.length === 0) return { from: null, to: null }
  const days = rows.map((r) => r.dayKey).sort()
  return { from: days[0] ?? null, to: days[days.length - 1] ?? null }
}

function sourceNote(source: string): string {
  if (source === "cursor_billing_csv") {
    return "Cursor dashboard billing CSV (recorded charge)"
  }
  if (source === "cursor_events") {
    return "Cursor usage events priced locally (estimate, not billed)"
  }
  if (source === "cursor_billing") {
    return "legacy Cursor usage export (cost provenance unverified)"
  }
  if (source === "cursor_transcripts") {
    return "local transcript token estimate only; refresh Cursor to pull billing rows"
  }
  if (source === "local_logs" || source === "ccusage" || source.includes("ccusage")) {
    return "from local CLI usage logs"
  }
  return source
}

export function buildQuotaHistoryCsv(rows: UsageHistoryExportRow[]): string {
  const generated = new Date().toISOString()
  const header = "captured_at,instance_id,display_name,usage_percent,plan"
  const meta = [
    commentLine(`QuotaBar quota snapshot export`),
    commentLine(`generated_at,${generated}`),
    commentLine(`rows,${rows.length}`),
    commentLine(`description,Quota usage percent 0-100 after each successful provider refresh`),
    commentLine(`note,usage_percent is rounded to 1 decimal; includes all enabled providers`),
    commentLine(`libreoffice_hint,UTF-8 comma-separated; quoted cells avoid 21.06Pro merge bugs`),
    "",
  ]
  const dataLines = rows.map((r) => {
    const at = new Date(r.capturedAtMs).toISOString()
    const plan = r.plan ?? ""
    return [
      csvCell(at),
      csvCell(spreadsheetText(r.instanceId)),
      csvCell(spreadsheetText(r.displayName)),
      csvCell(formatUsagePercent(r.primaryPercent)),
      csvCell(spreadsheetText(plan)),
    ].join(",")
  })
  return joinCsvLines([...meta, header, ...dataLines])
}

export function buildDailyTokensCsv(rows: UsageDailyRow[]): string {
  const generated = new Date().toISOString()
  const { from, to } = dayRange(rows)
  const totalTokens = sumTokens(rows)
  const totalCost = sumCost(rows)
  const overlap = rows.some(r => r.source === "antigravity_legacy_overlap")
  const header =
    "day,provider,account_key,total_tokens,input_tokens,output_tokens,cost_usd,source,notes"
  const meta = [
    commentLine(`QuotaBar daily token export`),
    commentLine(`generated_at,${generated}`),
    commentLine(`rows,${rows.length}`),
    commentLine(`date_from,${csvText(metadataText(from ?? ""))}`),
    commentLine(`date_to,${csvText(metadataText(to ?? ""))}`),
    commentLine(`${overlap ? "total_tokens_lower_bound" : "total_tokens"},${conservativeTokenDisplayValue(totalTokens, overlap)}`),
    commentLine(`${overlap ? "total_cost_usd_uncertain" : "total_cost_usd"},${totalCost != null ? totalCost.toFixed(4) : ""}`),
    commentLine(
      `note,provider column matches Quota over time chart; account_key is the internal instance id`,
    ),
    commentLine(
      `note,cost_usd includes recorded billing (cursor_billing_csv) and estimates or unverified amounts; see source and notes`,
    ),
    commentLine(`libreoffice_hint,Data → Text to Columns → Separated by → Comma`),
    "",
  ]
  const dataLines = rows.map((r) => {
    const notes = r.source === "antigravity_legacy_overlap"
      ? "Overlapping legacy Antigravity observations differ; tokens are a lower bound and the selected observation's cost is uncertain."
      : sourceNote(r.source)
    return [
      csvText(r.dayKey),
      csvText(r.displayName),
      csvText(r.instanceId),
      r.totalTokens != null ? String(conservativeTokenDisplayValue(r.totalTokens, r.source === "antigravity_legacy_overlap")) : "",
      r.inputTokens != null ? String(r.inputTokens) : "",
      r.outputTokens != null ? String(r.outputTokens) : "",
      r.costUsd != null ? String(r.costUsd) : "",
      csvText(r.source),
      csvText(notes),
    ].join(",")
  })

  const byInstance = new Map<string, { label: string; tokens: number; cost: number | null; overlap: boolean; estimated: boolean }>()
  for (const row of rows) {
    const prev = byInstance.get(row.instanceId) ?? {
      label: row.displayName,
      tokens: 0,
      cost: null as number | null,
      overlap: false,
      estimated: false,
    }
    prev.overlap ||= row.source === "antigravity_legacy_overlap"
    prev.tokens += row.totalTokens ?? 0
    if (row.costUsd != null && Number.isFinite(row.costUsd)) {
      prev.cost = (prev.cost ?? 0) + row.costUsd
      prev.estimated ||= isEstimatedUsageCost(row)
    }
    byInstance.set(row.instanceId, prev)
  }
  const summary =
    byInstance.size > 0
      ? [
          "",
          commentLine("--- totals by account ---"),
          ...Array.from(byInstance.entries())
            .sort(([a], [b]) => a.localeCompare(b))
            .map(([id, v]) =>
              commentLine(
                // Keep the literal comment marker at the front; account IDs and
                // labels are separate escaped text cells, not part of the syntax.
                `account,${csvText(metadataText(id))},${csvText(metadataText(v.label))},${v.overlap ? "tokens_lower_bound" : "tokens"}=${conservativeTokenDisplayValue(v.tokens,v.overlap)},${v.overlap ? "cost_usd_uncertain" : "cost_usd"}=${v.cost != null ? v.cost.toFixed(4) : ""}${v.cost != null ? `,cost_provenance=${v.estimated ? "estimated_or_unverified" : "recorded_billing"}` : ""}`,
              ),
            ),
        ]
      : []

  return joinCsvLines([...meta, header, ...dataLines, ...summary])
}

/** Lossless original observations; they are not additive totals. */
export function buildOriginalDailyTokensCsv(rows: RawUsageDailyRow[]): string {
  const integerCell = (value: string | null) => value == null ? "" : /^-?\d+$/.test(value) ? value : csvText(value)
  return joinCsvLines([
    commentLine("QuotaBar original daily observations (may overlap; do not sum)"),
    "day,provider,account_key,total_tokens,input_tokens,output_tokens,cost_usd,source,ingested_at_ms,token_count_saturated",
    ...rows.map(r => [
      csvText(r.dayKey), csvText(r.displayName), csvText(r.instanceId),
      integerCell(r.totalTokens), integerCell(r.inputTokens), integerCell(r.outputTokens),
      r.costUsd ?? "", csvText(r.source), integerCell(r.ingestedAtMs), r.tokenCountSaturated ?? "",
    ].join(",")),
  ])
}

export function buildExportSummary(
  quotaRows: UsageHistoryExportRow[],
  dailyRows: UsageDailyRow[],
): string {
  const generated = new Date().toISOString()
  const { from, to } = dayRange(dailyRows)
  const totalTokens = sumTokens(dailyRows)
  const totalCost = sumCost(dailyRows)
  const overlap = dailyRows.some(r => r.source === "antigravity_legacy_overlap")
  const lines = [
    "QuotaBar usage export",
    `Generated: ${generated}`,
    "",
    "Files in this folder:",
    "  quotabar-daily-tokens-*.csv   — per-day token totals",
    "  quotabar-quota-history-*.csv  — quota % snapshots over time",
    "",
    `Daily token rows: ${dailyRows.length}`,
  ]
  if (from && to) lines.push(`Daily date range: ${metadataText(from)} to ${metadataText(to)}`)
  lines.push(`Total tokens (daily file${overlap ? ", lower bound" : ""}): ${conservativeTokenDisplayValue(totalTokens,overlap).toLocaleString("en-US")}`)
  if (totalCost != null) {
    const estimated = dailyRows.some((row) => row.costUsd != null && Number.isFinite(row.costUsd) && isEstimatedUsageCost(row))
    lines.push(`Total cost USD (daily file${overlap ? ", selected cost uncertain" : ""}): ${estimated ? "≈" : ""}$${totalCost.toFixed(2)} (${estimated ? "includes estimates or unverified costs" : "recorded billing"})`)
  } else if (overlap) {
    lines.push("Total cost USD (daily file, selected cost uncertain): no recorded cost")
  } else if (dailyRows.some((r) => r.source === "cursor_transcripts")) {
    lines.push(
      "Total cost USD: missing — no recorded cost in the saved daily rows.",
      "Refresh Cursor in QuotaBar, then export again (recorded billing rows use source=cursor_billing_csv; locally estimated event rows use source=cursor_events).",
    )
  }
  lines.push("", `Quota snapshot rows: ${quotaRows.length}`)
  lines.push(
    "",
    "Open CSV in LibreOffice:",
    "  If all data is in column A, use Data → Text to Columns → Separated by → Comma.",
    "  UTF-8 BOM is included so most apps split columns automatically.",
  )
  return lines.join("\n")
}

function downloadTextFile(filename: string, content: string) {
  const blob = new Blob([content], { type: "text/csv;charset=utf-8" })
  const url = URL.createObjectURL(blob)
  const a = document.createElement("a")
  a.href = url
  a.download = filename
  a.click()
  URL.revokeObjectURL(url)
}

/** Browser fallback: downloads to the browser default folder (usually ~/Downloads). */
export function downloadUsageHistoryCsv(
  quotaRows: UsageHistoryExportRow[],
  dailyRows: UsageDailyRow[],
): void {
  const stamp = new Date().toISOString().slice(0, 10)
  downloadTextFile(`quotabar-daily-tokens-${stamp}.csv`, buildDailyTokensCsv(dailyRows))
  downloadTextFile(`quotabar-quota-history-${stamp}.csv`, buildQuotaHistoryCsv(quotaRows))
}

export type UsageHistoryExportResult = {
  directory: string
  files: string[]
}

/** Desktop: native folder picker, then writes CSV + summary text into that folder. */
export async function exportUsageHistoryToFolder(
  quotaRows: UsageHistoryExportRow[],
  dailyRows: UsageDailyRow[],
  rawDailyRows?: RawUsageDailyRow[],
): Promise<UsageHistoryExportResult | null> {
  if (!isTauri()) {
    downloadUsageHistoryCsv(quotaRows, dailyRows)
    if (rawDailyRows) downloadTextFile(`quotabar-daily-original-${new Date().toISOString().slice(0, 10)}.csv`, buildOriginalDailyTokensCsv(rawDailyRows))
    return null
  }

  const { open } = await import("@tauri-apps/plugin-dialog")
  const { writeTextFile } = await import("@tauri-apps/plugin-fs")

  const picked = await open({
    directory: true,
    multiple: false,
    title: "Choose folder for usage export",
  })
  if (!picked || Array.isArray(picked)) return null

  const directory = picked.replace(/\/$/, "")
  const stamp = new Date().toISOString().slice(0, 10)
  const names = [
    `quotabar-daily-tokens-${stamp}.csv`,
    `quotabar-quota-history-${stamp}.csv`,
    `quotabar-export-summary-${stamp}.txt`,
  ] as const
  const paths = names.map((name) => `${directory}/${name}`)

  await writeTextFile(paths[0], buildDailyTokensCsv(dailyRows))
  await writeTextFile(paths[1], buildQuotaHistoryCsv(quotaRows))
  const files = [...paths]
  let summary = buildExportSummary(quotaRows, dailyRows)
  if (rawDailyRows) {
    const rawPath = `${directory}/quotabar-daily-original-${stamp}.csv`
    await writeTextFile(rawPath, buildOriginalDailyTokensCsv(rawDailyRows))
    files.push(rawPath)
    summary += "\n\nOriginal stored daily observations are in quotabar-daily-original-*.csv. They may overlap; do not add them to combined totals."
  }
  if (dailyRows.some(r => r.source === "antigravity_legacy_overlap")) {
    summary += "\nDiffering Antigravity observations were retained. The combined daily file selects one coherent measured observation per day: token counts are lower bounds; the selected observation's cost is uncertain, not a proven cost lower bound."
  }
  await writeTextFile(paths[2], summary)

  return { directory, files }
}
