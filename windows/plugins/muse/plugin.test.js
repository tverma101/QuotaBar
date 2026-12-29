// @vitest-environment node
import { expect, it } from "vitest"
import { makeCtx } from "../test-helpers.js"
import "./plugin.js"

const probe = globalThis.__openusage_plugin.probe

it("shows daily and 30-day native totals with a model breakdown", () => {
  const ctx = makeCtx()
  ctx.nowIso = new Date(2026, 11, 11, 12).toISOString()
  ctx.host.muse = { history: () => JSON.stringify([
    { date: "2026-12-10", totalTokens: 50, models: { ember: 50 } },
    { date: "2026-12-11", totalTokens: 150, models: { ember: 120, Unattributed: 30 } },
  ]) }
  const { lines } = probe(ctx)
  expect(lines.map(row => row.label)).toEqual(["Today", "Yesterday", "Last 30 Days", "Usage Trend"])
  expect(lines.slice(0, 3).map(row => row.value)).toEqual(["150 tokens", "50 tokens", "200 tokens"])
  expect(lines[2].modelBreakdown.map(row => [row.model, row.tokens])).toEqual([["ember", 170], ["Unattributed", 30]])
  expect(ctx.host.usageDaily.ingest).toHaveBeenCalledOnce()
})

it("reports an unreadable history before publishing totals", () => {
  const ctx = makeCtx()
  ctx.host.muse = { history: () => "null" }
  expect(() => probe(ctx)).toThrow("Muse Code history could not be read")
  expect(ctx.host.usageDaily.ingest).not.toHaveBeenCalled()
})

it("refuses extra accounts before reading machine-local history", () => {
  const ctx = makeCtx()
  ctx.account = { instanceId: "muse:work", baseProviderId: "muse" }
  expect(() => probe(ctx)).toThrow(/Extra Muse Code accounts/)
  expect(ctx.host.usageDaily.ingest).not.toHaveBeenCalled()
})
