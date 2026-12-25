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

    expect(summary.today).toEqual({ cost: 4, tokens: 450, costKnown: true, hasEstimatedCost: true, costIncomplete: true })
    expect(summary.days7).toEqual({ cost: 7, tokens: 750, costKnown: true, hasEstimatedCost: true, costIncomplete: true })
    expect(summary.days30).toEqual({ cost: 7.8, tokens: 830, costKnown: true, hasEstimatedCost: true, costIncomplete: true })
    expect(summary.lifetime).toEqual({
      cost: 8,
      tokens: 850,
      costKnown: true,
      hasEstimatedCost: true,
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

  it("marks mixed and legacy costs approximate, not source-proven billing", () => {
    const billing = { ...row("2026-11-25", 400, 0, "cursor"), source: "cursor_billing_csv", tokenCountSaturated: true }
    const estimate = { ...row("2026-11-24", 200, 2, "cursor"), source: "cursor_events" }
    const legacy = { ...row("2026-11-23", 100, 1, "cursor"), source: "cursor_billing" }
    const summary = summarizeUsageHistory([billing, estimate, legacy], now)
    expect(summary.today).toEqual({ cost: 0, tokens: 400, costKnown: true, hasEstimatedCost: false, costIncomplete: false })
    expect(summary.days7.hasEstimatedCost).toBe(true)
    expect(summary.days7.cost).toBe(3)
    expect(summary.providers[0]?.hasEstimatedCost).toBe(true)
    expect(summarizeUsageHistory([legacy], now).lifetime.hasEstimatedCost).toBe(true)
  })

  it("has no lifetime start date without retained rows", () => {
    const summary = summarizeUsageHistory([], now)
    expect(summary.lifetime).toEqual({
      cost: 0,
      tokens: 0,
      costKnown: false,
      hasEstimatedCost: false,
      costIncomplete: false,
      sinceDayKey: null,
    })
    expect(summary.providers).toEqual([])
  })

  it("marks cost unknown (not $0) when no row records cost", () => {
    const summary = summarizeUsageHistory([row("2026-11-25", 400, null)], now)
    expect(summary.today).toEqual({ cost: 0, tokens: 400, costKnown: false, hasEstimatedCost: false, costIncomplete: true })
    expect(summary.providers[0]?.costKnown).toBe(false)
    expect(summary.providers[0]?.costIncomplete).toBe(true)
    expect(summary.providers[0]?.today.costKnown).toBe(false)
  })
})
