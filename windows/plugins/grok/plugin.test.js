import { beforeEach, describe, expect, it, vi } from "vitest"
import { makeCtx } from "../test-helpers.js"

const AUTH_PATH = "~/.grok/auth.json"
const BILLING_URL = "https://cli-chat-proxy.grok.com/v1/billing?format=credits"
const SETTINGS_URL = "https://cli-chat-proxy.grok.com/v1/settings"
const REFRESH_URL = "https://auth.x.ai/oauth2/token"

const loadPlugin = async () => {
  await import("./plugin.js?test=" + Math.random())
  return globalThis.__openusage_plugin
}

function writeAuth(ctx, entry) {
  const auth = {}
  auth["https://auth.x.ai::client"] = entry || {
    key: "test-token",
    email: "user@example.com",
    expires_at: "2026-06-01T00:00:00Z",
  }
  ctx.host.fs.writeText(AUTH_PATH, JSON.stringify(auth))
}

function billingData(overrides) {
  const config = Object.assign({
    creditUsagePercent: 7.1,
    currentPeriod: {
      type: "USAGE_PERIOD_TYPE_WEEKLY",
      start: "2026-05-01T00:00:00+00:00",
      end: "2026-06-01T00:00:00+00:00",
    },
    onDemandCap: { val: 0 },
  }, overrides || {})
  return { config }
}

function mockGrokApi(ctx, data, settings) {
  ctx.host.http.request.mockImplementation((req) => {
    if (req.url === BILLING_URL) {
      return {
        status: 200,
        bodyText: JSON.stringify(data || billingData()),
      }
    }
    if (req.url === SETTINGS_URL) {
      return settings || {
        status: 200,
        bodyText: JSON.stringify({ subscription_tier_display: "SuperGrok Heavy" }),
      }
    }
    return { status: 404, bodyText: "" }
  })
}

