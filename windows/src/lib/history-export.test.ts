import { describe, expect, it } from "vitest"
import {
  buildDailyTokensCsv,
  buildExportSummary,
  buildQuotaHistoryCsv,
  formatUsagePercent,
} from "@/lib/history-export"
import type { UsageDailyRow } from "@/lib/usage-daily"

describe("history-export", () => {
  it("includes BOM, header comments, and extra token columns in daily CSV", () => {
    const rows: UsageDailyRow[] = [
      {
        instanceId: "cursor",
        dayKey: "2026-06-06",
        displayName: "Cursor",
        totalTokens: 338347,
        inputTokens: 200000,
        outputTokens: 138347,
        costUsd: null,
        source: "cursor_transcripts",
        ingestedAtMs: 1,
      },
    ]
    const csv = buildDailyTokensCsv(rows)
    expect(csv.startsWith("\uFEFF")).toBe(true)
    expect(csv).toContain("# QuotaBar daily token export")
    expect(csv).toContain("provider,account_key")
    expect(csv).toContain("2026-06-06,Cursor,cursor,338347,200000,138347,,cursor_transcripts")
    expect(csv).toContain("cursor_transcripts")
    expect(csv).toContain("cost_usd includes recorded billing")
    expect(csv).not.toContain("note,cost_usd comes from cursor_billing rows")
  })

  it("summarizes quota history export", () => {
    const csv = buildQuotaHistoryCsv([
      {
        capturedAtMs: Date.parse("2026-06-06T08:00:00.000Z"),
        instanceId: "cursor",
        displayName: "Cursor",
        primaryPercent: 42,
        plan: "Pro",
      },
    ])
    expect(csv).toContain("# rows,1")
    expect(csv).toContain("usage_percent")
    expect(csv).toContain('"42.0"')
    expect(csv).toContain(',"Pro"')
  })

  it("rounds long usage percent floats and quotes cells", () => {
    expect(formatUsagePercent(20.6866666666667)).toBe("20.7")
    const csv = buildQuotaHistoryCsv([
      {
        capturedAtMs: Date.parse("2026-06-06T08:00:00.000Z"),
        instanceId: "cursor",
        displayName: "Cursor",
        primaryPercent: 20.6866666666667,
        plan: "Pro",
      },
    ])
    expect(csv).toContain('"20.7","Pro"')
  })

  it("buildExportSummary explains missing Cursor cost", () => {
    const summary = buildExportSummary(
      [],
      [
        {
          instanceId: "cursor",
          dayKey: "2026-06-06",
          displayName: "Cursor",
          totalTokens: 100,
          inputTokens: null,
          outputTokens: null,
          costUsd: null,
          source: "cursor_transcripts",
          ingestedAtMs: 1,
        },
      ],
    )
    expect(summary).toContain("cursor_billing")
    expect(summary).toContain("no recorded cost in the saved daily rows")
    expect(summary).not.toContain("only transcript estimates saved so far")
    expect(summary).toContain("Text to Columns")
  })
  it("exports event and legacy estimates with provenance rather than implying billed cost", () => {
    const fixture: UsageDailyRow = {
      instanceId: "cursor", displayName: "Cursor", dayKey: "2026-06-06",
      totalTokens: 100, inputTokens: 60, outputTokens: 40, costUsd: 1.5,
      source: "cursor_events", ingestedAtMs: 0,
    }
    const rows = [fixture, { ...fixture, source: "cursor_billing", dayKey: "2026-06-05" },
      { ...fixture, source: "cursor_billing_csv", dayKey: "2026-06-04", costUsd: 0 }]
    const csv = buildDailyTokensCsv(rows)
    expect(csv).toContain('cursor_events,"Cursor usage events priced locally (estimate, not billed)"')
    expect(csv).toContain("cursor_billing,legacy Cursor usage export (cost provenance unverified)")
    expect(csv).toContain("0,cursor_billing_csv,Cursor dashboard billing CSV (recorded charge)")
    expect(csv).toContain("cost_provenance=estimated_or_unverified")
    expect(buildExportSummary([], rows)).toContain("≈$3.00 (includes estimates or unverified costs)")
    expect(buildExportSummary([], [rows[2]!])).toContain("$0.00 (recorded billing)")
  })

})
