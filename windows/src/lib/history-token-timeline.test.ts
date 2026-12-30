import { formatCompactMoney } from "@/lib/locale-format"
import { describe, expect, it } from "vitest"
import type { UsageDailyRow } from "@/lib/usage-daily"
import {
  buildTokenTimeline,
  indexTokenTimeline,
  selectedUsageRows,
  tokenTimelineFromIndex,
  isSaturatedTokenCount,
  timelineDayKey,
  tokenTimelineSpan,
} from "./history-token-timeline"

const now = new Date(2026, 11, 11)
const row = (
  instanceId: string,
  dayKey: string,
  totalTokens: number,
  extra: Partial<UsageDailyRow> = {},
): UsageDailyRow => ({
  instanceId, dayKey, totalTokens, displayName: instanceId, source: "fixture",
  inputTokens: null, outputTokens: null, costUsd: null, ingestedAtMs: 0,
  ...extra,
})

describe("token timeline", () => {
  const rows = [row("codex", "2026-08-01", 1000), row("codex", "2026-12-05", 12),
    row("codex:another", "2026-12-11", 25), row("muse", "2026-11-12", 8), row("muse", "2026-12-11", 10),
    row("muse", "2026-12-12", 300), row("invalid", "2026-11-31", 100)]

  it("fills the exact local 30-day window and groups accounts with their provider", () => {
    const timeline = buildTokenTimeline(rows, now, "30 Days")
    expect(timeline.weekly).toBe(false)
    expect(timeline.buckets).toHaveLength(30)
    expect(timelineDayKey(timeline.buckets[0].date)).toBe("2026-11-12")
    expect([...timeline.buckets.at(-1)!.values]).toEqual([["codex", 25], ["muse", 10]])
    expect(timeline.providers.map(provider => provider.id)).toEqual(["codex", "muse"])
    expect(timeline.providers.map(provider => provider.tokens)).toEqual([37, 18])
  })

  it("sums full seven-day buckets through today for long histories", () => {
    const timeline = buildTokenTimeline(rows, now, "All Time")
    expect(timeline.weekly).toBe(true)
    const latest = timeline.buckets.at(-1)!
    expect(timelineDayKey(latest.date)).toBe("2026-12-05")
    expect(timelineDayKey(latest.end)).toBe("2026-12-11")
    expect([...latest.values]).toEqual([["codex", 37], ["muse", 10]])
    const total = timeline.buckets.flatMap(bucket => [...bucket.values.values()]).reduce((a, b) => a + b, 0)
    expect(total).toBe(1055)
    expect(timeline.totalTokens).toBe(1055)
  })

  it("keeps bucket sums equal to the range totals for every range", () => {
    for (const range of ["30 Days", "90 Days", "All Time"] as const) {
      const timeline = buildTokenTimeline(rows, now, range)
      const byProvider = new Map<string, number>()
      for (const bucket of timeline.buckets) {
        for (const [id, tokens] of bucket.values) byProvider.set(id, (byProvider.get(id) ?? 0) + tokens)
      }
      expect([...byProvider.values()].reduce((a, b) => a + b, 0)).toBe(timeline.totalTokens)
      for (const provider of timeline.providers) expect(byProvider.get(provider.id)).toBe(provider.tokens)
      const span = tokenTimelineSpan(timeline, null)
      expect(span.totalTokens).toBe(timeline.totalTokens)
      expect(span.entries.reduce((sum, entry) => sum + entry.tokens, 0)).toBe(timeline.totalTokens)
      expect(span.entries.map(entry => entry.id)).toEqual(timeline.providers.map(provider => provider.id))
    }
  })

  it("uses weekly buckets for All Time only once the span reaches 90 days", () => {
    const ninetyDays = [row("muse", "2026-09-13", 10), row("muse", "2026-12-11", 20)]
    const eightyNineDays = [row("muse", "2026-09-14", 10), row("muse", "2026-12-11", 20)]
    expect(buildTokenTimeline(ninetyDays, now, "All Time").weekly).toBe(true)
    expect(buildTokenTimeline(eightyNineDays, now, "All Time").weekly).toBe(false)
    expect(buildTokenTimeline(ninetyDays, now, "90 Days").weekly).toBe(false)
    expect(buildTokenTimeline(ninetyDays, now, "90 Days").buckets).toHaveLength(90)
  })

  it("ranks span entries by the tokens inside that span", () => {
    const data = [
      row("codex", "2026-12-11", 100),
      row("muse", "2026-12-11", 300),
      row("codex", "2026-12-10", 500),
      row("muse", "2026-12-10", 1),
    ]
    const timeline = buildTokenTimeline(data, now, "30 Days")
    expect(tokenTimelineSpan(timeline, null).entries.map(entry => entry.id)).toEqual(["codex", "muse"])
    const today = tokenTimelineSpan(timeline, timeline.buckets.length - 1)
    expect(today.entries.map(entry => entry.id)).toEqual(["muse", "codex"])
    expect(today.entries[0].percent).toBeCloseTo(0.75)
    expect(today.totalTokens).toBe(400)
  })

  it("marks saturated counts as lower bounds in buckets, providers, and spans", () => {
    const data = [
      row("muse", "2026-12-11", 2_147_483_647),
      row("codex", "2026-12-11", 50, { tokenCountSaturated: true }),
      row("grok", "2026-12-11", 25),
      row("grok", "2026-12-10", 25),
    ]
    const timeline = buildTokenTimeline(data, now, "30 Days")
    const today = timeline.buckets.at(-1)!
    expect(today.saturated.has("muse")).toBe(true)
    expect(today.saturated.has("codex")).toBe(true)
    expect(today.saturated.has("grok")).toBe(false)
    expect(timeline.providers.find(provider => provider.id === "muse")?.saturated).toBe(true)
    expect(timeline.saturated).toBe(true)
    const todaySpan = tokenTimelineSpan(timeline, timeline.buckets.length - 1)
    expect(todaySpan.saturated).toBe(true)
    expect(todaySpan.entries.find(entry => entry.id === "grok")?.saturated).toBe(false)
    expect(todaySpan.entries.find(entry => entry.id === "codex")?.saturated).toBe(true)
    const yesterdaySpan = tokenTimelineSpan(timeline, timeline.buckets.length - 2)
    expect(yesterdaySpan.saturated).toBe(false)
  })

  it("recognizes exact saturation ceilings without flagging larger ordinary counts", () => {
    expect(isSaturatedTokenCount(2_147_483_647)).toBe(true)
    expect(isSaturatedTokenCount(2_500_000_000)).toBe(false)
    expect(isSaturatedTokenCount(100)).toBe(false)
    expect(isSaturatedTokenCount(Number.MAX_SAFE_INTEGER)).toBe(true)
  })

  it("sums known cost and flags spans whose cost is incomplete", () => {
    const data = [
      row("muse", "2026-12-11", 100, { costUsd: 1.5 }),
      row("codex", "2026-12-11", 50, { costUsd: 2.25 }),
      row("muse", "2026-12-10", 100, { costUsd: 3 }),
      row("codex", "2026-12-10", 50),
    ]
    const timeline = buildTokenTimeline(data, now, "30 Days")
    const todaySpan = tokenTimelineSpan(timeline, timeline.buckets.length - 1)
    expect(todaySpan.costUsd).toBe(3.75)
    expect(todaySpan.costIsLowerBound).toBe(false)
    const yesterdaySpan = tokenTimelineSpan(timeline, timeline.buckets.length - 2)
    expect(yesterdaySpan.costUsd).toBe(3)
    expect(yesterdaySpan.costIsLowerBound).toBe(true)
    expect(timeline.costUsd).toBe(6.75)
    expect(timeline.costIsLowerBound).toBe(true)
  })

  it("reports no cost for spans with no recorded cost", () => {
    const timeline = buildTokenTimeline([row("muse", "2026-12-11", 10)], now, "30 Days")
    expect(timeline.costUsd).toBeNull()
    expect(tokenTimelineSpan(timeline, null).costUsd).toBeNull()
  })

  it("builds empty ranges with zeroed buckets and no providers", () => {
    const thirty = buildTokenTimeline([], now, "30 Days")
    expect(thirty.buckets).toHaveLength(30)
    expect(thirty.providers).toEqual([])
    expect(thirty.totalTokens).toBe(0)
    expect(thirty.costUsd).toBeNull()
    expect(thirty.firstUsageDayKey).toBeNull()
    const all = buildTokenTimeline([], now, "All Time")
    expect(all.weekly).toBe(false)
    expect(all.buckets).toHaveLength(1)
    expect(all.providers).toEqual([])
  })

  it("tracks the earliest usage day for the Since caption", () => {
    const timeline = buildTokenTimeline(rows, now, "30 Days")
    expect(timeline.firstUsageDayKey).toBe("2026-08-01")
    expect(buildTokenTimeline(rows, now, "All Time").firstUsageDayKey).toBe("2026-08-01")
  })

  it("splits known cost per provider and flags incomplete providers", () => {
    const data = [
      row("muse", "2026-12-11", 100, { costUsd: 1.5 }),
      row("codex", "2026-12-11", 50, { costUsd: 2.25 }),
      row("muse", "2026-12-10", 100, { costUsd: 3 }),
      row("codex", "2026-12-10", 50),
    ]
    const timeline = buildTokenTimeline(data, now, "30 Days")
    const today = timeline.buckets.at(-1)!
    expect(today.costValues.get("muse")).toBe(1.5)
    expect(today.costValues.get("codex")).toBe(2.25)
    expect(today.costIncomplete.has("muse")).toBe(false)
    expect(today.costIncomplete.has("codex")).toBe(false)
    const yesterday = timeline.buckets.at(-2)!
    expect(yesterday.costValues.get("muse")).toBe(3)
    expect(yesterday.costValues.has("codex")).toBe(false)
    // Codex recorded tokens without a cost that day: its cost is incomplete.
    expect(yesterday.costIncomplete.has("codex")).toBe(true)
    const codex = timeline.providers.find((provider) => provider.id === "codex")!
    expect(codex.costUsd).toBe(2.25)
    expect(codex.costIsLowerBound).toBe(true)
    const muse = timeline.providers.find((provider) => provider.id === "muse")!
    expect(muse.costUsd).toBe(4.5)
    expect(muse.costIsLowerBound).toBe(false)
  })

  it("ranks cost spans by dollars and shows token spans by tokens", () => {
    const data = [
      row("muse", "2026-12-11", 300, { costUsd: 1 }),
      row("codex", "2026-12-11", 100, { costUsd: 10 }),
    ]
    const timeline = buildTokenTimeline(data, now, "30 Days")
    const byTokens = tokenTimelineSpan(timeline, timeline.buckets.length - 1, "tokens")
    expect(byTokens.entries.map((entry) => entry.id)).toEqual(["muse", "codex"])
    expect(byTokens.entries[0].percent).toBeCloseTo(0.75)
    const byCost = tokenTimelineSpan(timeline, timeline.buckets.length - 1, "cost")
    expect(byCost.entries.map((entry) => entry.id)).toEqual(["codex", "muse"])
    expect(byCost.entries[0].percent).toBeCloseTo(10 / 11)
    expect(byCost.entries[0].costUsd).toBe(10)
    expect(byCost.costUsd).toBe(11)
    expect(tokenTimelineSpan(timeline, null, "cost").entries.map((entry) => entry.id)).toEqual(["codex", "muse"])
  })

  it("preserves unpriced saturated tokens in the selected-cost span total", () => {
    const timeline = buildTokenTimeline([
      row("cursor", "2026-12-11", 5, { costUsd: 0.25 }),
      row("codex", "2026-12-11", 25, { tokenCountSaturated: true }),
    ], now, "30 Days")
    for (const index of [null, timeline.buckets.length - 1]) {
      const span = tokenTimelineSpan(timeline, index, "cost")
      expect(span.entries.map(entry => entry.id)).toEqual(["cursor"])
      expect(span.totalTokens).toBe(30)
      expect(span.costUsd).toBe(0.25)
      expect(span.saturated).toBe(true)
    }
  })

  it("includes cost-only days in cost spans without inventing tokens", () => {
    const timeline = buildTokenTimeline([row("muse", "2026-12-11", 0, { costUsd: 4 })], now, "30 Days")
    expect(timeline.totalTokens).toBe(0)
    expect(timeline.costUsd).toBe(4)
    expect(timeline.providers).toHaveLength(1)
    expect(timeline.providers[0].tokens).toBe(0)
    expect(tokenTimelineSpan(timeline, null, "tokens").entries).toEqual([])
    expect(tokenTimelineSpan(timeline, null, "cost").entries.map((entry) => entry.id)).toEqual(["muse"])
    expect(timeline.firstUsageDayKey).toBe("2026-12-11")
  })

  it("flags same-day account sums that cross the safe-integer ceiling", () => {
    const big = 6_000_000_000_000_000
    const data = [row("codex:a", "2026-12-11", big), row("codex:b", "2026-12-11", big)]
    expect(isSaturatedTokenCount(big)).toBe(false)
    const timeline = buildTokenTimeline(data, now, "30 Days")
    const today = timeline.buckets.at(-1)!
    expect(today.saturated.has("codex")).toBe(true)
    expect(timeline.providers.find((provider) => provider.id === "codex")?.saturated).toBe(true)
    expect(timeline.saturated).toBe(true)
    expect(tokenTimelineSpan(timeline, timeline.buckets.length - 1).saturated).toBe(true)
    expect(tokenTimelineSpan(timeline, timeline.buckets.length - 1).entries[0].saturated).toBe(true)
  })

  it("flags range totals that cross the safe-integer ceiling across days", () => {
    const big = 6_000_000_000_000_000
    const data = [row("codex", "2026-12-10", big), row("codex", "2026-12-11", big)]
    const timeline = buildTokenTimeline(data, now, "30 Days")
    // Each daily bucket on its own is an ordinary count.
    expect(timeline.buckets.at(-1)!.saturated.size).toBe(0)
    expect(timeline.providers[0].saturated).toBe(true)
    expect(timeline.saturated).toBe(true)
    const span = tokenTimelineSpan(timeline, null)
    expect(span.saturated).toBe(true)
    expect(span.entries[0].saturated).toBe(true)
  })

  it("flags weekly bucket sums that cross the safe-integer ceiling", () => {
    const big = 6_000_000_000_000_000
    const data = [
      row("codex", "2026-08-01", 1),
      row("codex", "2026-12-10", big),
      row("codex", "2026-12-11", big),
    ]
    const timeline = buildTokenTimeline(data, now, "All Time")
    expect(timeline.weekly).toBe(true)
    expect(timeline.buckets.at(-1)!.saturated.has("codex")).toBe(true)
  })

  it("formats compact money", () => {
    expect(formatCompactMoney(0)).toBe("$0.00")
    expect(formatCompactMoney(3.5)).toBe("$3.50")
    expect(formatCompactMoney(999.99)).toBe("$999.99")
    expect(formatCompactMoney(1000)).toBe("$1K")
    expect(formatCompactMoney(34_500)).toBe("$34.5K")
    expect(formatCompactMoney(1_200_000)).toBe("$1.2M")
  })
})

