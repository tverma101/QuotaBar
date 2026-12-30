import crypto from "node:crypto"
import { beforeEach, describe, expect, it, vi } from "vitest"
import { makeCtx } from "../test-helpers.js"

const loadPlugin = async () => {
  await import("./plugin.js")
  return globalThis.__openusage_plugin
}

// Helper to create a valid JWT with configurable expiry
function makeJwt(expSeconds) {
  const header = btoa(JSON.stringify({ alg: "HS256", typ: "JWT" }))
  const payload = btoa(JSON.stringify({ exp: expSeconds, org_id: "org_123", email: "test@example.com" }))
  const sig = "signature"
  return `${header}.${payload}.${sig}`
}

function makeEncryptedAuthV2(payload) {
  const key = crypto.randomBytes(32)
  const iv = crypto.randomBytes(16)
  const cipher = crypto.createCipheriv("aes-256-gcm", key, iv)
  const ciphertext = Buffer.concat([cipher.update(JSON.stringify(payload), "utf8"), cipher.final()])
  const tag = cipher.getAuthTag()
  return {
    keyB64: key.toString("base64"),
    envelope: `${iv.toString("base64")}:${tag.toString("base64")}:${ciphertext.toString("base64")}`,
  }
}

/** A Factory account added to QuotaBar, whose login QuotaBar owns and may renew. */
function useAddedAccount(ctx, accessToken) {
  ctx.util.readProviderCredential = () => ({ accessToken, refreshToken: "refresh" })
  ctx.util.writeProviderCredential = vi.fn(() => true)
}