describe("grok plugin", () => {
  beforeEach(() => {
    delete globalThis.__openusage_plugin
  })

  it("retains local usage once even when quota is unavailable", async () => {
    const ctx = makeCtx()
    const daily = [{ date: "2026-12-01", totalTokens: 800, models: { "grok-test": { totalTokens: 800 } } }]
    ctx.host.grokLogs.queryDaily.mockReturnValue({ status: "ok", data: { daily } })
    const plugin = await loadPlugin()
    plugin.probe(ctx)
    expect(ctx.host.usageDaily.ingest).toHaveBeenCalledExactlyOnceWith({ displayName: "Grok", daily })
    ctx.account = { instanceId: "grok:other", baseProviderId: "grok", label: "Other" }
    ctx.util.readProviderCredential = () => ({ accessToken: "fixture-other-account" })
    mockGrokApi(ctx)
    plugin.probe(ctx)
    expect(ctx.host.grokLogs.queryDaily).toHaveBeenCalledTimes(1)
    expect(ctx.host.usageDaily.ingest).toHaveBeenCalledTimes(1)
  })

  it("throws when auth file is missing", async () => {
    const ctx = makeCtx()
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Grok not logged in. Run `grok login`.")
  })

  it("throws when auth file has no usable token", async () => {
    const ctx = makeCtx()
    ctx.host.fs.writeText(AUTH_PATH, JSON.stringify({ account: { email: "user@example.com" } }))
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Grok auth invalid. Run `grok login` again.")
  })

  it("throws when the only token is expired and no refresh token is available", async () => {
    const ctx = makeCtx()
    writeAuth(ctx, {
      key: "expired-token",
      email: "user@example.com",
      expires_at: "2026-01-01T00:00:00Z",
    })
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Grok auth expired. Run `grok login` again.")
  })

  it("refreshes an expired Grok CLI token and persists rotated auth", async () => {
    const ctx = makeCtx()
    writeAuth(ctx, {
      key: "expired-token",
      refresh_token: "refresh-token",
      email: "user@example.com",
      oidc_client_id: "client-id",
      expires_at: "2026-01-01T00:00:00Z",
    })
    ctx.host.http.request.mockImplementation((req) => {
      if (req.url === REFRESH_URL) {
        return {
          status: 200,
          bodyText: JSON.stringify({
            access_token: "new-token",
            refresh_token: "new-refresh",
            expires_in: 3600,
          }),
        }
      }
      if (req.url === BILLING_URL) {
        return {
          status: 200,
          bodyText: JSON.stringify(billingData()),
        }
      }
      if (req.url === SETTINGS_URL) {
        return {
          status: 200,
          bodyText: JSON.stringify({ subscription_tier_display: "SuperGrok Heavy" }),
        }
      }
      return { status: 404, bodyText: "" }
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)

    expect(result.plan).toBe("SuperGrok Heavy")
    expect(ctx.host.http.request.mock.calls[0][0].url).toBe(REFRESH_URL)
    expect(ctx.host.http.request.mock.calls[0][0].bodyText).toContain("client_id=client-id")
    expect(ctx.host.http.request.mock.calls[0][0].bodyText).toContain("refresh_token=refresh-token")
    const billingCall = ctx.host.http.request.mock.calls.find((call) => call[0].url === BILLING_URL)[0]
    expect(billingCall.headers.Authorization).toBe("Bearer new-token")

    const authWrites = ctx.host.fs.writeText.mock.calls.filter((call) => call[0] === AUTH_PATH)
    const saved = JSON.parse(authWrites[authWrites.length - 1][1])
    const entry = saved["https://auth.x.ai::client"]
    expect(entry.key).toBe("new-token")
    expect(entry.refresh_token).toBe("new-refresh")
    expect(entry.expires_at).toBe("2026-02-02T01:00:00.000Z")
  })

  it("refreshes and retries once when billing returns an auth error", async () => {
    const ctx = makeCtx()
    writeAuth(ctx, {
      key: "old-token",
      refresh_token: "refresh-token",
      email: "user@example.com",
      expires_at: "2026-06-01T00:00:00Z",
    })
    let billingCalls = 0
    ctx.host.http.request.mockImplementation((req) => {
      if (req.url === BILLING_URL) {
        billingCalls += 1
        if (billingCalls === 1) return { status: 401, bodyText: "" }
        return {
          status: 200,
          bodyText: JSON.stringify(billingData()),
        }
      }
      if (req.url === REFRESH_URL) {
        return {
          status: 200,
          bodyText: JSON.stringify({
            access_token: "new-token",
            refresh_token: "new-refresh",
            expires_in: 3600,
          }),
        }
      }
      if (req.url === SETTINGS_URL) {
        return {
          status: 200,
          bodyText: JSON.stringify({ subscription_tier_display: "SuperGrok Heavy" }),
        }
      }
      return { status: 404, bodyText: "" }
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)

    expect(result.plan).toBe("SuperGrok Heavy")
    const billingAuths = ctx.host.http.request.mock.calls
      .filter((call) => call[0].url === BILLING_URL)
      .map((call) => call[0].headers.Authorization)
    expect(billingAuths).toEqual(["Bearer old-token", "Bearer new-token"])
    const refreshCall = ctx.host.http.request.mock.calls.find((call) => call[0].url === REFRESH_URL)[0]
    expect(refreshCall.bodyText).toContain("client_id=client")
    expect(refreshCall.bodyText).toContain("refresh_token=refresh-token")
  })

  it("uses a still-valid token when proactive refresh is unauthorized", async () => {
    const ctx = makeCtx()
    writeAuth(ctx, {
      key: "old-token",
      refresh_token: "refresh-token",
      email: "user@example.com",
      expires_at: "2026-02-02T00:04:00Z",
    })
    ctx.host.http.request.mockImplementation((req) => {
      if (req.url === REFRESH_URL) {
        return {
          status: 401,
          bodyText: JSON.stringify({ error: "invalid_grant" }),
        }
      }
      if (req.url === BILLING_URL) {
        return {
          status: 200,
          bodyText: JSON.stringify(billingData()),
        }
      }
      if (req.url === SETTINGS_URL) {
        return {
          status: 200,
          bodyText: JSON.stringify({ subscription_tier_display: "SuperGrok Heavy" }),
        }
      }
      return { status: 404, bodyText: "" }
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)

    expect(result.plan).toBe("SuperGrok Heavy")
    const billingCall = ctx.host.http.request.mock.calls.find((call) => call[0].url === BILLING_URL)[0]
    expect(billingCall.headers.Authorization).toBe("Bearer old-token")
  })

  it("uses the first non-expired token", async () => {
    const ctx = makeCtx()
    ctx.host.fs.writeText(AUTH_PATH, JSON.stringify({
      expired: {
        key: "expired-token",
        expires_at: "2026-01-01T00:00:00Z",
      },
      active: {
        key: "active-token",
        email: "active@example.com",
        expires_at: "2026-06-01T00:00:00Z",
      },
    }))
    mockGrokApi(ctx)

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)

    expect(result.plan).toBe("SuperGrok Heavy")
    expect(ctx.host.http.request.mock.calls[0][0].headers.Authorization).toBe("Bearer active-token")
  })

  it("requests the CLI billing endpoint with Grok CLI headers", async () => {
    const ctx = makeCtx()
    writeAuth(ctx)
    mockGrokApi(ctx)

    const plugin = await loadPlugin()
    plugin.probe(ctx)

    const call = ctx.host.http.request.mock.calls[0][0]
    expect(call.method).toBe("GET")
    expect(call.url).toBe(BILLING_URL)
    expect(call.headers.Authorization).toBe("Bearer test-token")
    expect(call.headers["X-XAI-Token-Auth"]).toBe("xai-grok-cli")
    expect(call.headers.Accept).toBe("application/json")
  })

  it("renders credits used as percent progress", async () => {
    const ctx = makeCtx()
    writeAuth(ctx)
    mockGrokApi(ctx)

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    const line = result.lines.find((l) => l.label === "Weekly limit")

    expect(line.type).toBe("progress")
    expect(line.used).toBeCloseTo(7.1, 3)
    expect(line.limit).toBe(100)
    expect(line.format).toEqual({ kind: "percent" })
    expect(line.resetsAt).toBe("2026-06-01T00:00:00.000Z")
  })

  it("does not render duplicate reset or billing detail rows", async () => {
    const ctx = makeCtx()
    writeAuth(ctx)
    mockGrokApi(ctx)

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)

    expect(result.lines.find((l) => l.label === "Resets")).toBeUndefined()
    expect(result.lines.find((l) => l.label === "Current period")).toBeUndefined()
    expect(result.lines.find((l) => l.label === "Billing cycle")).toBeUndefined()
  })

  it("renders pay as you go disabled when cap is zero", async () => {
    const ctx = makeCtx()
    writeAuth(ctx)
    mockGrokApi(ctx, billingData({ onDemandCap: { val: 0 } }))

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    const line = result.lines.find((l) => l.label === "Pay as you go")

    expect(line.type).toBe("badge")
    expect(line.text).toBe("Disabled")
    expect(line.color).toBe("#a3a3a3")
  })

  it("renders pay as you go cap when enabled", async () => {
    const ctx = makeCtx()
    writeAuth(ctx)
    mockGrokApi(ctx, billingData({ onDemandCap: { val: "2500" } }))

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    const line = result.lines.find((l) => l.label === "Pay as you go")

    expect(line.text).toBe("2500 cap")
    expect(line.color).toBe("#22c55e")
  })

  it("parses billing values provided as strings", async () => {
    const ctx = makeCtx()
    writeAuth(ctx)
    mockGrokApi(ctx, billingData({
      creditUsagePercent: 25,
      currentPeriod: {
        type: "USAGE_PERIOD_TYPE_WEEKLY",
        start: "2026-05-01T00:00:00+00:00",
        end: "2026-06-01T00:00:00+00:00",
      },
      onDemandCap: { val: "0" },
    }))

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)

    expect(result.lines.find((l) => l.label === "Weekly limit").used).toBe(25)
    expect(result.lines.find((l) => l.label === "Weekly limit").periodDurationMs).toBe(31 * 86400000)
    expect(result.lines.find((l) => l.label === "Current period")).toBeUndefined()
  })

  it("does not label a legacy monthly pool as weekly", async () => {
    const ctx = makeCtx()
    writeAuth(ctx)
    mockGrokApi(ctx, billingData({
      currentPeriod: { ...billingData().config.currentPeriod, type: "USAGE_PERIOD_TYPE_MONTHLY" },
    }))
    const plugin = await loadPlugin()
    expect(plugin.probe(ctx).lines.map(line => line.label)).toEqual(["Pay as you go"])
  })

  it.each([
    { creditUsagePercent: true },
    { onDemandCap: { val: "invalid" } },
    { currentPeriod: { type: "USAGE_PERIOD_TYPE_WEEKLY", start: "2026-06-02", end: "2026-06-01" } },
  ])("rejects malformed billing: %j", async (override) => {
    const ctx = makeCtx()
    writeAuth(ctx)
    mockGrokApi(ctx, billingData(override))
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Grok billing response changed.")
  })

  it("rotates only the selected account and leaves Grok CLI auth unchanged", async () => {
    const ctx = makeCtx()
    writeAuth(ctx)
    ctx.host.fs.writeText.mockClear()
    ctx.util.readProviderCredential = () => ({ accessToken: "selected", refreshToken: "selected-refresh" })
    ctx.util.writeProviderCredential = vi.fn(() => true)
    mockGrokApi(ctx)
    const fallback = ctx.host.http.request.getMockImplementation()
    let firstBilling = true
    ctx.host.http.request.mockImplementation(req => {
      if (req.url === REFRESH_URL) return {
        status: 200, bodyText: JSON.stringify({ access_token: "rotated", refresh_token: "rotated-refresh", expires_in: 3600 }),
      }
      if (req.url === BILLING_URL && firstBilling) {
        firstBilling = false
        return { status: 401, bodyText: "" }
      }
      return fallback(req)
    })
    const plugin = await loadPlugin()
    expect(plugin.probe(ctx).plan).toBe("SuperGrok Heavy")
    expect(ctx.host.http.request.mock.calls.filter(([req]) => req.url === BILLING_URL)
      .map(([req]) => req.headers.Authorization)).toEqual(["Bearer selected", "Bearer rotated"])
    expect(ctx.util.writeProviderCredential).toHaveBeenCalledWith({
      accessToken: "rotated", refreshToken: "rotated-refresh", expiresAt: Date.parse(ctx.nowIso) + 3600000,
    })
    expect(ctx.host.fs.writeText).not.toHaveBeenCalled()
  })

  it("reads the plan name from settings instead of auth email", async () => {
    const ctx = makeCtx()
    writeAuth(ctx)
    mockGrokApi(ctx, billingData(), {
      status: 200,
      bodyText: JSON.stringify({ subscription_tier_display: "SuperGrok Heavy" }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)

    const settingsCall = ctx.host.http.request.mock.calls.find((call) => call[0].url === SETTINGS_URL)[0]
    expect(settingsCall.headers.Authorization).toBe("Bearer test-token")
    expect(settingsCall.headers["X-XAI-Token-Auth"]).toBe("xai-grok-cli")
    expect(result.plan).toBe("SuperGrok Heavy")
  })

  it("omits the plan label when settings does not include a plan", async () => {
    const ctx = makeCtx()
    writeAuth(ctx)
    mockGrokApi(ctx, billingData(), {
      status: 200,
      bodyText: JSON.stringify({ release_channel: "stable" }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)

    expect(result.plan).toBe(null)
  })

  it("throws when billing request returns auth error", async () => {
    const ctx = makeCtx()
    writeAuth(ctx)
    ctx.host.http.request.mockReturnValue({ status: 401, bodyText: "" })

    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Grok auth expired. Run `grok login` again.")
  })

  it("throws on billing HTTP error", async () => {
    const ctx = makeCtx()
    writeAuth(ctx)
    ctx.host.http.request.mockReturnValue({ status: 500, bodyText: "" })

    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Grok billing request failed (HTTP 500). Try again later.")
  })

  it("throws on billing network error", async () => {
    const ctx = makeCtx()
    writeAuth(ctx)
    ctx.host.http.request.mockImplementation(() => {
      throw new Error("offline")
    })

    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Grok billing request failed. Check your connection.")
  })

  it("throws on invalid billing JSON", async () => {
    const ctx = makeCtx()
    writeAuth(ctx)
    ctx.host.http.request.mockReturnValue({ status: 200, bodyText: "not-json" })

    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Grok billing response changed.")
  })

  it("throws on unexpected billing response shape", async () => {
    const ctx = makeCtx()
    writeAuth(ctx)
    mockGrokApi(ctx, { config: { used: { val: 1 } } })

    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Grok billing response changed.")
  })

  function localDayKey(date) {
    const year = date.getFullYear()
    const month = date.getMonth() + 1
    const day = date.getDate()
    return year + "-" + (month < 10 ? "0" : "") + month + "-" + (day < 10 ? "0" : "") + day
  }

  function mockGrokLogs(ctx, daily) {
    ctx.host.grokLogs.queryDaily = vi.fn(() => ({
      status: "ok",
      data: { daily: daily || [] },
    }))
  }

  it.each([null, {}, { accessToken: "  ", refreshToken: " " }])("does not borrow machine auth or logs for extra account with %j", async (credential) => {
    const ctx = makeCtx()
    ctx.account = { instanceId: "grok:work", baseProviderId: "grok" }
    ctx.util.readProviderCredential = vi.fn(() => credential)
    writeAuth(ctx)
    ctx.host.fs.exists = vi.fn(ctx.host.fs.exists)
    ctx.host.fs.readText = vi.fn(ctx.host.fs.readText)
    mockGrokApi(ctx)
    mockGrokLogs(ctx, [{ date: localDayKey(new Date()), totalTokens: 1000, totalCost: 1 }])
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("No saved Grok credentials for this account")
    expect(ctx.host.fs.exists).not.toHaveBeenCalled()
    expect(ctx.host.fs.readText).not.toHaveBeenCalled()
    expect(ctx.host.grokLogs.queryDaily).not.toHaveBeenCalled()
    expect(ctx.host.http.request).not.toHaveBeenCalled()
    expect(ctx.host.usageDaily.ingest).not.toHaveBeenCalled()
  })

  it("keeps local tokens when the limits request fails", async () => {
    const ctx = makeCtx()
    writeAuth(ctx)
    ctx.host.http.request.mockReturnValue({ status: 500, bodyText: "" })
    mockGrokLogs(ctx, [{ date: localDayKey(new Date()), totalTokens: 1000, totalCost: 1 }])
    const result = (await loadPlugin()).probe(ctx)
    expect(result.lines.find((l) => l.label === "Today")).toBeTruthy()
    expect(result.warning).toBeTruthy()
  })

  it("saves the main account's local days to history", async () => {
    const ctx = makeCtx()
    writeAuth(ctx)
    mockGrokApi(ctx)
    const daily = [{ date: localDayKey(new Date()), totalTokens: 1000, totalCost: 1 }]
    mockGrokLogs(ctx, daily)
    ;(await loadPlugin()).probe(ctx)
    expect(ctx.host.usageDaily.ingest).toHaveBeenCalledWith({ displayName: "Grok", daily })
  })

  it("fetches only the extra account's saved quota, not unscoped local history", async () => {
    const ctx = makeCtx()
    ctx.account = { instanceId: "grok:work", baseProviderId: "grok" }
    ctx.util.readProviderCredential = vi.fn(() => ({ accessToken: "  fixture-saved-key  " }))
    writeAuth(ctx)
    ctx.host.fs.exists = vi.fn(ctx.host.fs.exists)
    mockGrokApi(ctx)
    mockGrokLogs(ctx, [{ date: localDayKey(new Date()), totalTokens: 1000, totalCost: 1 }])
    const result = (await loadPlugin()).probe(ctx)
    expect(result.lines.find(l => l.label === "Weekly limit")).toBeTruthy()
    expect(result.lines.every(l => !["Today", "Yesterday", "Last 30 Days", "Usage Trend"].includes(l.label))).toBe(true)
    expect(ctx.host.http.request.mock.calls.every(([req]) => req.headers.Authorization === "Bearer fixture-saved-key")).toBe(true)
    expect(ctx.host.fs.exists).not.toHaveBeenCalled()
    expect(ctx.host.grokLogs.queryDaily).not.toHaveBeenCalled()
    expect(ctx.host.usageDaily.ingest).not.toHaveBeenCalled()
  })

  it("refreshes a refresh-only extra account without touching machine auth or history", async () => {
    const ctx = makeCtx()
    ctx.account = { instanceId: "grok:work", baseProviderId: "grok" }
    ctx.util.readProviderCredential = vi.fn(() => ({ refreshToken: "fixture-saved-refresh" }))
    ctx.util.writeProviderCredential = vi.fn(() => true)
    writeAuth(ctx)
    ctx.host.fs.writeText.mockClear()
    mockGrokApi(ctx)
    const fallback = ctx.host.http.request.getMockImplementation()
    ctx.host.http.request.mockImplementation(req => req.url === REFRESH_URL
      ? { status: 200, bodyText: JSON.stringify({ access_token: "fixture-rotated", expires_in: 3600 }) }
      : fallback(req))
    mockGrokLogs(ctx, [{ date: localDayKey(new Date()), totalTokens: 1000, totalCost: 1 }])
    const result = (await loadPlugin()).probe(ctx)
    expect(result.plan).toBe("SuperGrok Heavy")
    expect(ctx.host.http.request.mock.calls.filter(([req]) => req.url !== REFRESH_URL)
      .every(([req]) => req.headers.Authorization === "Bearer fixture-rotated")).toBe(true)
    expect(ctx.util.writeProviderCredential).toHaveBeenCalledWith(expect.objectContaining({ accessToken: "fixture-rotated", refreshToken: "fixture-saved-refresh" }))
    expect(ctx.host.fs.writeText).not.toHaveBeenCalled()
    expect(ctx.host.grokLogs.queryDaily).not.toHaveBeenCalled()
    expect(ctx.host.usageDaily.ingest).not.toHaveBeenCalled()
  })

  it("does not fall back to machine history after a saved extra refresh fails", async () => {
    const ctx = makeCtx()
    ctx.account = { instanceId: "grok:work", baseProviderId: "grok" }
    ctx.util.readProviderCredential = vi.fn(() => ({ refreshToken: "fixture-refused-refresh" }))
    writeAuth(ctx)
    ctx.host.fs.exists = vi.fn(ctx.host.fs.exists)
    mockGrokLogs(ctx, [{ date: localDayKey(new Date()), totalTokens: 1000, totalCost: 1 }])
    ctx.host.http.request.mockReturnValue({ status: 401, bodyText: "{}" })
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Grok saved account auth expired. Update this account's credentials in Settings.")
    expect(ctx.host.http.request).toHaveBeenCalledTimes(1)
    expect(ctx.host.http.request.mock.calls[0][0].url).toBe(REFRESH_URL)
    expect(ctx.host.fs.exists).not.toHaveBeenCalled()
    expect(ctx.host.grokLogs.queryDaily).not.toHaveBeenCalled()
  })

  it.each([401, 403])("reports rejected saved account %s without borrowing CLI login or history", async (status) => {
    const ctx = makeCtx()
    ctx.account = { instanceId: "grok:work", baseProviderId: "grok" }
    ctx.util.readProviderCredential = vi.fn(() => ({ accessToken: "fixture-saved-key" }))
    writeAuth(ctx)
    ctx.host.fs.exists = vi.fn(ctx.host.fs.exists)
    ctx.host.http.request.mockReturnValue({ status, bodyText: "" })
    mockGrokLogs(ctx, [{ date: localDayKey(new Date()), totalTokens: 1000, totalCost: 1 }])
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Grok saved account auth expired. Update this account's credentials in Settings.")
    expect(ctx.host.http.request).toHaveBeenCalledTimes(1)
    expect(ctx.host.fs.exists).not.toHaveBeenCalled()
    expect(ctx.host.grokLogs.queryDaily).not.toHaveBeenCalled()
  })

  it("does not imply extra team accounts have local machine spend", async () => {
    const ctx = makeCtx()
    ctx.account = { instanceId: "grok:work", baseProviderId: "grok" }
    ctx.util.readProviderCredential = vi.fn(() => ({ accessToken: "fixture-saved-key" }))
    mockGrokLogs(ctx, [{ date: localDayKey(new Date()), totalTokens: 1000, totalCost: 1 }])
    ctx.host.http.request.mockImplementation(req => req.url === BILLING_URL
      ? { status: 412, bodyText: JSON.stringify({ error: "No personal team." }) }
      : { status: 200, bodyText: JSON.stringify({ subscription_tier_display: "Team" }) })
    const result = (await loadPlugin()).probe(ctx)
    expect(result.plan).toBe("Team")
    expect(result.warning).toBe("Team accounts have no personal quota.")
    expect(result.lines).toEqual([])
    expect(ctx.host.grokLogs.queryDaily).not.toHaveBeenCalled()
  })

  it("appends Today, Yesterday, Last 30 Days, and Usage Trend after pay as you go", async () => {
    const todayKey = localDayKey(new Date())
    const yesterday = new Date()
    yesterday.setDate(yesterday.getDate() - 1)
    const yesterdayKey = localDayKey(yesterday)
    const ctx = makeCtx()
    ctx.account = { instanceId: "grok", baseProviderId: "grok" }
    writeAuth(ctx)
    mockGrokApi(ctx)
    mockGrokLogs(ctx, [
      { date: todayKey, totalTokens: 1000, totalCost: 1, models: { "grok-4.6": { totalTokens: 1000, totalCost: 1 } } },
      { date: yesterdayKey, totalTokens: 500, totalCost: 0.5, models: { "grok-4.5": { totalTokens: 500, totalCost: 0.5 } } },
    ])

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    const labels = result.lines.map((l) => l.label)
    const payIdx = labels.indexOf("Pay as you go")
    expect(payIdx).toBeGreaterThanOrEqual(0)
    expect(labels.indexOf("Today")).toBeGreaterThan(payIdx)
    expect(labels.indexOf("Yesterday")).toBeGreaterThan(payIdx)
    expect(labels.indexOf("Last 30 Days")).toBeGreaterThan(payIdx)
    expect(labels.indexOf("Usage Trend")).toBeGreaterThan(payIdx)
    expect(result.lines.find((l) => l.label === "Today").value).toContain("1K tokens")
    expect(result.lines.find((l) => l.label === "Usage Trend").type).toBe("barChart")
  })

  it("does not throw when local grok logs are empty", async () => {
    const ctx = makeCtx()
    writeAuth(ctx)
    mockGrokApi(ctx)
    mockGrokLogs(ctx, [])

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    expect(result.lines.find((l) => l.label === "Pay as you go")).toBeTruthy()
    expect(result.lines.find((l) => l.label === "Today")).toBeUndefined()
  })

  it("keeps local spend when team billing returns 412", async () => {
    const todayKey = localDayKey(new Date())
    const ctx = makeCtx()
    writeAuth(ctx)
    ctx.host.http.request.mockImplementation((req) => {
      if (req.url === BILLING_URL) {
        return { status: 412, headers: {}, bodyText: JSON.stringify({ error: "No personal team." }) }
      }
      if (req.url === SETTINGS_URL) {
        return { status: 200, headers: {}, bodyText: JSON.stringify({ subscription_tier_display: "SuperGrok Heavy" }) }
      }
      return { status: 404, headers: {}, bodyText: "" }
    })
    mockGrokLogs(ctx, [
      { date: todayKey, totalTokens: 1000, totalCost: 1, models: { "grok-4.6": { totalTokens: 1000, totalCost: 1 } } },
    ])
    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    expect(result.plan).toBe("SuperGrok Heavy")
    expect(result.warning).toContain("no personal quota")
    expect(result.lines.find((l) => l.label === "Weekly limit")).toBeUndefined()
    expect(result.lines.find((l) => l.label === "Today")).toBeTruthy()
  })

  it("still fails on an unrelated 412", async () => {
    const ctx = makeCtx()
    writeAuth(ctx)
    ctx.host.http.request.mockImplementation((req) => {
      if (req.url === BILLING_URL) {
        return { status: 412, headers: {}, bodyText: JSON.stringify({ error: "precondition failed" }) }
      }
      return { status: 404, headers: {}, bodyText: "" }
    })
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("HTTP 412")
  })

  it("shows local spend and why limits are missing when auth is missing", async () => {
    const todayKey = localDayKey(new Date())
    const ctx = makeCtx()
    ctx.account = { instanceId: "grok", baseProviderId: "grok" }
    mockGrokLogs(ctx, [
      { date: todayKey, totalTokens: 2000, totalCost: 2 },
    ])

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    expect(result.plan).toBe(null)
    expect(result.warning).toBe("Grok not logged in. Run `grok login`.")
    expect(result.lines.find((l) => l.label === "Today").value).toContain("2K tokens")
    expect(result.lines.find((l) => l.label === "Weekly limit")).toBeUndefined()
    expect(ctx.host.http.request).not.toHaveBeenCalled()
    expect(ctx.host.grokLogs.queryDaily).toHaveBeenCalledTimes(1)
  })

  it("still throws login error when there is no auth and no local spend", async () => {
    const ctx = makeCtx()
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Grok not logged in. Run `grok login`.")
  })
})
