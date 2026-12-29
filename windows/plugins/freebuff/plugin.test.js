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
  ctx.host.fs.writeText(DB_PATH, "")
  ctx.host.sqlite.query.mockImplementation((_path, sql) =>
    sql.includes("sqlite_schema") ? "[]" : JSON.stringify(rows))
}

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

  it("explains what to do when this PC has no history", async () => {
    const ctx = makeCtx()
    setEnv(ctx, { HOME: "/home/user" })
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Use Freebuff Desktop, then refresh. No sign-in needed.")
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
