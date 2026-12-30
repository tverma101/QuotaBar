// @vitest-environment node
import { DatabaseSync } from "node:sqlite"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { makeCtx } from "../test-helpers.js"

const CRED_PATH = "/home/user/.config/manicode/credentials.json"

const DB_PATH = "/home/user/.config/freebuff-desktop/projects/sample/desktop-v2.db"

const loadPlugin = async () => {
  await import("./plugin.js")
  return globalThis.__openusage_plugin
}

function setEnv(ctx, envValues) {
  ctx.host.env.get.mockImplementation((name) =>
    Object.prototype.hasOwnProperty.call(envValues, name) ? envValues[name] : null
  )
}

function mockRequest(ctx, handler) {
  ctx.host.http.request.mockImplementation(handler)
}

function okJson(body) {
  return { status: 200, bodyText: JSON.stringify(body) }
}

/** A Desktop history database holding the given receipts. */
function mockDesktop(ctx, rows) {
  const db = new DatabaseSync(":memory:")
  db.exec(`CREATE TABLE threads (id TEXT PRIMARY KEY, harness_id TEXT);
    CREATE TABLE messages (thread_id TEXT, seq INTEGER, request_id TEXT, ts INTEGER, metrics_json TEXT, role TEXT);
    INSERT INTO threads VALUES ('thread', 'codebuff');`)
  const insert = db.prepare("INSERT INTO messages VALUES ('thread', ?, ?, ?, ?, 'assistant')")
  rows.forEach(({ id, stamp, ...usage }, seq) => insert.run(seq, id, stamp, JSON.stringify({ usage })))
  ctx.host.fs.writeText(DB_PATH, "")
  ctx.host.sqlite.query.mockImplementation((_path, sql) => JSON.stringify(db.prepare(sql).all()))
  return db
}

/** Execute the actual plugin SQL against a synthetic Desktop schema. */
function sqliteDesktop(ctx, { withValidUsage }) {
  const db = new DatabaseSync(":memory:")
  ctx.host.fs.writeText(DB_PATH, "")
  ctx.host.sqlite.query.mockImplementation((path, sql) => {
    expect(path).toBe(DB_PATH)
    return JSON.stringify(db.prepare(sql).all())
  })
  db.exec(`CREATE TABLE threads (id TEXT PRIMARY KEY, harness_id TEXT);
    CREATE TABLE messages (thread_id TEXT, seq INTEGER, request_id TEXT, ts INTEGER, metrics_json TEXT, role TEXT);
    CREATE TABLE auto_run_decision_receipts (thread_id TEXT, id TEXT, created_at INTEGER, manager_json TEXT);
    INSERT INTO threads VALUES ('thread', 'codebuff'), ('other', 'other');`)
  const stamp = new Date(2026, 1, 2, 10).getTime()
  const insertManager = db.prepare("INSERT INTO auto_run_decision_receipts VALUES (?, ?, ?, ?)")
  insertManager.run("thread", "malformed", stamp, "{not-json")
  if (withValidUsage) {
    db.prepare("INSERT INTO messages VALUES ('thread', 1, NULL, ?, ?, 'assistant')")
      .run(stamp, JSON.stringify({ usage: { inputTokens: 3, outputTokens: 1 } }))
    insertManager.run("thread", "valid", stamp, JSON.stringify({ harnessId: "codebuff", startedAt: stamp,
      usage: { inputTokens: 7, outputTokens: 2 } }))
    insertManager.run("thread", "wrong-harness", stamp, JSON.stringify({ harnessId: "other",
      usage: { inputTokens: 500, outputTokens: 2 } }))
    insertManager.run("other", "wrong-thread", stamp, "{not-json")
  }
  return db
}

/** Execute assistant receipts in a real SQLite Desktop DB, optionally without the manager table. */
function sqliteAssistantDesktop(ctx, rows, withManagerTable = true) {
  const db = sqliteDesktop(ctx, { withValidUsage: false })
  db.exec(withManagerTable ? "DELETE FROM auto_run_decision_receipts" : "DROP TABLE auto_run_decision_receipts")
  const insert = db.prepare("INSERT INTO messages VALUES ('thread', ?, NULL, ?, ?, 'assistant')")
  const stamp = new Date(2026, 1, 2, 10).getTime()
  rows.forEach((row, index) => insert.run(index + 1, row.stamp ?? stamp, row.metrics))
  return db
}