it("uses the chart's actual calendar dates for every selection, including a short first week", () => {
  const data = [0, 1, 6, 7, 29, 30, 89, 90, 91].map((offset, i) =>
    row(i % 2 ? "codex" : "codex:work", timelineDayKey(new Date(2026, 11, 11 - offset)), i + 1,
      { costUsd: i === 1 ? null : i, costIncomplete: i === 0 }))
  data.push(row("invalid", "2026-02-30", 500), row("future", "2026-12-12", 500))
  const index = indexTokenTimeline(data, now)
  for (const range of ["30 Days", "90 Days", "All Time"] as const) {
    const timeline = tokenTimelineFromIndex(index, range)
    const selected = selectedUsageRows(index, range, null)
    expect(selected.reduce((n, row) => n + row.totalTokens!, 0)).toBe(timeline.totalTokens)
    expect(timeline.costIsLowerBound).toBe(true)
    for (const bucket of timeline.buckets) {
      const rows = selectedUsageRows(index, range, bucket)
      expect(rows.reduce((n, row) => n + row.totalTokens!, 0)).toBe(bucket.values.get("codex") ?? 0)
      expect(rows.reduce((n, row) => n + (row.costUsd ?? 0), 0)).toBe(bucket.costUsd ?? 0)
      expect(bucket.costIsLowerBound).toBe(rows.some(row => row.costIncomplete || row.costUsd == null))
    }
  }
})

