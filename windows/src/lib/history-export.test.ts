import { describe, expect, it, vi } from "vitest"
import {
  buildDailyTokensCsv,
  buildOriginalDailyTokensCsv,
  buildExportSummary,
  buildQuotaHistoryCsv,
  formatUsagePercent,
  exportUsageHistoryToFolder,
} from "@/lib/history-export"
import type { UsageDailyRow, RawUsageDailyRow } from "@/lib/usage-daily"

const { isTauriMock, openMock, writeTextFileMock } = vi.hoisted(() => ({
  isTauriMock: vi.fn(() => false),
  openMock: vi.fn(),
  writeTextFileMock: vi.fn(),
}))
vi.mock("@tauri-apps/api/core", () => ({ isTauri: isTauriMock }))
vi.mock("@tauri-apps/plugin-dialog", () => ({ open: openMock }))
vi.mock("@tauri-apps/plugin-fs", () => ({ writeTextFile: writeTextFileMock }))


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

// Parse the generated CSV rather than checking raw quoting alone: quoting a
// spreadsheet formula does not make its decoded cell text safe.
function parseCsv(content: string): string[][] {
  const rows: string[][] = []
  let row: string[] = []
  let cell = ""
  let quoted = false
  const csv = content.replace(/^\uFEFF/, "")
  for (let i = 0; i < csv.length; i++) {
    const c = csv[i]
    if (c === '"') {
      if (quoted && csv[i + 1] === '"') { cell += '"'; i++ }
      else if (quoted) quoted = false
      else if (cell === "") quoted = true
      else cell += c
    } else if (!quoted && c === ",") {
      row.push(cell); cell = ""
    } else if (!quoted && (c === "\r" || c === "\n")) {
      if (c === "\r" && csv[i + 1] === "\n") i++
      rows.push([...row, cell]); row = []; cell = ""
    } else cell += c
  }
  rows.push([...row, cell])
  return rows
}

it("exports formula-looking quota text as text without changing numeric usage", () => {
  const csv = buildQuotaHistoryCsv([{
    capturedAtMs: Date.parse("2026-06-06T08:00:00.000Z"),
    instanceId: "=1+1",
    displayName: ' \t+2,2 "fixture"',
    primaryPercent: -2.5,
    plan: "@SUM(1,2)",
  }])
  const data = parseCsv(csv).at(-1)
  expect(data).toEqual(["2026-06-06T08:00:00.000Z", "'=1+1", "' \t+2,2 \"fixture\"", "-2.5", "'@SUM(1,2)"])
})

it("neutralizes formula-like daily text and comment metadata but preserves a negative numeric refund", () => {
  const fixture: UsageDailyRow = {
    instanceId: "Team,=1+1\r\n=2+2",
    dayKey: "2026-06-06",
    displayName: "=1+1",
    totalTokens: 10,
    inputTokens: 6,
    outputTokens: 4,
    costUsd: -1.25,
    source: "\t@SUM(1,2)",
    ingestedAtMs: 1,
  }
  const rows = parseCsv(buildDailyTokensCsv([fixture]))
  const data = rows[rows.findIndex(row => row[0] === "day") + 1]
  expect(data).toEqual(["2026-06-06", "'=1+1", fixture.instanceId, "10", "6", "4", "-1.25", "'\t@SUM(1,2)", "'\t@SUM(1,2)"])
  const commentTotals = rows.at(-1)
  expect(commentTotals).toEqual(["# account", "Team,=1+1\\r\\n=2+2", "'=1+1", "tokens=10", "cost_usd=-1.2500", "cost_provenance=estimated_or_unverified"])
})

it("keeps malformed retained date metadata in one safe CSV record", () => {
  const fixture: UsageDailyRow = {
    instanceId: "fixture",
    dayKey: "=1+1,\n=2+2",
    displayName: "Fixture",
    totalTokens: 10,
    inputTokens: null,
    outputTokens: null,
    costUsd: null,
    source: "ccusage",
    ingestedAtMs: 1,
  }
  const rows = parseCsv(buildDailyTokensCsv([fixture]))
  expect(rows.find(row => row[0] === "# date_from")).toEqual(["# date_from", "'=1+1,\\n=2+2"])
  expect(rows.find(row => row[0] === "# date_to")).toEqual(["# date_to", "'=1+1,\\n=2+2"])
  const data = rows[rows.findIndex(row => row[0] === "day") + 1]
  expect(data[0]).toBe("'" + fixture.dayKey)
})

