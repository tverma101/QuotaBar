import { describe, expect, it } from "vitest"
import type { UsageDailyRow } from "@/lib/usage-daily"
import { summarizeUsageHistory, formatCompactTokens, conservativeTokenDisplayValue } from "@/lib/usage-history-summary"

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
    expect(summary.today).toEqual({ cost: 0, tokens: 400, costKnown: true, hasEstimatedCost: false, costIncomplete: false, tokensLowerBound: true })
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

  it("retains the native i32 saturation sentinel through periods and account folds", () => {
    const summary = summarizeUsageHistory([
      row("2026-11-25", 2_147_483_647, 120),
      row("2026-11-25", 50, 5, "claude:work"),
      row("2026-11-24", 100, 1),
    ], now)
    expect(summary.today).toEqual({ cost: 125, tokens: 2_147_483_697, costKnown: true, hasEstimatedCost: true, costIncomplete: true, tokensLowerBound: true })
    expect(summary.days7.tokensLowerBound).toBe(true)
    expect(summary.days30.tokensLowerBound).toBe(true)
    expect(summary.lifetime.tokensLowerBound).toBe(true)
    const family = summary.providers[0]!
    expect(family.tokensLowerBound).toBe(true)
    expect(family.today.costIncomplete).toBe(true)
    expect(family.accounts.find(account => account.instanceId === "claude")?.tokensLowerBound).toBe(true)
    expect(family.accounts.find(account => account.instanceId === "claude:work")?.tokensLowerBound).toBeUndefined()
  })

  it("honors explicit saturation without turning measured zero into missing cost", () => {
    const summary = summarizeUsageHistory([
      { ...row("2026-11-25", 42, 0), tokenCountSaturated: true },
      row("2026-11-25", 0, 0, "codex"),
    ], now)
    const flagged = summary.providers.find(provider => provider.instanceId === "claude")!
    expect(flagged.today).toEqual({ cost: 0, tokens: 42, costKnown: true, hasEstimatedCost: true, costIncomplete: true, tokensLowerBound: true })
    const zero = summary.providers.find(provider => provider.instanceId === "codex")!
    expect(zero.today).toEqual({ cost: 0, tokens: 0, costKnown: true, hasEstimatedCost: true, costIncomplete: false })
  })

  it("does not treat an ordinary sum equal to i32::MAX as scanner saturation", () => {
    const summary = summarizeUsageHistory([
      row("2026-11-25", 2_000_000_000, 2),
      row("2026-11-25", 147_483_647, 1, "claude:work"),
    ], now)
    expect(summary.today).toEqual({ cost: 3, tokens: 2_147_483_647, costKnown: true, hasEstimatedCost: true, costIncomplete: false })
    expect(summary.providers[0]?.tokensLowerBound).toBeUndefined()
    expect(summary.providers[0]?.costIncomplete).toBe(false)
    const large = summarizeUsageHistory([row("2026-11-25", 2_500_000_000, 3)], now)
    expect(large.today).toEqual({ cost: 3, tokens: 2_500_000_000, costKnown: true, hasEstimatedCost: true, costIncomplete: false })
  })

  it("propagates the JSON precision ceiling when rows and accounts are combined", () => {
    const total = Number.MAX_SAFE_INTEGER
    const summary = summarizeUsageHistory([
      row("2026-11-25", total - 5, 2),
      row("2026-11-25", 5, 1, "claude:work"),
    ], now)
    expect(summary.today).toEqual({ cost: 3, tokens: total, costKnown: true, hasEstimatedCost: true, costIncomplete: true, tokensLowerBound: true })
    expect(summary.providers[0]?.tokensLowerBound).toBe(true)
    expect(summary.providers[0]?.today.tokensLowerBound).toBe(true)
    expect(summary.providers[0]?.accounts.every(account => account.tokensLowerBound === undefined)).toBe(true)
    const oversized = summarizeUsageHistory([row("2026-11-25", total + 1, 0)], now)
    expect(oversized.today).toEqual({ cost: 0, tokens: total + 1, costKnown: true, hasEstimatedCost: true, costIncomplete: true, tokensLowerBound: true })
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
  expect(summary.lifetime).toEqual({ cost: 3, tokens: 30, costKnown: true, hasEstimatedCost: true, costIncomplete: false, sinceDayKey: "2024-02-29" })
  expect(summary.days7).toEqual({ cost: 2, tokens: 20, costKnown: true, hasEstimatedCost: true, costIncomplete: false })
  expect(summary.days30).toEqual(summary.days7)
})

it("keeps overlap uncertainty separate from missing or lower-bound cost", () => {
  const summary = summarizeUsageHistory([
    {...row("2026-11-25", 255, 0.12, "antigravity"), source: "antigravity_legacy_overlap"},
    row("2026-11-25", 50, 1, "claude"),
  ], new Date(2026, 10, 25, 13))
  expect(summary.today).toEqual({cost:1.12, tokens:305, costKnown:true, hasEstimatedCost:true, costIncomplete:false, historyOverlap:true})
  expect(summary.providers.find(p => p.instanceId === "antigravity")?.historyOverlap).toBe(true)
  expect(summary.providers.find(p => p.instanceId === "claude")?.historyOverlap).toBeUndefined()
})

it.each([[0,"0"],[999999,"999.9K"],[1049999,"1M"],[1050000,"1M"],[1099999,"1M"],[1999999,"1.9M"],[1099,"1K"],[1099999999,"1B"],[2147483647,"2.1B"]] as const)(
  "floors lower-bound compact token count %s rather than overstating the proven amount", (value,expected) => {
    expect(formatCompactTokens(value,true)).toBe(expected)
  },
)
it("retains nearest rounding for ordinary exact observations", () => {
  expect(formatCompactTokens(1099999)).toBe("1.1M")
})

it("conservatively clamps a projected unsafe lower-bound integer at the exact safe boundary", () => {
  expect(conservativeTokenDisplayValue(Number.MAX_SAFE_INTEGER + 4,true)).toBe(Number.MAX_SAFE_INTEGER)
  expect(conservativeTokenDisplayValue(0,true)).toBe(0)
  expect(conservativeTokenDisplayValue(1099999,false)).toBe(1099999)
})
