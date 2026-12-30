import { expect, it } from "vitest"
import { historySources, scopedHistoryRows } from "@/lib/history-scope"
import type { UsageDailyRow } from "@/lib/usage-daily"

it("retains retired sources, chooses the latest name, and filters without changing stored rows", () => {
  const row = (instanceId: string, displayName: string, ingestedAtMs: number, totalTokens: number): UsageDailyRow => ({
    instanceId, displayName, ingestedAtMs, totalTokens, dayKey: "2026-12-28",
    inputTokens: null, outputTokens: null, costUsd: null, source: "local_logs",
  })
  const rows = [row("codex", "Home", 3, 20), row("codex:old", "Renamed", 2, 30),
    row("codex:old", "Old Email", 1, 40), row("claude", "Claude", 4, 10)]
  const sources = historySources(rows, false)
  expect(sources.find(source => source.id === "codex:old")?.name).toMatch(/^Codex Account \d$/)
  expect(historySources(rows, true).find(source => source.id === "codex:old")?.name).toBe("Renamed")
  expect(scopedHistoryRows(rows, sources, null).map(row => row.totalTokens)).toEqual([20, 30, 40, 10])
  expect(scopedHistoryRows(rows, sources, new Set(["codex"])).map(row => row.totalTokens)).toEqual([20])
  expect(rows[2].displayName).toBe("Old Email")
})