it.each(["+1+1", "-1+1", "@SUM(1,2)", " \t=1+1", "＝1+1", "\uFEFF=1+1", "\tFixture", "\rFixture", "\nFixture"])(
  "neutralizes spreadsheet-leading text %j in source and notes without changing numeric zero",
  (source) => {
    const fixture: UsageDailyRow = {
      instanceId: "fixture", dayKey: "2026-06-06", displayName: "Fixture",
      totalTokens: 0, inputTokens: null, outputTokens: null, costUsd: null, source, ingestedAtMs: 1,
    }
    const rows = parseCsv(buildDailyTokensCsv([fixture]))
    const data = rows[rows.findIndex(row => row[0] === "day") + 1]
    expect(data.slice(3)).toEqual(["0", "", "", "", "'" + source, "'" + source])
  },
)

it("the desktop export writes safe CSV text cells and preserves a recorded zero", async () => {
  isTauriMock.mockReturnValue(true)
  openMock.mockResolvedValue("C:/fixture/export")
  writeTextFileMock.mockResolvedValue(undefined)
  try {
    const result = await exportUsageHistoryToFolder([{
      capturedAtMs: Date.parse("2026-06-06T08:00:00.000Z"),
      instanceId: "fixture", displayName: "=1+1", primaryPercent: 20, plan: "Pro",
    }], [{
      instanceId: "fixture", dayKey: "2026-06-06", displayName: "@SUM(1,2)",
      totalTokens: 0, inputTokens: 0, outputTokens: 0, costUsd: 0,
      source: "cursor_billing", ingestedAtMs: 1,
    }])
    expect(result?.files).toHaveLength(3)
    expect(writeTextFileMock).toHaveBeenCalledTimes(3)
    const dailyRows = parseCsv(writeTextFileMock.mock.calls[0][1])
    expect(dailyRows[dailyRows.findIndex(row => row[0] === "day") + 1]).toEqual(
      ["2026-06-06", "'@SUM(1,2)", "fixture", "0", "0", "0", "0", "cursor_billing", "legacy Cursor usage export (cost provenance unverified)"],
    )
    expect(parseCsv(writeTextFileMock.mock.calls[1][1]).at(-1)).toEqual(
      ["2026-06-06T08:00:00.000Z", "fixture", "'=1+1", "20.0", "Pro"],
    )
    expect(writeTextFileMock.mock.calls[2][1]).toContain("Total cost USD (daily file): ≈$0.00 (includes estimates or unverified costs)")
  } finally {
    isTauriMock.mockReturnValue(false)
    openMock.mockReset()
    writeTextFileMock.mockReset()
  }
})

it("exports original overlapping observations without claiming an additive total", () => {
  const a: RawUsageDailyRow = {instanceId: "antigravity", dayKey: "2026-06-06", displayName: "=1+1",
    totalTokens: "9007199254740993", inputTokens: "200", outputTokens: null, costUsd: null, source: "local_logs", ingestedAtMs: "9007199254740995"}
  const b: RawUsageDailyRow = {...a, instanceId: "antigravity-cli", displayName: "CLI", costUsd: 0, ingestedAtMs: "11", tokenCountSaturated: true}
  const csv = buildOriginalDailyTokensCsv([a,b])
  expect(csv).toContain("may overlap; do not sum")
  expect(csv).not.toContain("# total_tokens")
  expect(csv).not.toContain("# account")
  const rows = parseCsv(csv)
  expect(rows[2]).toEqual(["2026-06-06", "'=1+1", "antigravity", "9007199254740993", "200", "", "", "local_logs", "9007199254740995", ""])
  expect(rows[3]).toEqual(["2026-06-06", "CLI", "antigravity-cli", "9007199254740993", "200", "", "0", "local_logs", "11", "true"])
  const projectedRow: UsageDailyRow = {...a, totalTokens:255,inputTokens:200,outputTokens:50,ingestedAtMs:10,source:"antigravity_legacy_overlap"}
  const projected = buildDailyTokensCsv([projectedRow])
  expect(projected).toContain("tokens are a lower bound")
  expect(projected).toContain("cost is uncertain")
  expect(projected).toContain("total_tokens_lower_bound,255")
  expect(projected).toContain("total_cost_usd_uncertain,")
  expect(projected).toContain("tokens_lower_bound=255,cost_usd_uncertain=")
  expect(buildExportSummary([], [projectedRow])).toContain("Total tokens (daily file, lower bound): 255")
})