describe("factory plugin", () => {
  beforeEach(() => {
    delete globalThis.__openusage_plugin
    vi.resetModules()
  })

  it("throws when auth missing", async () => {
    const ctx = makeCtx()
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Not logged in")
  })

  it("asks for an added account again when it has no access token", async () => {
    const ctx = makeCtx()
    useAddedAccount(ctx, null)
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Add this Factory account again")
  })

  const future = () => makeJwt(Math.floor(Date.now() / 1000) + 3600)
  const limitsBody = (fields) => ({ status: 200, bodyText: JSON.stringify({
    usesTokenRateLimitsBilling: true, hasActiveSubscription: true, ...fields }) })

  it.each([
    null, {}, { accessToken: "", refreshToken: "" }, { accessToken: "  ", refreshToken: " \t" },
    { accessToken: 123, refreshToken: {} }, { refreshToken: "synthetic-refresh-only" },
    { accessToken: "  ", refreshToken: "synthetic-refresh-only" },
  ])("fails closed before machine credential discovery for an extra account with %j", async credential => {
    const ctx = makeCtx()
    ctx.account = { instanceId: "factory:synthetic-extra", baseProviderId: "factory" }
    ctx.util.readProviderCredential = vi.fn(() => credential)
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({ access_token: future(), refresh_token: "synthetic-machine-refresh" }))
    ctx.host.fs.exists = vi.fn(ctx.host.fs.exists)
    ctx.host.fs.readText = vi.fn(ctx.host.fs.readText)
    ctx.host.keychain.readGenericPassword.mockReturnValue(JSON.stringify({ access_token: future() }))
    ctx.host.http.request.mockReturnValue(limitsBody({ limits: { standard: { weekly: { usedPercent: 20 } } } }))
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Add this Factory account again")
    expect(ctx.host.fs.exists).not.toHaveBeenCalled()
    expect(ctx.host.fs.readText).not.toHaveBeenCalled()
    expect(ctx.host.env.get).not.toHaveBeenCalled()
    expect(ctx.host.keychain.readGenericPassword).not.toHaveBeenCalled()
    expect(ctx.host.http.request).not.toHaveBeenCalled()
  })

  it.each([null, "synthetic-saved-refresh"])("uses only the saved extra-account access token with refresh credential %s", async refreshToken => {
    const ctx = makeCtx()
    ctx.account = { instanceId: "factory:synthetic-extra", baseProviderId: "factory" }
    const token = makeJwt(Math.floor(Date.now() / 1000) + 7 * 86400)
    ctx.util.readProviderCredential = vi.fn(() => ({ accessToken: token, refreshToken }))
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({ access_token: future() }))
    ctx.host.fs.exists = vi.fn(ctx.host.fs.exists)
    ctx.host.fs.readText = vi.fn(ctx.host.fs.readText)
    ctx.host.http.request.mockReturnValue(limitsBody({ limits: { standard: { weekly: { usedPercent: 25 } } } }))
    const result = (await loadPlugin()).probe(ctx)
    expect(result.lines.find(line => line.label === "Weekly")?.used).toBe(25)
    expect(ctx.host.http.request).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({
      headers: expect.objectContaining({ Authorization: "Bearer " + token }),
    }))
    expect(ctx.host.fs.exists).not.toHaveBeenCalled()
    expect(ctx.host.fs.readText).not.toHaveBeenCalled()
    expect(ctx.host.env.get).not.toHaveBeenCalled()
    expect(ctx.host.keychain.readGenericPassword).not.toHaveBeenCalled()
  })

  it("retains Droid's machine credential discovery for the base Factory account", async () => {
    const ctx = makeCtx()
    ctx.account = { instanceId: "factory", baseProviderId: "factory" }
    const token = future()
    ctx.util.readProviderCredential = vi.fn(() => null)
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({ access_token: token, refresh_token: "synthetic-droid-refresh" }))
    ctx.host.http.request.mockReturnValue(limitsBody({ limits: { standard: { weekly: { usedPercent: 20 } } } }))
    const result = (await loadPlugin()).probe(ctx)
    expect(result.lines.find(line => line.label === "Weekly")?.used).toBe(20)
    expect(ctx.host.http.request).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({
      headers: expect.objectContaining({ Authorization: "Bearer " + token }),
    }))
  })

  it("reads the Credential Manager login and shows current limits without touching Droid's files", async () => {
    const ctx = makeCtx()
    const login = makeEncryptedAuthV2({
      access_token: future(), refresh_token: "droid-owned", active_organization_id: "org_1",
    })
    ctx.host.fs.writeText("~/.factory/auth.v2.keyring", login.envelope)
    ctx.host.fs.writeText.mockClear()
    ctx.host.keychain.readGenericPassword.mockImplementation((service, account) =>
      service === "Factory CLI" && account === "auth-encryption-key" ? login.keyB64 : null)
    ctx.host.http.request.mockReturnValue(limitsBody({ limits: { standard: {
      fiveHour: { usedPercent: 0, windowEnd: null },
      weekly: { usedPercent: 104, windowEnd: "2026-11-24T02:54:20.580Z" },
      monthly: { usedPercent: 11, unlimited: true },
    } } }))

    const result = (await loadPlugin()).probe(ctx)
    expect(result.lines.map((line) => [line.label, line.used])).toEqual([["Session", 0], ["Weekly", 100]])
    expect(result.lines[1].resetsAt).toBe("2026-11-24T02:54:20.580Z")
    expect(ctx.host.http.request).toHaveBeenCalledTimes(1)
    const request = ctx.host.http.request.mock.calls[0][0]
    expect(request.url).toContain("/api/billing/limits")
    expect(request.headers["X-Factory-Org-Id"]).toBe("org_1")
    expect(ctx.host.fs.writeText).not.toHaveBeenCalled()
  })

  it.each([
    ["is expired", -60, 200],
    ["is rejected", 3600, 401],
  ])("asks to open Droid, and never renews its login, when it %s", async (_name, offset, status) => {
    const ctx = makeCtx()
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({
      access_token: makeJwt(Math.floor(Date.now() / 1000) + offset), refresh_token: "droid-owned",
    }))
    ctx.host.fs.writeText.mockClear()
    ctx.host.http.request.mockReturnValue({ status, bodyText: "{}" })
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Open Droid, then refresh")
    expect(ctx.host.http.request.mock.calls.some(([req]) => req.url.includes("workos.com"))).toBe(false)
    expect(ctx.host.fs.writeText).not.toHaveBeenCalled()
  })

  it("says so when the account has no quota", async () => {
    const ctx = makeCtx()
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({ access_token: future() }))
    ctx.host.http.request.mockReturnValue(limitsBody({ usesTokenRateLimitsBilling: false, hasActiveSubscription: false }))
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("did not report a quota")
  })

  it("throws when auth json is invalid", async () => {
    const ctx = makeCtx()
    ctx.host.fs.writeText("~/.factory/auth.json", "{bad")
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Not logged in")
  })

  it("throws when auth lacks access_token", async () => {
    const ctx = makeCtx()
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({ refresh_token: "refresh" }))
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Open Droid")
  })

  it("loads auth from auth.encrypted when auth.json is missing", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    ctx.host.fs.writeText("~/.factory/auth.encrypted", JSON.stringify({
      access_token: makeJwt(futureExp),
      refresh_token: "refresh",
    }))
    ctx.host.http.request.mockReturnValue({
      status: 200,
      headers: {},
      bodyText: JSON.stringify({
        usage: {
          startDate: 1770623326000,
          endDate: 1772956800000,
          standard: { orgTotalTokensUsed: 123, totalAllowance: 20000000 },
          premium: { orgTotalTokensUsed: 0, totalAllowance: 0 },
        },
      }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    expect(result.lines.find((line) => line.label === "Standard")).toBeTruthy()
  })

  it("loads auth from auth.v2.file when present", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    const authV2 = makeEncryptedAuthV2({
      access_token: makeJwt(futureExp),
      refresh_token: "refresh",
    })
    ctx.host.fs.writeText("~/.factory/auth.v2.file", authV2.envelope)
    ctx.host.fs.writeText("~/.factory/auth.v2.key", authV2.keyB64)
    ctx.host.http.request.mockReturnValue({
      status: 200,
      headers: {},
      bodyText: JSON.stringify({
        usage: {
          startDate: 1770623326000,
          endDate: 1772956800000,
          standard: { orgTotalTokensUsed: 456, totalAllowance: 20000000 },
          premium: { orgTotalTokensUsed: 0, totalAllowance: 0 },
        },
      }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    expect(result.lines.find((line) => line.label === "Standard")).toBeTruthy()
  })

  it("prefers auth.v2.file over expired auth.encrypted", async () => {
    const ctx = makeCtx()
    const pastExp = Math.floor(Date.now() / 1000) - 1000
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    const authV2 = makeEncryptedAuthV2({
      access_token: makeJwt(futureExp),
      refresh_token: "refresh",
    })
    ctx.host.fs.writeText("~/.factory/auth.v2.file", authV2.envelope)
    ctx.host.fs.writeText("~/.factory/auth.v2.key", authV2.keyB64)
    ctx.host.fs.writeText("~/.factory/auth.encrypted", JSON.stringify({
      access_token: makeJwt(pastExp),
      refresh_token: "stale-refresh",
    }))
    ctx.host.http.request.mockReturnValue({
      status: 200,
      headers: {},
      bodyText: JSON.stringify({
        usage: {
          startDate: 1770623326000,
          endDate: 1772956800000,
          standard: { orgTotalTokensUsed: 789, totalAllowance: 20000000 },
          premium: { orgTotalTokensUsed: 0, totalAllowance: 0 },
        },
      }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    expect(result.lines.find((line) => line.label === "Standard")).toBeTruthy()
    expect(ctx.host.http.request).not.toHaveBeenCalledWith(
      expect.objectContaining({ url: expect.stringContaining("workos.com") }),
    )
  })

  it("falls back to auth.encrypted when auth.v2.file cannot be decrypted", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    ctx.host.fs.writeText("~/.factory/auth.v2.file", "bad:envelope")
    ctx.host.fs.writeText("~/.factory/auth.v2.key", "bad-key")
    ctx.host.fs.writeText("~/.factory/auth.encrypted", JSON.stringify({
      access_token: makeJwt(futureExp),
      refresh_token: "refresh",
    }))
    ctx.host.http.request.mockReturnValue({
      status: 200,
      headers: {},
      bodyText: JSON.stringify({
        usage: {
          startDate: 1770623326000,
          endDate: 1772956800000,
          standard: { orgTotalTokensUsed: 321, totalAllowance: 20000000 },
          premium: { orgTotalTokensUsed: 0, totalAllowance: 0 },
        },
      }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    expect(result.lines.find((line) => line.label === "Standard")).toBeTruthy()
  })

  it("falls back to auth.encrypted when v2 crypto helper is unavailable", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    const authV2 = makeEncryptedAuthV2({
      access_token: makeJwt(futureExp),
      refresh_token: "refresh",
    })
    ctx.host.crypto = null
    ctx.host.fs.writeText("~/.factory/auth.v2.file", authV2.envelope)
    ctx.host.fs.writeText("~/.factory/auth.v2.key", authV2.keyB64)
    ctx.host.fs.writeText("~/.factory/auth.encrypted", JSON.stringify({
      access_token: makeJwt(futureExp),
      refresh_token: "legacy-refresh",
    }))
    ctx.host.http.request.mockReturnValue({
      status: 200,
      headers: {},
      bodyText: JSON.stringify({
        usage: {
          startDate: 1770623326000,
          endDate: 1772956800000,
          standard: { orgTotalTokensUsed: 654, totalAllowance: 20000000 },
          premium: { orgTotalTokensUsed: 0, totalAllowance: 0 },
        },
      }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    expect(result.lines.find((line) => line.label === "Standard")).toBeTruthy()
  })

  it("falls back to auth.encrypted when auth.v2.file decrypts to invalid auth data", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    const authV2 = makeEncryptedAuthV2({ foo: "bar" })
    ctx.host.fs.writeText("~/.factory/auth.v2.file", authV2.envelope)
    ctx.host.fs.writeText("~/.factory/auth.v2.key", authV2.keyB64)
    ctx.host.fs.writeText("~/.factory/auth.encrypted", JSON.stringify({
      access_token: makeJwt(futureExp),
      refresh_token: "legacy-refresh",
    }))
    ctx.host.http.request.mockReturnValue({
      status: 200,
      headers: {},
      bodyText: JSON.stringify({
        usage: {
          startDate: 1770623326000,
          endDate: 1772956800000,
          standard: { orgTotalTokensUsed: 987, totalAllowance: 20000000 },
          premium: { orgTotalTokensUsed: 0, totalAllowance: 0 },
        },
      }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    expect(result.lines.find((line) => line.label === "Standard")).toBeTruthy()
  })

  it("throws not logged in when auth.v2.file exists without its key", async () => {
    const ctx = makeCtx()
    const authV2 = makeEncryptedAuthV2({
      access_token: makeJwt(Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60),
      refresh_token: "refresh",
    })
    ctx.host.fs.writeText("~/.factory/auth.v2.file", authV2.envelope)

    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Not logged in")
  })

  it("prefers auth.encrypted over stale auth.json when both exist", async () => {
    const ctx = makeCtx()
    const pastExp = Math.floor(Date.now() / 1000) - 1000
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    // Stale auth.json with expired token and dead refresh token
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({
      access_token: makeJwt(pastExp),
      refresh_token: "stale-refresh",
    }))
    // Fresh auth.encrypted written by a recent `droid` login
    ctx.host.fs.writeText("~/.factory/auth.encrypted", JSON.stringify({
      access_token: makeJwt(futureExp),
      refresh_token: "fresh-refresh",
    }))
    ctx.host.http.request.mockReturnValue({
      status: 200,
      headers: {},
      bodyText: JSON.stringify({
        usage: {
          startDate: 1770623326000,
          endDate: 1772956800000,
          standard: { orgTotalTokensUsed: 1000000, totalAllowance: 20000000 },
          premium: { orgTotalTokensUsed: 0, totalAllowance: 0 },
        },
      }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    expect(result.lines.find((line) => line.label === "Standard")).toBeTruthy()
    // Should not have attempted to refresh (fresh token doesn't need it)
    expect(ctx.host.http.request).not.toHaveBeenCalledWith(
      expect.objectContaining({ url: expect.stringContaining("workos.com") }),
    )
  })

  it("loads auth from keychain when auth files are missing", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    ctx.host.keychain.readGenericPassword.mockImplementation((service) => {
      if (service === "Factory Token") {
        return JSON.stringify({
          access_token: makeJwt(futureExp),
          refresh_token: "refresh",
        })
      }
      return null
    })
    ctx.host.http.request.mockReturnValue({
      status: 200,
      headers: {},
      bodyText: JSON.stringify({
        usage: {
          startDate: 1770623326000,
          endDate: 1772956800000,
          standard: { orgTotalTokensUsed: 1, totalAllowance: 20000000 },
          premium: { orgTotalTokensUsed: 0, totalAllowance: 0 },
        },
      }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    expect(result.lines.find((line) => line.label === "Standard")).toBeTruthy()
    expect(ctx.host.keychain.readGenericPassword).toHaveBeenCalledWith("Factory Token")
  })

  it("loads auth from keychain when payload is hex-encoded JSON", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    const payload = JSON.stringify({
      access_token: makeJwt(futureExp),
      refresh_token: "refresh",
    })
    const hexPayload = Buffer.from(payload, "utf8").toString("hex")
    ctx.host.keychain.readGenericPassword.mockImplementation((service) => {
      if (service === "Factory Token") return hexPayload
      return null
    })
    ctx.host.http.request.mockReturnValue({
      status: 200,
      headers: {},
      bodyText: JSON.stringify({
        usage: {
          startDate: 1770623326000,
          endDate: 1772956800000,
          standard: { orgTotalTokensUsed: 9, totalAllowance: 20000000 },
          premium: { orgTotalTokensUsed: 0, totalAllowance: 0 },
        },
      }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    expect(result.lines.find((line) => line.label === "Standard")).toBeTruthy()
  })

  it("skips invalid keychain payload and tries next service", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    ctx.host.keychain.readGenericPassword.mockImplementation((service) => {
      if (service === "Factory Token") return "not-json"
      if (service === "Factory token") {
        return JSON.stringify({
          access_token: makeJwt(futureExp),
          refresh_token: "refresh",
        })
      }
      return null
    })
    ctx.host.http.request.mockReturnValue({
      status: 200,
      headers: {},
      bodyText: JSON.stringify({
        usage: {
          startDate: 1770623326000,
          endDate: 1772956800000,
          standard: { orgTotalTokensUsed: 2, totalAllowance: 20000000 },
          premium: { orgTotalTokensUsed: 0, totalAllowance: 0 },
        },
      }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    expect(result.lines.find((line) => line.label === "Standard")).toBeTruthy()
    expect(ctx.host.keychain.readGenericPassword).toHaveBeenCalledWith("Factory Token")
    expect(ctx.host.keychain.readGenericPassword).toHaveBeenCalledWith("Factory token")
  })

  it("fetches usage and formats standard tokens", async () => {
    const ctx = makeCtx()
    // Token expires in 7 days (no refresh needed)
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({
      access_token: makeJwt(futureExp),
      refresh_token: "refresh",
    }))
    ctx.host.http.request.mockReturnValue({
      status: 200,
      headers: {},
      bodyText: JSON.stringify({
        usage: {
          startDate: 1770623326000,
          endDate: 1772956800000,
          standard: {
            orgTotalTokensUsed: 5000000,
            totalAllowance: 20000000,
          },
          premium: {
            orgTotalTokensUsed: 0,
            totalAllowance: 0,
          },
        },
      }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)

    expect(result.plan).toBe("Pro")
    const standardLine = result.lines.find((line) => line.label === "Standard")
    expect(standardLine).toBeTruthy()
    expect(standardLine.used).toBe(5000000)
    expect(standardLine.limit).toBe(20000000)
  })

  it("shows premium line when premium allowance > 0", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({
      access_token: makeJwt(futureExp),
      refresh_token: "refresh",
    }))
    ctx.host.http.request.mockReturnValue({
      status: 200,
      headers: {},
      bodyText: JSON.stringify({
        usage: {
          startDate: 1770623326000,
          endDate: 1772956800000,
          standard: {
            orgTotalTokensUsed: 10000000,
            totalAllowance: 200000000,
          },
          premium: {
            orgTotalTokensUsed: 1000000,
            totalAllowance: 50000000,
          },
        },
      }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)

    expect(result.plan).toBe("Max")
    const premiumLine = result.lines.find((line) => line.label === "Premium")
    expect(premiumLine).toBeTruthy()
    expect(premiumLine.used).toBe(1000000)
    expect(premiumLine.limit).toBe(50000000)
  })

  it("omits premium line when premium allowance is 0", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({
      access_token: makeJwt(futureExp),
      refresh_token: "refresh",
    }))
    ctx.host.http.request.mockReturnValue({
      status: 200,
      headers: {},
      bodyText: JSON.stringify({
        usage: {
          startDate: 1770623326000,
          endDate: 1772956800000,
          standard: {
            orgTotalTokensUsed: 0,
            totalAllowance: 20000000,
          },
          premium: {
            orgTotalTokensUsed: 0,
            totalAllowance: 0,
          },
        },
      }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)

    const premiumLine = result.lines.find((line) => line.label === "Premium")
    expect(premiumLine).toBeUndefined()
  })

  it("refreshes token when near expiry", async () => {
    const ctx = makeCtx()
    // Token expires in 12 hours (within 24h threshold, needs refresh)
    const nearExp = Math.floor(Date.now() / 1000) + 12 * 60 * 60
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    useAddedAccount(ctx, makeJwt(nearExp))

    let refreshCalled = false
    ctx.host.http.request.mockImplementation((opts) => {
      if (String(opts.url).includes("workos.com")) {
        refreshCalled = true
        return {
          status: 200,
          bodyText: JSON.stringify({
            access_token: makeJwt(futureExp),
            refresh_token: "new-refresh",
          }),
        }
      }
      // Usage request
      expect(opts.headers.Authorization).toContain("Bearer ")
      return {
        status: 200,
        headers: {},
        bodyText: JSON.stringify({
          usage: {
            startDate: 1770623326000,
            endDate: 1772956800000,
            standard: { orgTotalTokensUsed: 0, totalAllowance: 20000000 },
            premium: { orgTotalTokensUsed: 0, totalAllowance: 0 },
          },
        }),
      }
    })

    const plugin = await loadPlugin()
    plugin.probe(ctx)

    expect(refreshCalled).toBe(true)
    expect(ctx.util.writeProviderCredential).toHaveBeenCalledWith({
      accessToken: makeJwt(futureExp),
      refreshToken: "new-refresh",
    })
  })

  it("falls back to existing token when proactive refresh throws", async () => {
    const ctx = makeCtx()
    const nearExp = Math.floor(Date.now() / 1000) + 12 * 60 * 60
    useAddedAccount(ctx, makeJwt(nearExp))

    ctx.host.http.request.mockImplementation((opts) => {
      if (String(opts.url).includes("workos.com")) {
        throw new Error("refresh transport error")
      }
      return {
        status: 200,
        headers: {},
        bodyText: JSON.stringify({
          usage: {
            startDate: 1770623326000,
            endDate: 1772956800000,
            standard: { orgTotalTokensUsed: 0, totalAllowance: 20000000 },
            premium: { orgTotalTokensUsed: 0, totalAllowance: 0 },
          },
        }),
      }
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    expect(result.lines.find((line) => line.label === "Standard")).toBeTruthy()
  })

  it("continues with existing token when proactive refresh returns invalid_grant but token is still valid", async () => {
    const ctx = makeCtx()
    const nearExp = Math.floor(Date.now() / 1000) + 12 * 60 * 60
    const currentToken = makeJwt(nearExp)
    useAddedAccount(ctx, currentToken)

    let usageSawCurrentToken = false
    ctx.host.http.request.mockImplementation((opts) => {
      if (String(opts.url).includes("workos.com")) {
        return {
          status: 400,
          headers: {},
          bodyText: JSON.stringify({
            error: "invalid_grant",
            error_description: "Session has already ended.",
          }),
        }
      }

      usageSawCurrentToken = opts.headers.Authorization === "Bearer " + currentToken
      return {
        status: 200,
        headers: {},
        bodyText: JSON.stringify({
          usage: {
            startDate: 1770623326000,
            endDate: 1772956800000,
            standard: { orgTotalTokensUsed: 0, totalAllowance: 20000000 },
            premium: { orgTotalTokensUsed: 0, totalAllowance: 0 },
          },
        }),
      }
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    expect(result.lines.find((line) => line.label === "Standard")).toBeTruthy()
    expect(usageSawCurrentToken).toBe(true)
  })

  it("throws session expired when refresh fails with 401", async () => {
    const ctx = makeCtx()
    // Token expired
    const pastExp = Math.floor(Date.now() / 1000) - 1000
    useAddedAccount(ctx, makeJwt(pastExp))
    ctx.host.http.request.mockReturnValue({ status: 401, headers: {}, bodyText: "{}" })

    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Session expired")
  })

  it("throws on http errors", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({
      access_token: makeJwt(futureExp),
      refresh_token: "refresh",
    }))
    ctx.host.http.request.mockReturnValue({ status: 500, headers: {}, bodyText: "" })

    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("HTTP 500")
  })

  it("throws on invalid usage response", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({
      access_token: makeJwt(futureExp),
      refresh_token: "refresh",
    }))
    ctx.host.http.request.mockReturnValue({ status: 200, headers: {}, bodyText: "bad json" })

    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Usage response invalid")
  })

  it("throws when usage response missing usage object", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({
      access_token: makeJwt(futureExp),
      refresh_token: "refresh",
    }))
    ctx.host.http.request.mockReturnValue({ status: 200, headers: {}, bodyText: JSON.stringify({}) })

    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Usage response missing data")
  })

  it("returns no usage data badge when standard is missing", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({
      access_token: makeJwt(futureExp),
      refresh_token: "refresh",
    }))
    ctx.host.http.request.mockReturnValue({
      status: 200,
      headers: {},
      bodyText: JSON.stringify({
        usage: {
          startDate: 1770623326000,
          endDate: 1772956800000,
        },
      }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)

    expect(result.lines[0].label).toBe("Status")
    expect(result.lines[0].text).toBe("No usage data")
  })

  it("throws on usage request failures", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({
      access_token: makeJwt(futureExp),
      refresh_token: "refresh",
    }))
    ctx.host.http.request.mockImplementation(() => {
      throw new Error("network error")
    })

    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Usage request failed")
  })

  it("throws specific error when post-refresh usage request fails", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    useAddedAccount(ctx, makeJwt(futureExp))

    let usageCalls = 0
    ctx.host.http.request.mockImplementation((opts) => {
      if (String(opts.url).includes("workos.com")) {
        return {
          status: 200,
          bodyText: JSON.stringify({
            access_token: makeJwt(futureExp),
            refresh_token: "new-refresh",
          }),
        }
      }
      usageCalls++
      if (usageCalls === 1) return { status: 401, headers: {}, bodyText: "" }
      throw new Error("network after refresh")
    })

    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Usage request failed after refresh")
  })

  it("throws generic usage request failure when retry helper throws", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({
      access_token: makeJwt(futureExp),
      refresh_token: "refresh",
    }))
    ctx.util.retryOnceOnAuth = () => {
      throw new Error("unexpected retry helper error")
    }

    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Usage request failed. Check your connection.")
  })

  it("retries on 401 and succeeds after refresh", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    useAddedAccount(ctx, makeJwt(futureExp))

    let usageCalls = 0
    ctx.host.http.request.mockImplementation((opts) => {
      if (String(opts.url).includes("workos.com")) {
        return {
          status: 200,
          bodyText: JSON.stringify({
            access_token: makeJwt(futureExp),
            refresh_token: "new-refresh",
          }),
        }
      }
      usageCalls++
      if (usageCalls === 1) {
        return { status: 401, headers: {}, bodyText: "" }
      }
      return {
        status: 200,
        headers: {},
        bodyText: JSON.stringify({
          usage: {
            startDate: 1770623326000,
            endDate: 1772956800000,
            standard: { orgTotalTokensUsed: 0, totalAllowance: 20000000 },
            premium: { orgTotalTokensUsed: 0, totalAllowance: 0 },
          },
        }),
      }
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)

    expect(usageCalls).toBe(2)
    expect(result.lines.find((line) => line.label === "Standard")).toBeTruthy()
  })

  it("throws token expired after retry still fails", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    useAddedAccount(ctx, makeJwt(futureExp))

    let usageCalls = 0
    ctx.host.http.request.mockImplementation((opts) => {
      if (String(opts.url).includes("workos.com")) {
        return {
          status: 200,
          bodyText: JSON.stringify({
            access_token: makeJwt(futureExp),
            refresh_token: "new-refresh",
          }),
        }
      }
      usageCalls++
      return { status: 403, headers: {}, bodyText: "" }
    })

    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Add this Factory account again")
  })

  it("retries with GET when POST returns 405", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({
      access_token: makeJwt(futureExp),
      refresh_token: "refresh",
    }))

    let calls = []
    ctx.host.http.request.mockImplementation((opts) => {
      calls.push(opts)
      if (opts.method === "POST" && String(opts.url).includes("usage")) {
        return { status: 405, headers: {}, bodyText: "" }
      }
      if (String(opts.url).includes("/billing/limits")) return { status: 404, headers: {}, bodyText: "" }
      if (opts.method === "GET" && String(opts.url).includes("usage")) {
        return {
          status: 200,
          headers: {},
          bodyText: JSON.stringify({
            usage: {
              startDate: 1770623326000,
              endDate: 1772956800000,
              standard: { orgTotalTokensUsed: 100, totalAllowance: 20000000 },
              premium: { orgTotalTokensUsed: 0, totalAllowance: 0 },
            },
          }),
        }
      }
      return { status: 500, headers: {}, bodyText: "" }
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    expect(result.lines.find((line) => line.label === "Standard")).toBeTruthy()
    const usageCalls = calls.filter((c) => String(c.url).includes("usage"))
    expect(usageCalls).toHaveLength(2)
    expect(usageCalls[0].method).toBe("POST")
    expect(usageCalls[1].method).toBe("GET")
    expect(usageCalls[1].headers.Authorization).toContain("Bearer ")
  })

  it("infers Basic plan from low allowance", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({
      access_token: makeJwt(futureExp),
      refresh_token: "refresh",
    }))
    ctx.host.http.request.mockReturnValue({
      status: 200,
      headers: {},
      bodyText: JSON.stringify({
        usage: {
          startDate: 1770623326000,
          endDate: 1772956800000,
          standard: {
            orgTotalTokensUsed: 0,
            totalAllowance: 1000000,
          },
          premium: {
            orgTotalTokensUsed: 0,
            totalAllowance: 0,
          },
        },
      }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)

    expect(result.plan).toBe("Basic")
  })

  it("includes resetsAt and periodDurationMs from usage dates", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({
      access_token: makeJwt(futureExp),
      refresh_token: "refresh",
    }))
    const startDate = 1770623326000
    const endDate = 1772956800000
    ctx.host.http.request.mockReturnValue({
      status: 200,
      headers: {},
      bodyText: JSON.stringify({
        usage: {
          startDate,
          endDate,
          standard: {
            orgTotalTokensUsed: 0,
            totalAllowance: 20000000,
          },
          premium: {
            orgTotalTokensUsed: 0,
            totalAllowance: 0,
          },
        },
      }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)

    const standardLine = result.lines.find((line) => line.label === "Standard")
    expect(standardLine.resetsAt).toBeTruthy()
    expect(standardLine.periodDurationMs).toBe(endDate - startDate)
  })

  it("loads direct JWT auth payloads from plain text and quoted JSON strings", async () => {
    const jwt = "header.payload.signature"

    const runCase = async (rawAuth) => {
      const ctx = makeCtx()
      ctx.host.fs.writeText("~/.factory/auth.json", rawAuth)
      ctx.host.http.request.mockReturnValue({
        status: 200,
        headers: {},
        bodyText: JSON.stringify({
          usage: {
            startDate: 1770623326000,
            endDate: 1772956800000,
            standard: { orgTotalTokensUsed: 0, totalAllowance: 20000000 },
            premium: { orgTotalTokensUsed: 0, totalAllowance: 0 },
          },
        }),
      })

      delete globalThis.__openusage_plugin
      vi.resetModules()
      const plugin = await loadPlugin()
      const result = plugin.probe(ctx)
      expect(result.lines.find((line) => line.label === "Standard")).toBeTruthy()
    }

    await runCase(jwt)
    await runCase(JSON.stringify(jwt))
  })

  it("supports uppercase 0X-prefixed hex payload without TextDecoder", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    const payload = JSON.stringify({ access_token: makeJwt(futureExp), refresh_token: "refresh" })
    const hexPayload = "0X" + Buffer.from(payload, "utf8").toString("hex").toUpperCase()
    ctx.host.keychain.readGenericPassword.mockImplementation((service) => {
      if (service === "Factory Token") return hexPayload
      return null
    })
    const originalTextDecoder = globalThis.TextDecoder
    globalThis.TextDecoder = undefined
    try {
      ctx.host.http.request.mockReturnValue({
        status: 200,
        headers: {},
        bodyText: JSON.stringify({
          usage: {
            startDate: 1770623326000,
            endDate: 1772956800000,
            standard: { orgTotalTokensUsed: 0, totalAllowance: 20000000 },
            premium: { orgTotalTokensUsed: 0, totalAllowance: 0 },
          },
        }),
      })
      const plugin = await loadPlugin()
      const result = plugin.probe(ctx)
      expect(result.lines.find((line) => line.label === "Standard")).toBeTruthy()
    } finally {
      globalThis.TextDecoder = originalTextDecoder
    }
  })

  it("throws when keychain API is unavailable and files are missing", async () => {
    const ctx = makeCtx()
    ctx.host.keychain = null
    const plugin = await loadPlugin()
    expect(() => plugin.probe(ctx)).toThrow("Not logged in")
  })

  it("continues with existing token when refresh cannot produce a new token", async () => {
    const nearExp = Math.floor(Date.now() / 1000) + 12 * 60 * 60

    const runCase = async (refreshResp) => {
      const ctx = makeCtx()
      useAddedAccount(ctx, makeJwt(nearExp))
      ctx.host.http.request.mockImplementation((opts) => {
        if (String(opts.url).includes("workos.com")) return refreshResp
        return {
          status: 200,
          headers: {},
          bodyText: JSON.stringify({
            usage: {
              startDate: 1770623326000,
              endDate: 1772956800000,
              standard: { orgTotalTokensUsed: 0, totalAllowance: 20000000 },
              premium: { orgTotalTokensUsed: 0, totalAllowance: 0 },
            },
          }),
        }
      })

      delete globalThis.__openusage_plugin
      vi.resetModules()
      const plugin = await loadPlugin()
      const result = plugin.probe(ctx)
      expect(result.lines.find((line) => line.label === "Standard")).toBeTruthy()
    }

    await runCase({ status: 500, headers: {}, bodyText: "" })
    await runCase({ status: 200, headers: {}, bodyText: "not-json" })
    await runCase({ status: 200, headers: {}, bodyText: JSON.stringify({}) })
  })

  it("skips refresh when refresh token is missing and uses existing access token", async () => {
    const ctx = makeCtx()
    const nearExp = Math.floor(Date.now() / 1000) + 12 * 60 * 60
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({
      access_token: makeJwt(nearExp),
    }))
    ctx.host.http.request.mockReturnValue({
      status: 200,
      headers: {},
      bodyText: JSON.stringify({
        usage: {
          startDate: 1770623326000,
          endDate: 1772956800000,
          standard: { orgTotalTokensUsed: 1, totalAllowance: 20000000 },
          premium: { orgTotalTokensUsed: 0, totalAllowance: 0 },
        },
      }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    expect(result.lines.find((line) => line.label === "Standard")).toBeTruthy()
  })

  it("handles usage dates and counters when optional values are missing", async () => {
    const ctx = makeCtx()
    const futureExp = Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60
    ctx.host.fs.writeText("~/.factory/auth.json", JSON.stringify({
      access_token: makeJwt(futureExp),
      refresh_token: "refresh",
    }))
    ctx.host.http.request.mockReturnValue({
      status: 200,
      headers: {},
      bodyText: JSON.stringify({
        usage: {
          startDate: "n/a",
          endDate: "n/a",
          standard: {
            // Missing orgTotalTokensUsed should fall back to 0
            totalAllowance: 0,
          },
          premium: {
            orgTotalTokensUsed: 0,
            totalAllowance: 0,
          },
        },
      }),
    })

    const plugin = await loadPlugin()
    const result = plugin.probe(ctx)
    const standardLine = result.lines.find((line) => line.label === "Standard")
    expect(standardLine).toBeTruthy()
    expect(standardLine.used).toBe(0)
    expect(standardLine.resetsAt).toBeUndefined()
    expect(standardLine.periodDurationMs).toBeUndefined()
    expect(result.plan).toBeNull()
  })
})
