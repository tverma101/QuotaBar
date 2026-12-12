import { describe, expect, it } from "vitest"
import { resolveWidgetData } from "@/lib/widget-data"
import type { MetricLine } from "@/lib/plugin-types"

const NOW = Date.parse("2026-02-03T11:29:00")

function progressLine(resetsAt: string): MetricLine {
  return {
    type: "progress",
    label: "Session",
    used: 25,
    limit: 100,
    format: { kind: "percent" },
    resetsAt,
    periodDurationMs: 5 * 60 * 60 * 1000,
  }
}

describe("resolveWidgetData reset label", () => {
  it("formats the absolute reset label instead of showing the raw ISO timestamp", () => {
    const resetsAt = new Date(NOW + 2 * 60 * 60 * 1000).toISOString()
    const data = resolveWidgetData({
      metricId: "claude:Session",
      displayName: "Claude",
      line: progressLine(resetsAt),
      displayMode: "used",
      resetTimerDisplayMode: "absolute",
      timeFormatMode: "24h",
      nowMs: NOW,
    })
    expect(data?.textSecondary).not.toContain("T")
    expect(data?.textSecondary).toMatch(/^Resets /)
    expect(data?.textSecondary).not.toContain(resetsAt)
  })

  it("keeps the relative reset label in relative mode", () => {
    const resetsAt = new Date(NOW + 2 * 60 * 60 * 1000).toISOString()
    const data = resolveWidgetData({
      metricId: "claude:Session",
      displayName: "Claude",
      line: progressLine(resetsAt),
      displayMode: "used",
      resetTimerDisplayMode: "relative",
      nowMs: NOW,
    })
    expect(data?.textSecondary).toContain("Resets in")
  })
})
