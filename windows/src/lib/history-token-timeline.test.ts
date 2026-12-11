import { describe, expect, it } from "vitest"
import type { UsageDailyRow } from "@/lib/usage-daily"
import { buildTokenTimeline, timelineDayKey } from "./history-token-timeline"

const now = new Date(2026, 11, 11)
const row = (instanceId: string, dayKey: string, totalTokens: number): UsageDailyRow => ({
  instanceId, dayKey, totalTokens, displayName: instanceId, source: "fixture",
  inputTokens: null, outputTokens: null, costUsd: null, ingestedAtMs: 0,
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
  })
})
