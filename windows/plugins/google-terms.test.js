import { existsSync } from "node:fs"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { makeCtx } from "./test-helpers.js"

// Public Antigravity plugins read only conversation history through the local scanner.
// Even a stale host context claiming private access cannot re-enable removed transports.
const loadPlugin = async (id) => {
  await import(`./${id}/plugin.js`)
  return globalThis.__openusage_plugin
}

const publicCtx = (flag) => {
  const ctx = makeCtx()
  if (flag === undefined) delete ctx.app.googlePrivateAccess
  else ctx.app.googlePrivateAccess = flag

  const forbidden = []
  for (const name of ["http", "ls", "keychain", "sqlite", "chromiumCookies", "credentials", "fs", "env", "crypto"]) {
    for (const [key, value] of Object.entries(ctx.host[name])) {
      if (typeof value !== "function") continue
      const spy = vi.fn(() => { throw new Error(`forbidden local or remote access: ${name}.${key}`) })
      ctx.host[name][key] = spy
      forbidden.push(spy)
    }
  }
  ctx.util.readProviderCredential = vi.fn(() => { throw new Error("forbidden provider login read") })
  ctx.util.request = vi.fn(() => { throw new Error("forbidden request") })
  forbidden.push(ctx.util.readProviderCredential, ctx.util.request)
  return { ctx, forbidden }
}

const localDayKey = (date) => [
  date.getFullYear(),
  String(date.getMonth() + 1).padStart(2, "0"),
  String(date.getDate()).padStart(2, "0"),
].join("-")

const localDateDaysAgo = (days) => {
  const now = new Date()
  now.setDate(now.getDate() - days)
  return localDayKey(now)
}

const withHistory = (ctx) => {
  const daily = [
    { date: localDateDaysAgo(0), totalTokens: 1500, totalCost: 0.12,
      models: { "fixture-model": { totalTokens: 1500, totalCost: 0.12 } } },
    { date: localDateDaysAgo(1), totalTokens: 2000, costUSD: 0.25 },
    { date: localDateDaysAgo(3), totalTokens: 3000 },
  ]
  ctx.host.antigravityLogs.queryDaily.mockReturnValue({ status: "ok", data: { daily } })
  return daily
}

const expectNoGoogleAccess = (forbidden) => {
  for (const spy of forbidden) expect(spy).not.toHaveBeenCalled()
}

describe("public builds and Google's terms", () => {
  beforeEach(() => {
    delete globalThis.__openusage_plugin
    vi.resetModules()
    vi.useFakeTimers()
    vi.setSystemTime(new Date(2026, 5, 15, 12))
  })
  afterEach(() => vi.useRealTimers())

  for (const id of ["antigravity", "antigravity-cli"]) {
    for (const flag of [undefined, false, true]) {
      it(`${id} reads and ingests only local history with legacy flag ${flag}`, async () => {
        const { ctx, forbidden } = publicCtx(flag)
        const daily = withHistory(ctx)
        const plugin = await loadPlugin(id)
        expect(plugin.id).toBe(id)
        const result = plugin.probe(ctx)

        expect(result.plan).toBe(id === "antigravity" ? null : undefined)
        expect(result.lines.map((line) => line.label)).toEqual([
          "Today", "Yesterday", "Last 30 Days", "Usage Trend",
        ])
        expect(result.lines[0].value).toBe("$0.12 · 1.5K tokens")
        expect(result.lines[1].value).toBe("$0.25 · 2K tokens")
        expect(result.lines[2].value).toBe("$0.37 · 6.5K tokens")
        expect(result.lines[3].type).toBe("barChart")
        expect(result.lines[3].points.map((point) => point.value)).toEqual([3000, 2000, 1500])
        if (id === "antigravity") {
          expect(result.lines[0].modelBreakdown).toEqual([
            { model: "fixture-model", tokens: 1500, costUsd: 0.12, percent: 100 },
          ])
        }
        expect(ctx.host.antigravityLogs.queryDaily).toHaveBeenCalledExactlyOnceWith({
          since: localDateDaysAgo(29).replaceAll("-", ""),
        })
        expect(ctx.host.usageDaily.ingest).toHaveBeenCalledExactlyOnceWith({
          displayName: id === "antigravity" ? "Antigravity" : "Antigravity CLI",
          daily,
        })
        expectNoGoogleAccess(forbidden)
      })

      it(`${id} explains unavailable local history with legacy flag ${flag}`, async () => {
        const { ctx, forbidden } = publicCtx(flag)
        const plugin = await loadPlugin(id)
        expect(() => plugin.probe(ctx)).toThrow(/local conversation history/)
        expect(ctx.host.usageDaily.ingest).not.toHaveBeenCalled()
        expectNoGoogleAccess(forbidden)
      })
    }

    it(`${id} never falls back to private quota if the local scanner fails`, async () => {
      const { ctx, forbidden } = publicCtx(true)
      ctx.host.antigravityLogs.queryDaily.mockImplementation(() => { throw new Error("fixture scanner unavailable") })
      const plugin = await loadPlugin(id)
      expect(() => plugin.probe(ctx)).toThrow(/local conversation history/)
      expect(ctx.host.usageDaily.ingest).not.toHaveBeenCalled()
      expectNoGoogleAccess(forbidden)
    })
  }

  for (const id of ["antigravity", "antigravity-cli"]) {
    for (const flag of [undefined, false, true]) {
      it(`${id} refuses extra accounts before reading history or Google login with legacy flag ${flag}`, async () => {
        const { ctx, forbidden } = publicCtx(flag)
        withHistory(ctx)
        ctx.account = { instanceId: `${id}:fixture`, baseProviderId: id }
        const plugin = await loadPlugin(id)
        expect(() => plugin.probe(ctx)).toThrow(/Google's terms/)
        expect(ctx.host.antigravityLogs.queryDaily).not.toHaveBeenCalled()
        expect(ctx.host.usageDaily.ingest).not.toHaveBeenCalled()
        expectNoGoogleAccess(forbidden)
      })
    }
  }

  for (const id of ["gemini-apps", "antigravity-ide"]) {
    it(`${id} has no source plugin to ship`, () => {
      expect(existsSync(new URL(`./${id}/`, import.meta.url))).toBe(false)
    })
  }
})
