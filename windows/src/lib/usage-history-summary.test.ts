import { describe, expect, it } from "vitest"
import type { UsageDailyRow } from "@/lib/usage-daily"
import { summarizeUsageHistory } from "@/lib/usage-history-summary"

function row(dayKey: string, tokens: number, cost: number | null, instanceId = "claude"): UsageDailyRow {
  return {
    dayKey,
    instanceId,
    displayName: instanceId,
    totalTokens: tokens,
    costUsd: cost,
    inputTokens: null,
    outputTokens: null,
    source: "fixture",
    ingestedAtMs: 0,
  }
}

describe("summarizeUsageHistory", () => {
  const now = new Date(2026, 10, 25, 13)

  it("uses inclusive local calendar dates and keeps each account inside its shared card", () => {
    const summary = summarizeUsageHistory([
      row("2026-11-25", 400, 4),
      row("2026-11-25", 50, null, "claude:work"),
      row("2026-11-24", 200, 2),
      row("2026-11-19", 100, 1),
      row("2026-11-18", 50, 0.5),
      row("2026-10-27", 30, 0.3),
      row("2026-10-26", 20, 0.2),
      row("2026-11-26", 999, 999),
      row("unknown", 999, 999),
    ], now)

    expect(summary.today).toEqual({ cost: 4, tokens: 450, costKnown: true, costIncomplete: true })
    expect(summary.days7).toEqual({ cost: 7, tokens: 750, costKnown: true, costIncomplete: true })
    expect(summary.days30).toEqual({ cost: 7.8, tokens: 830, costKnown: true, costIncomplete: true })
    expect(summary.lifetime).toEqual({
      cost: 8,
      tokens: 850,
      costKnown: true,
      costIncomplete: true,
      sinceDayKey: "2026-10-26",
    })
    expect(summary.daily).toHaveLength(30)
    expect(summary.daily[0]).toEqual({ dayKey: "2026-10-27", tokens: 30 })
    expect(summary.daily.at(-3)).toEqual({ dayKey: "2026-11-23", tokens: 0 })
    expect(summary.daily.at(-1)).toEqual({ dayKey: "2026-11-25", tokens: 450 })
    expect(summary.providers.map(({ instanceId, today }) => [instanceId, today.tokens])).toEqual([["claude", 450]])
    expect(summary.providers[0]!.accounts.map(({ instanceId, today }) => [instanceId, today.tokens])).toEqual([
      ["claude", 400],
      ["claude:work", 50],
    ])
  })

  it("has no lifetime start date without retained rows", () => {
    const summary = summarizeUsageHistory([], now)
    expect(summary.lifetime).toEqual({
      cost: 0,
      tokens: 0,
      costKnown: false,
      costIncomplete: false,
      sinceDayKey: null,
    })
    expect(summary.providers).toEqual([])
  })

  it("marks cost unknown (not $0) when no row records cost", () => {
    const summary = summarizeUsageHistory([row("2026-11-25", 400, null)], now)
    expect(summary.today).toEqual({ cost: 0, tokens: 400, costKnown: false, costIncomplete: true })
    expect(summary.providers[0]?.costKnown).toBe(false)
    expect(summary.providers[0]?.costIncomplete).toBe(true)
    expect(summary.providers[0]?.today.costKnown).toBe(false)
  })
})

it("excludes impossible retained calendar rows from all totals, matching the chart", () => {
  const now = new Date(2026, 11, 2)
  const summary = summarizeUsageHistory([
    row("2026-12-01", 20, 2),
    row("2026-11-31", 900, 90),
    row("2026-02-29", 900, 90),
    row("2026-04-31", 900, 90),
    row("2026-00-01", 900, 90),
    row("2026-05-00", 900, 90),
    row("2024-02-29", 10, 1),
  ], now)
  expect(summary.lifetime).toEqual({ cost: 3, tokens: 30, costKnown: true, costIncomplete: false, sinceDayKey: "2024-02-29" })
  expect(summary.days7).toEqual({ cost: 2, tokens: 20, costKnown: true, costIncomplete: false })
  expect(summary.days30).toEqual(summary.days7)
})