it("tracks differing Antigravity observations independently of token saturation and cost lower bounds", () => {
  const timeline = buildTokenTimeline([
    row("antigravity", "2026-12-11", 255, { source:"antigravity_legacy_overlap", costUsd:0.12 }),
    row("claude", "2026-12-11", 50, { costUsd:1 }),
  ], now, "All Time")
  const span = tokenTimelineSpan(timeline, null)
  expect(span.totalTokens).toBe(305)
  expect(span.historyOverlap).toBe(true)
  expect(span.saturated).toBe(false)
  expect(span.costIsLowerBound).toBe(false)
  expect(span.entries.find(e => e.id === "antigravity")?.historyOverlap).toBe(true)
  expect(span.entries.find(e => e.id === "claude")?.historyOverlap).toBeUndefined()
  expect(tokenTimelineSpan(timeline, timeline.buckets.length - 1).historyOverlap).toBe(true)
})

it("includes known zero cost and preserves unpriced saturated token totals in a cost span", () => {
  const timeline = buildTokenTimeline([
    row("cursor", "2026-12-11", 0, { costUsd: 0, source: "cursor_billing_csv" }),
    row("codex", "2026-12-11", 25, { tokenCountSaturated: true }),
  ], now, "30 Days")
  for (const index of [null, timeline.buckets.length - 1]) {
    const span = tokenTimelineSpan(timeline, index, "cost")
    expect(span.entries.map(entry => [entry.id, entry.costUsd])).toEqual([["cursor", 0]])
    expect(span.totalTokens).toBe(25)
    expect(span.saturated).toBe(true)
    expect(span.costUsd).toBe(0)
  }
})