const oversizedMetrics = () => JSON.stringify({ usage: { inputTokens: 3, outputTokens: 1 }, padding: "x".repeat(65536) })

const value = (result, label) => result.lines.find((line) => line.label === label)?.value

describe("freebuff plugin", () => {
  beforeEach(() => {
    delete globalThis.__openusage_plugin
    vi.resetModules()
  })

  afterEach(() => {
    vi.restoreAllMocks()
  })

  const receipt = (id, stamp, inputTokens) => ({ id, stamp: Date.parse(stamp), inputTokens, outputTokens: 1 })

  it("shows Desktop tokens without any login or network request", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    ctx.nowIso = "2026-02-02T12:00:00.000Z"
    mockDesktop(ctx, [
      receipt("thread:1", "2026-02-02T10:00:00.000Z", 3),
      receipt("thread:2", "2026-01-20T10:00:00.000Z", 9),
    ])
    const result = (await loadPlugin()).probe(ctx)
    expect(value(result, "Today")).toBe("4 tokens")
    expect(value(result, "Last 30 Days")).toBe("14 tokens")
    expect(ctx.host.usageDaily.ingest).toHaveBeenCalledExactlyOnceWith({
      displayName: "Freebuff",
      daily: expect.arrayContaining([
        { date: "2026-02-02", totalTokens: 4 },
        { date: "2026-01-20", totalTokens: 10 },
      ]),
    })
    expect(result.warning).toBeUndefined()
    expect(result.lines.map((line) => line.label)).toEqual(["Today", "Last 30 Days"])
    expect(ctx.host.http.request).not.toHaveBeenCalled()
  })

  it("groups only recorded model IDs and never assigns unnamed usage to the last model", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    const now = new Date(2026, 1, 2, 12).toISOString()
    ctx.nowIso = now
    mockDesktop(ctx, [
      { ...receipt("a", now, 3), model: "vendor/flash" },
      { ...receipt("b", now, 5), model: "vendor/flash" },
      { ...receipt("c", now, 1), model: "__proto__" },
      receipt("d", now, 2),
    ])
    const result = (await loadPlugin()).probe(ctx)
    expect(value(result, "Today")).toBe("15 tokens")
    expect(result.lines[0].usage).toMatchObject({ tokens: 15, costUsd: null })
    expect(result.lines[0].modelBreakdown.map(row => [row.model, row.tokens])).toEqual([
      ["vendor/flash", 10], ["__proto__", 2],
    ])
    const day = ctx.host.usageDaily.ingest.mock.calls[0][0].daily[0]
    expect(day.totalTokens).toBe(15)
    expect(day.models["vendor/flash"].totalTokens).toBe(10)
    expect(day.models["__proto__"].totalTokens).toBe(2)
    expect(Object.keys(day.models)).toHaveLength(2)
  })

  it("keeps valid Desktop messages and manager receipts when one manager row is malformed", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    ctx.nowIso = new Date(2026, 1, 2, 12).toISOString()
    const db = sqliteDesktop(ctx, { withValidUsage: true })
    try {
      const result = (await loadPlugin()).probe(ctx)
      expect(value(result, "Today")).toBe("13 tokens")
      expect(value(result, "Last 30 Days")).toBe("13 tokens")
      expect(result.warning).toMatch(/history is incomplete/i)
      const reads = ctx.host.sqlite.query.mock.calls.length
      const cached = (await loadPlugin()).probe(ctx)
      expect(ctx.host.sqlite.query).toHaveBeenCalledTimes(reads)
      expect(value(cached, "Last 30 Days")).toBe("13 tokens")
      expect(cached.warning).toMatch(/history is incomplete/i)
      expect(ctx.host.http.request).not.toHaveBeenCalled()
    } finally {
      db.close()
    }
  })

  it("does not report zero tokens when the only local manager receipt is malformed", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    ctx.nowIso = new Date(2026, 1, 2, 12).toISOString()
    const db = sqliteDesktop(ctx, { withValidUsage: false })
    try {
      const plugin = await loadPlugin()
      expect(() => plugin.probe(ctx)).toThrow("could not be read")
      expect(ctx.host.http.request).not.toHaveBeenCalled()
    } finally {
      db.close()
    }
  })

  it("does not mark manager receipts older than the rolling window as current incomplete usage", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    ctx.nowIso = new Date(2026, 1, 2, 12).toISOString()
    const db = sqliteDesktop(ctx, { withValidUsage: true })
    try {
      db.prepare("UPDATE auto_run_decision_receipts SET created_at = ? WHERE id = 'malformed'")
        .run(new Date(2025, 11, 1, 10).getTime())
      const result = (await loadPlugin()).probe(ctx)
      expect(value(result, "Last 30 Days")).toBe("13 tokens")
      expect(result.warning).toBeUndefined()
    } finally {
      db.close()
    }
  })

  it("reads legacy Desktop databases without a manager receipt table", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    ctx.nowIso = new Date(2026, 1, 2, 12).toISOString()
    const db = sqliteDesktop(ctx, { withValidUsage: true })
    try {
      db.exec("DROP TABLE auto_run_decision_receipts")
      const result = (await loadPlugin()).probe(ctx)
      expect(value(result, "Today")).toBe("4 tokens")
      expect(result.warning).toBeUndefined()
    } finally {
      db.close()
    }
  })

  it("names Desktop turns after their thread's saved model", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    const now = new Date(2026, 1, 2, 12).toISOString()
    ctx.nowIso = now
    const db = mockDesktop(ctx, [receipt("a", now, 3), { ...receipt("b", now, 5), model: "vendor/recorded" }])
    db.exec(`ALTER TABLE threads ADD COLUMN model TEXT; ALTER TABLE threads ADD COLUMN world_snapshot TEXT;
      UPDATE threads SET model = '', world_snapshot = '{"model":"deepseek/deepseek-v4-flash"}';`)
    ;(await loadPlugin()).probe(ctx)
    const day = ctx.host.usageDaily.ingest.mock.calls[0][0].daily[0]
    expect(day.models["deepseek/deepseek-v4-flash"].totalTokens).toBe(4)
    expect(day.models["vendor/recorded"].totalTokens).toBe(6)
  })

  it("counts more than 10,000 Desktop turns and reuses unchanged databases", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    const now = new Date(2026, 1, 2, 12).getTime()
    ctx.nowIso = new Date(now).toISOString()
    const db = mockDesktop(ctx, [])
    db.exec(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 10001)
      INSERT INTO messages SELECT 'thread', i, NULL, ${now - 1000}, '{"usage":{"inputTokens":1,"outputTokens":1}}', 'assistant' FROM n`)
    db.prepare("INSERT INTO messages VALUES ('thread', 20000, NULL, ?, ?, 'assistant')")
      .run(now + 60_000, JSON.stringify({ usage: { inputTokens: 4, outputTokens: 1 } }))
    let stamp = "one"
    ctx.host.sqlite.stamp = vi.fn(() => stamp)
    const plugin = await loadPlugin()
    const tokens = result => result.lines.find(line => line.label === "Today").usage.tokens
    expect(tokens(plugin.probe(ctx))).toBe(20002)
    const reads = ctx.host.sqlite.query.mock.calls.length
    ctx.nowIso = new Date(now + 120_000).toISOString()
    expect(tokens(plugin.probe(ctx))).toBe(20007)
    expect(ctx.host.sqlite.query).toHaveBeenCalledTimes(reads)
    db.exec("DELETE FROM messages WHERE seq = 1")
    stamp = "two"
    expect(tokens(plugin.probe(ctx))).toBe(20005)
  })

  it("leaves out Desktop turns with inconsistent token counts", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    const now = new Date(2026, 1, 2, 12).toISOString()
    ctx.nowIso = now
    mockDesktop(ctx, [
      receipt("ok", now, 3),
      { ...receipt("total", now, 3), totalTokens: 99 },
      { ...receipt("cached", now, 3), cachedInputTokens: 4 },
      { ...receipt("text", now, "3") },
      { ...receipt("fraction", now, 1.5) },
    ])
    const result = (await loadPlugin()).probe(ctx)
    expect(value(result, "Today")).toBe("4 tokens")
    expect(result.warning).toMatch(/history is incomplete/i)
  })

  it.each([
    ["invalid JSON", () => "{not-json"],
    ["oversized JSON", oversizedMetrics],
    ["oversized whitespace", () => " ".repeat(65537)],
    ["string metrics root", () => JSON.stringify("not a metrics object")],
    ["array metrics root", () => "[]"],
    ["boolean metrics root", () => "false"],
    ["numeric metrics root", () => "123"],
    ["negative input count", () => JSON.stringify({ usage: { inputTokens: -1, outputTokens: 1 } })],
    ["missing output count", () => JSON.stringify({ usage: { inputTokens: 1 } })],
    ["non-object usage", () => JSON.stringify({ usage: "invalid" })],
    ["boolean input count", () => JSON.stringify({ usage: { inputTokens: true, outputTokens: 1 } })],
    ["string input count", () => JSON.stringify({ usage: { inputTokens: "3", outputTokens: 1 } })],
    ["fractional output count", () => JSON.stringify({ usage: { inputTokens: 3, outputTokens: 1.5 } })],
    ["integer outside safe range", () => '{"usage":{"inputTokens":9007199254740993,"outputTokens":1}}'],
    ["boolean optional cache count", () => JSON.stringify({ usage: { inputTokens: 3, outputTokens: 1, cachedInputTokens: false } })],
    ["inconsistent total", () => JSON.stringify({ usage: { inputTokens: 3, outputTokens: 1, totalTokens: 5 } })],
  ])("reports unreadable history rather than zero for assistant-only %s", async (_name, metrics) => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    ctx.nowIso = new Date(2026, 1, 2, 12).toISOString()
    const db = sqliteAssistantDesktop(ctx, [{ metrics: metrics() }], false)
    try {
      const plugin = await loadPlugin()
      expect(() => plugin.probe(ctx)).toThrow("could not be read")
      const reads = ctx.host.sqlite.query.mock.calls.length
      expect(() => plugin.probe(ctx)).toThrow("could not be read")
      expect(ctx.host.sqlite.query).toHaveBeenCalledTimes(reads)
      expect(ctx.host.http.request).not.toHaveBeenCalled()
    } finally {
      db.close()
    }
  })

  it.each([true, false])("keeps measured assistant siblings and cached warning with manager table %s", async (withManagerTable) => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    ctx.nowIso = new Date(2026, 1, 2, 12).toISOString()
    const db = sqliteAssistantDesktop(ctx, [
      { metrics: JSON.stringify({ usage: { inputTokens: 3, outputTokens: 1 } }) },
      { metrics: "{not-json" },
      { metrics: oversizedMetrics() },
      { metrics: JSON.stringify({ usage: { inputTokens: -1, outputTokens: 1 } }) },
      { metrics: JSON.stringify({ usage: { inputTokens: true, outputTokens: 1 } }) },
    ], withManagerTable)
    try {
      const plugin = await loadPlugin()
      const result = plugin.probe(ctx)
      expect(value(result, "Today")).toBe("4 tokens")
      expect(value(result, "Last 30 Days")).toBe("4 tokens")
      expect(result.warning).toMatch(/history is incomplete/i)
      const cache = JSON.parse(ctx.host.fs.readText(ctx.app.pluginDataDir + "/history-v1.json"))
      expect(cache.desktop.reduce((sum, receipt) => sum + (receipt.malformedMessages || 0), 0)).toBe(4)
      const reads = ctx.host.sqlite.query.mock.calls.length
      const cached = plugin.probe(ctx)
      expect(ctx.host.sqlite.query).toHaveBeenCalledTimes(reads)
      expect(value(cached, "Today")).toBe("4 tokens")
      expect(cached.warning).toMatch(/history is incomplete/i)
      expect(ctx.host.http.request).not.toHaveBeenCalled()
    } finally {
      db.close()
    }
  })

  it("refreshes a pre-fix cached assistant receipt inside the regular cooldown", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    ctx.nowIso = new Date(2026, 1, 2, 12).toISOString()
    const db = sqliteAssistantDesktop(ctx, [{ metrics: "{not-json" }], false)
    const cachePath = ctx.app.pluginDataDir + "/history-v1.json"
    ctx.host.fs.writeText(cachePath, JSON.stringify({ account: null, runs: {}, chats: {}, desktopFound: true,
      desktopAttempt: Date.parse(ctx.nowIso) - 1000,
      desktop: [{ id: "thread:1", stamp: new Date(2026, 1, 2, 10).getTime(), tokens: null, partial: true }],
    }))
    try {
      const plugin = await loadPlugin()
      expect(() => plugin.probe(ctx)).toThrow("could not be read")
      expect(ctx.host.sqlite.query).toHaveBeenCalled()
      const reads = ctx.host.sqlite.query.mock.calls.length
      expect(() => plugin.probe(ctx)).toThrow("could not be read")
      expect(ctx.host.sqlite.query).toHaveBeenCalledTimes(reads)
      expect(ctx.host.http.request).not.toHaveBeenCalled()
    } finally {
      db.close()
    }
  })

  it.each([
    [1, JSON.stringify({ usage: { inputTokens: true, outputTokens: 2 } }), 3],
    [2, "false", null],
  ])("rechecks prior desktop receipt schema %s that lost its original JSON type", async (version, metrics, tokens) => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    ctx.nowIso = new Date(2026, 1, 2, 12).toISOString()
    const db = sqliteAssistantDesktop(ctx, [{ metrics }], false)
    ctx.host.fs.writeText(ctx.app.pluginDataDir + "/history-v1.json", JSON.stringify({ account: null, runs: {}, chats: {}, desktopFound: true,
      desktopReceiptVersion: version, desktopAttempt: Date.parse(ctx.nowIso) - 1000,
      desktop: [{ id: "thread:1", stamp: new Date(2026, 1, 2, 10).getTime(), tokens, partial: tokens === null }],
    }))
    try {
      const plugin = await loadPlugin()
      expect(() => plugin.probe(ctx)).toThrow("could not be read")
      expect(ctx.host.sqlite.query).toHaveBeenCalled()
      expect(ctx.host.http.request).not.toHaveBeenCalled()
    } finally {
      db.close()
    }
  })

  it.each([null, 4])("preserves cached measurements and retry cooldown if migration read fails (%s)", async (tokens) => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    ctx.nowIso = new Date(2026, 1, 2, 12).toISOString()
    const cachePath = ctx.app.pluginDataDir + "/history-v1.json"
    ctx.host.fs.writeText(cachePath, JSON.stringify({ account: null, runs: {}, chats: {}, desktopFound: true,
      desktopAttempt: Date.parse(ctx.nowIso) - 1000,
      desktop: [{ id: "thread:1", stamp: new Date(2026, 1, 2, 10).getTime(), tokens, partial: tokens === null }],
    }))
    ctx.host.fs.writeText(DB_PATH, "")
    ctx.host.sqlite.query.mockImplementation(() => { throw new Error("synthetic locked database") })
    const plugin = await loadPlugin()
    const check = () => {
      if (tokens === null) expect(() => plugin.probe(ctx)).toThrow("could not be read")
      else {
        const result = plugin.probe(ctx)
        expect(value(result, "Today")).toBe("4 tokens")
        expect(result.warning).toMatch(/history is incomplete/i)
      }
    }
    check()
    expect(ctx.host.sqlite.query).toHaveBeenCalledTimes(1)
    check()
    expect(ctx.host.sqlite.query).toHaveBeenCalledTimes(1)
    // A new hosted login must not drop the independent Desktop read-error state.
    setEnv(ctx, { HOME: "/home/user", CODEBUFF_API_KEY: "synthetic-new-login" })
    check()
    expect(ctx.host.sqlite.query).toHaveBeenCalledTimes(1)
    expect(ctx.host.http.request).not.toHaveBeenCalled()
  })

  it("does not reopen an unreadable empty Desktop cache before cooldown, then recovers", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    ctx.nowIso = new Date(2026, 1, 2, 12).toISOString()
    const cachePath = ctx.app.pluginDataDir + "/history-v1.json"
    ctx.host.fs.writeText(cachePath, JSON.stringify({ account: null, runs: {}, chats: {}, desktop: [], desktopFound: true,
      desktopAttempt: Date.parse(ctx.nowIso) - 1000 }))
    const db = sqliteAssistantDesktop(ctx, [{ metrics: JSON.stringify({ usage: { inputTokens: 3, outputTokens: 1 } }) }], false)
    try {
      const query = ctx.host.sqlite.query.getMockImplementation()
      ctx.host.sqlite.query.mockImplementation(() => { throw new Error("synthetic locked database") })
      const plugin = await loadPlugin()
      expect(() => plugin.probe(ctx)).toThrow("could not be read")
      expect(ctx.host.sqlite.query).toHaveBeenCalledTimes(1)
      ctx.host.sqlite.query.mockImplementation(query)
      expect(() => plugin.probe(ctx)).toThrow("could not be read")
      expect(ctx.host.sqlite.query).toHaveBeenCalledTimes(1)
      ctx.nowIso = new Date(2026, 1, 2, 12, 5).toISOString()
      expect(value(plugin.probe(ctx), "Today")).toBe("4 tokens")
      expect(ctx.host.sqlite.query).toHaveBeenCalledTimes(3)
      expect(ctx.host.http.request).not.toHaveBeenCalled()
    } finally {
      db.close()
    }
  })

  it("retains the existing zero result for absent optional assistant metrics", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    ctx.nowIso = new Date(2026, 1, 2, 12).toISOString()
    const db = sqliteAssistantDesktop(ctx, [
      { metrics: null }, { metrics: "" }, { metrics: " \t\n" },
      { metrics: "{}" }, { metrics: "null" }, { metrics: JSON.stringify({ usage: null, usageIncomplete: true }) },
    ], false)
    try {
      const result = (await loadPlugin()).probe(ctx)
      expect(value(result, "Last 30 Days")).toBe("0 tokens")
      expect(result.warning).toMatch(/history is incomplete/i)
    } finally {
      db.close()
    }
  })

  it("accepts integral numeric JSON and absent or null optional count fields", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    ctx.nowIso = new Date(2026, 1, 2, 12).toISOString()
    const db = sqliteAssistantDesktop(ctx, [
      { metrics: '{"usage":{"inputTokens":3.0,"outputTokens":1.0,"totalTokens":4.0,"cachedInputTokens":null,"reasoningOutputTokens":null}}' },
      { metrics: '{"usage":{"inputTokens":2,"outputTokens":1}}' },
    ], false)
    try {
      const result = (await loadPlugin()).probe(ctx)
      expect(value(result, "Today")).toBe("7 tokens")
      expect(value(result, "Last 30 Days")).toBe("7 tokens")
      expect(result.warning).toBeUndefined()
      expect(ctx.host.http.request).not.toHaveBeenCalled()
    } finally {
      db.close()
    }
  })

  it("ignores malformed assistant receipts outside the actual rolling window and in the future", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    ctx.nowIso = new Date(2026, 1, 2, 12).toISOString()
    const db = sqliteAssistantDesktop(ctx, [
      { metrics: "{not-json", stamp: new Date(2026, 0, 3, 23).getTime() },
      { metrics: oversizedMetrics(), stamp: new Date(2026, 1, 2, 13).getTime() },
      { metrics: JSON.stringify({ usage: { inputTokens: 0, outputTokens: 0 } }) },
    ], false)
    try {
      const result = (await loadPlugin()).probe(ctx)
      expect(value(result, "Today")).toBe("0 tokens")
      expect(value(result, "Last 30 Days")).toBe("0 tokens")
      expect(result.warning).toBeUndefined()
      expect(ctx.host.http.request).not.toHaveBeenCalled()
    } finally {
      db.close()
    }
  })

  it("explains what to do when this PC has no history", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Use Freebuff Desktop, then refresh. No sign-in needed.")
  })

  it("refuses extra accounts before reading machine-local history", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    ctx.account = { instanceId: "freebuff:work", baseProviderId: "freebuff" }
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow(/Extra Freebuff accounts/)
    expect(ctx.host.sqlite.query).not.toHaveBeenCalled()
    expect(ctx.host.http.request).not.toHaveBeenCalled()
  })

  it("picks up Desktop's first use on the next refresh", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    ctx.nowIso = "2026-02-02T12:00:00.000Z"
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("No Freebuff usage")
    mockDesktop(ctx, [receipt("thread:1", "2026-02-02T11:59:00.000Z", 3)])
    ctx.nowIso = "2026-02-02T12:00:30.000Z"
    expect(value(plugin.probe(ctx), "Today")).toBe("4 tokens")
  })

  it("reports zero when Desktop is installed but unused for 30 days", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    mockDesktop(ctx, [])
    expect(value((await loadPlugin()).probe(ctx), "Last 30 Days")).toBe("0 tokens")
  })

  it("reports an unreadable Desktop database instead of claiming no usage", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    ctx.host.fs.writeText(DB_PATH, "")
    ctx.host.sqlite.query.mockImplementation(() => { throw new Error("locked") })
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("could not be read")
  })

  it("reports a cloud history failure instead of claiming no usage", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user", CODEBUFF_API_KEY: "valid" })
    ctx.app.refreshHistory = true
    mockRequest(ctx, () => ({ status: 503, bodyText: "" }))
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("cloud history could not be loaded")
  })

  it("keeps local tokens and stays quiet when the saved login has expired", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user", CODEBUFF_API_KEY: "expired" })
    ctx.nowIso = "2026-02-02T12:00:00.000Z"
    ctx.app.refreshHistory = true
    mockDesktop(ctx, [receipt("thread:1", "2026-02-02T10:00:00.000Z", 3)])
    mockRequest(ctx, () => ({ status: 401, bodyText: "" }))
    const result = (await loadPlugin()).probe(ctx)
    expect(value(result, "Today")).toBe("4 tokens")
    expect(result.warning).toBeUndefined()
  })

  it.each([
    ["the credentials file", { default: { authToken: "tok" } }, {}],
    ["the keychain", { default: { tokenStore: "keychain" } }, {}],
    ["CODEBUFF_API_KEY", { other: {} }, { CODEBUFF_API_KEY: "tok" }],
  ])("reads the optional login from %s", async (_name, credentials, env) => {
    const ctx = makeCtx()
    setEnv(ctx, { FREEBUFF_CONFIG_DIR: "/opt/fb", HOME: "/home/user", ...env })
    ctx.host.fs.writeText("/opt/fb/credentials.json", JSON.stringify(credentials))
    ctx.host.keychain.readGenericPassword.mockReturnValue("tok")
    ctx.app.refreshHistory = true
    mockDesktop(ctx, [])
    mockRequest(ctx, (req) => {
      expect(req.headers.Authorization).toBe("Bearer tok")
      return okJson({ items: [], nextCursor: null })
    })
    const result = (await loadPlugin()).probe(ctx)
    expect(ctx.host.http.request).toHaveBeenCalledTimes(1)
    expect(result.warning).toBeUndefined()
  })

  it("refreshes hosted history only when requested, deduplicates receipts, and scopes last-good history by login", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user", CODEBUFF_API_KEY: "synthetic-login-a" })
    ctx.nowIso = "2026-02-02T12:00:00.000Z"
    const row = (id, inputTokens) => receipt(id, "2026-02-02T10:00:00.000Z", inputTokens)
    mockDesktop(ctx, [row("cloud:visited", 50), row("cloud:missing", 6), row("thread:1", 3)])
    const request = vi.fn(({ url, headers }) => {
      expect(headers["x-freebuff-device-chats"]).toBe("1")
      const finish = "2026-02-02T11:00:00.000Z"
      if (url.includes("/chats?")) return okJson({ items: [{ id: "chat", updatedAt: finish }], nextCursor: null })
      if (url.includes("/chats/chat/runs")) return okJson({ items: ["visited", "missing"].map((id) =>
        ({ id, status: "completed", finishedAt: finish })), nextCursor: null })
      if (url.includes("/runs/visited/events")) return okJson({ items: [
        { kind: "metrics", payload: { usage: { inputTokens: 4, outputTokens: 5 } } },
        { kind: "metrics", payload: { usage: { inputTokens: 7, outputTokens: 5 } } },
        { kind: "metrics", payload: {} },
      ], nextCursor: null, endCursor: "after-last" })
      if (url.includes("/runs/missing/events")) return okJson({ items: [], nextCursor: null })
      throw new Error("Unexpected URL")
    })
    mockRequest(ctx, request)
    const plugin = await loadPlugin()
    const totals = (result) => value(result, "Last 30 Days")
    expect(totals(plugin.probe(ctx))).toBe("62 tokens")
    expect(request).not.toHaveBeenCalled()

    ctx.app.refreshHistory = true
    const result = plugin.probe(ctx)
    expect(totals(result)).toBe("23 tokens")
    expect(result.warning).toMatch(/history is incomplete/i)
    const historyCalls = () => request.mock.calls.length
    expect(historyCalls()).toBe(4)
    expect(totals(plugin.probe(ctx))).toBe("23 tokens")
    expect(historyCalls()).toBe(4)

    ctx.app.refreshHistory = false
    ctx.nowIso = "2026-02-02T12:10:00.000Z"
    expect(totals(plugin.probe(ctx))).toBe("23 tokens")
    expect(historyCalls()).toBe(4)

    request.mockImplementation(() => ({ status: 503 }))
    ctx.app.refreshHistory = true
    expect(totals(plugin.probe(ctx))).toBe("23 tokens")
    expect(historyCalls()).toBe(5)

    ctx.app.refreshHistory = false
    setEnv(ctx, { HOME: "/home/user", CODEBUFF_API_KEY: "synthetic-login-b" })
    expect(totals(plugin.probe(ctx))).toBe("62 tokens")
  })
})
