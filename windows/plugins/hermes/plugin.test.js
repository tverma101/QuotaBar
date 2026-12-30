// @vitest-environment node
import { DatabaseSync } from "node:sqlite"
import { expect, it } from "vitest"
import { makeCtx, withHistoryMemo } from "../test-helpers.js"
import "./plugin.js"

const probe = globalThis.__openusage_plugin.probe

function fixture(path = "C:\\Hermes Data/state.db") {
  const ctx = makeCtx()
  const db = new DatabaseSync(":memory:")
  ctx.nowIso = new Date(2026, 1, 4, 12).toISOString()
  ctx.host.env.get.mockImplementation(name => name === "HERMES_HOME" ? "C:\\Hermes Data" : null)
  ctx.host.fs.writeText(path, "")
  ctx.host.sqlite.query.mockImplementation((file, sql) => {
    expect(file).toBe(path)
    return JSON.stringify(db.prepare(sql).all())
  })
  db.exec(`CREATE TABLE sessions (
    id TEXT PRIMARY KEY, started_at, ended_at, billing_provider, billing_base_url, model,
    input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens,
    estimated_cost_usd, api_call_count
  )`)
  return { ctx, db }
}

it.each([
  ["D:/Redirected", "D:/Redirected/hermes/state.db"],
  [null, "~/AppData/Local/hermes/state.db"],
  ["D:/Redirected", "~/.hermes/state.db"],
])("finds the Windows database with Local AppData %s at %s", (local, path) => {
  const { ctx, db } = fixture(path)
  ctx.app.platform = "windows"
  ctx.host.env.get.mockImplementation(name => name === "LOCALAPPDATA" ? local : null)
  if (!path.startsWith("~/.hermes")) ctx.host.fs.writeText("~/.hermes/state.db", "")
  expect(probe(ctx).lines).toEqual([expect.objectContaining({ label: "Status", text: "No Data" })])
  db.close()
})

it("reads calendar periods, excludes gateway billing, and preserves missing estimates and active writes", () => {
  const { ctx, db } = fixture()
  const insert = db.prepare("INSERT INTO sessions VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1)")
  const on = day => new Date(2026, 1, day, 9).getTime() / 1000
  insert.run("today", on(4), on(4) + 1, null, null, "A", 11, 2, 3, 4, 5, 1)
  insert.run("ongoing", on(3), null, null, null, "B", 6, 0, 0, 0, 0, 0)
  insert.run("month", on(1), on(1) + 1, null, null, "C", 10, 0, 0, 0, 0, 2)
  insert.run("go", on(4), null, "  OPENCODE-GO  ", null, "D", 100, 0, 0, 0, 0, 1)
  insert.run("zen", on(4), null, null, "https://opencode.ai/zen", "D", 100, 0, 0, 0, 0, 1)
  const { lines } = probe(ctx)
  expect(lines.map(line => line.label)).toEqual(["Today", "This Week", "This Month", "Usage Trend"])
  expect(lines.slice(0, 3).map(line => line.value)).toEqual(["~$1.00 · 20 tokens", "~26 tokens", "~36 tokens"])
  expect(lines[1].modelBreakdown).toEqual([
    expect.objectContaining({ model: "A", tokens: 20, costUsd: 1 }),
    expect.objectContaining({ model: "B", tokens: 6, costUsd: undefined }),
  ])
  expect(ctx.host.usageDaily.ingest).toHaveBeenCalledWith({
    displayName: "Hermes",
    daily: [
      { date: "2026-02-01", totalTokens: 10, totalCost: 2 },
      { date: "2026-02-03", totalTokens: 6, totalCost: null },
      { date: "2026-02-04", totalTokens: 20, totalCost: 1 },
    ],
  })
  db.close()
})

it("uses the optional model table without counting its rows again in totals", () => {
  const { ctx, db } = fixture()
  const on = new Date(2026, 1, 4, 9).getTime() / 1000
  db.exec(`INSERT INTO sessions VALUES ('s', ${on}, ${on}+1, NULL, NULL, 'Main', 40, 0, 0, 0, 0, 4, 1);
    CREATE TABLE session_model_usage (session_id, model, input_tokens, output_tokens, cache_read_tokens,
      cache_write_tokens, reasoning_tokens, estimated_cost_usd);
    INSERT INTO session_model_usage VALUES ('s','Tool',30,0,0,0,0,3), ('s','Main',10,0,0,0,0,1);`)
  const { lines } = probe(ctx)
  expect(lines[0].value).toBe("~$4.00 · 40 tokens")
  expect(lines[0].modelBreakdown.map(row => [row.model, row.tokens])).toEqual([["Tool", 30], ["Main", 10]])
  db.close()
})

it("does not publish partial totals for corrupt accounting", () => {
  const { ctx, db } = fixture()
  const on = new Date(2026, 1, 4, 9).getTime() / 1000
  db.exec(`INSERT INTO sessions VALUES ('s', ${on}, NULL, NULL, NULL, 'Main', 'bad', 1, 0, 0, 0, 1, 1)`)
  expect(() => probe(ctx)).toThrow("Hermes usage history could not be read.")
  expect(ctx.host.usageDaily.ingest).not.toHaveBeenCalled()
  db.close()
})

it("reuses history while the database is unchanged", () => {
  const { ctx, db } = fixture()
  const memo = withHistoryMemo(ctx)
  const at = new Date(2026, 1, 4, 9).getTime() / 1000
  db.prepare("INSERT INTO sessions VALUES ('a', ?, ?, NULL, NULL, 'A', 10, 0, 0, 0, 0, 1, 1)").run(at, at + 1)
  const first = probe(ctx)
  const reads = ctx.host.sqlite.query.mock.calls.length
  expect(probe(ctx)).toEqual(first)
  expect(ctx.host.sqlite.query).toHaveBeenCalledTimes(reads)
  db.exec("UPDATE sessions SET input_tokens = 20")
  memo.stamp = "two"
  expect(probe(ctx).lines[0].value).toBe("~$1.00 · 20 tokens")
})

it("emits a partial billion-token Today summary before model-level rows arrive", () => {
  const { ctx, db } = fixture()
  const on = new Date(2026, 1, 4, 9).getTime() / 1000
  db.exec(`INSERT INTO sessions VALUES ('s', ${on}, NULL, NULL, NULL, 'Main', 1200000000, 0, 0, 0, 0, NULL, 1);
    CREATE TABLE session_model_usage (session_id, model, input_tokens, output_tokens, cache_read_tokens,
      cache_write_tokens, reasoning_tokens, estimated_cost_usd);`)
  expect(probe(ctx).lines[0]).toMatchObject({ label: "Today", value: "~1.2B tokens", modelBreakdown: [] })
  db.close()
})

it("refuses extra accounts before reading machine-local history", () => {
  const ctx = makeCtx()
  ctx.account = { instanceId: "hermes:work", baseProviderId: "hermes" }
  expect(() => probe(ctx)).toThrow(/Extra Hermes accounts/)
  expect(ctx.host.usageDaily.ingest).not.toHaveBeenCalled()
  expect(ctx.host.sqlite.query).not.toHaveBeenCalled()
})
