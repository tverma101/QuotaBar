(function () {
  // Droid encrypts its login; the key sits in the OS keyring, or beside the file when that is off.
  const AUTH_V2_STORES = [
    { path: "~/.factory/auth.v2.keyring", keyService: "Factory CLI", keyAccount: "auth-encryption-key" },
    { path: "~/.factory/auth.v2.file", keyPath: "~/.factory/auth.v2.key" },
  ]
  const AUTH_PATHS = ["~/.factory/auth.encrypted", "~/.factory/auth.json"]
  const KEYCHAIN_SERVICES = ["Factory Token", "Factory token", "Factory Auth", "Droid Auth"]
  const WORKOS_CLIENT_ID = "client_01HNM792M5G5G1A2THWPXKFMXB"
  const WORKOS_AUTH_URL = "https://api.workos.com/user_management/authenticate"
  const LIMITS_URL = "https://api.factory.ai/api/billing/limits"
  const USAGE_URL = "https://api.factory.ai/api/organization/subscription/usage"
  const HOUR_MS = 60 * 60 * 1000
  const DAY_MS = 24 * HOUR_MS
  const LOGIN_EXPIRED = "Droid's sign-in expired. Open Droid, then refresh this card."
  const TOKEN_REFRESH_THRESHOLD_MS = 24 * 60 * 60 * 1000 // 24 hours before expiry

  function decodeHexUtf8(hex) {
    try {
      const bytes = []
      for (let i = 0; i < hex.length; i += 2) {
        bytes.push(parseInt(hex.slice(i, i + 2), 16))
      }

      if (typeof TextDecoder !== "undefined") {
        try {
          return new TextDecoder("utf-8", { fatal: false }).decode(new Uint8Array(bytes))
        } catch {}
      }

      let escaped = ""
      for (const b of bytes) {
        const h = b.toString(16)
        escaped += "%" + (h.length === 1 ? "0" + h : h)
      }
      return decodeURIComponent(escaped)
    } catch {
      return null
    }
  }

  function tryParseAuthJson(ctx, text) {
    if (!text) return null
    const parsed = ctx.util.tryParseJson(text)
    if (parsed !== null) return parsed

    // Some keychain payloads can be returned as hex-encoded UTF-8 bytes.
    let hex = String(text).trim()
    if (hex.startsWith("0x") || hex.startsWith("0X")) hex = hex.slice(2)
    if (!hex || hex.length % 2 !== 0) return null
    if (!/^[0-9a-fA-F]+$/.test(hex)) return null

    const decoded = decodeHexUtf8(hex)
    if (!decoded) return null
    return ctx.util.tryParseJson(decoded)
  }

  function looksLikeJwt(value) {
    return /^[A-Za-z0-9\-_]+\.[A-Za-z0-9\-_]+\.[A-Za-z0-9\-_]+$/.test(value)
  }

  function normalizeAuthPayload(raw, opts) {
    const allowPartial = Boolean(opts && opts.allowPartial)
    if (!raw || typeof raw !== "object") return null

    const accessToken =
      raw.access_token ||
      raw.accessToken ||
      (raw.tokens && (raw.tokens.access_token || raw.tokens.accessToken))

    const refreshToken =
      raw.refresh_token ||
      raw.refreshToken ||
      (raw.tokens && (raw.tokens.refresh_token || raw.tokens.refreshToken))

    const hasAccess = typeof accessToken === "string" && accessToken
    const hasRefresh = typeof refreshToken === "string" && refreshToken
    if (!hasAccess && !(allowPartial && hasRefresh)) return null

    return {
      organization_id: typeof raw.active_organization_id === "string" ? raw.active_organization_id : null,
      access_token: hasAccess ? accessToken : null,
      refresh_token: hasRefresh ? refreshToken : null,
    }
  }

  function parseAuthPayload(ctx, rawText, opts) {
    const parsed = tryParseAuthJson(ctx, rawText)
    const normalized = normalizeAuthPayload(parsed, opts)
    if (normalized) return normalized

    if (typeof parsed === "string" && looksLikeJwt(parsed)) {
      return { access_token: parsed, refresh_token: null }
    }

    const direct = String(rawText || "").trim()
    if (looksLikeJwt(direct)) {
      return { access_token: direct, refresh_token: null }
    }

    return null
  }

  function loadAuthFromV2(ctx, store) {
    if (!ctx.host.crypto || typeof ctx.host.crypto.decryptAes256Gcm !== "function") return null
    if (!ctx.host.fs.exists(store.path)) return null
    try {
      const key = store.keyPath
        ? ctx.host.fs.readText(store.keyPath)
        : ctx.host.keychain.readGenericPassword(store.keyService, store.keyAccount)
      const decrypted = ctx.host.crypto.decryptAes256Gcm(ctx.host.fs.readText(store.path), key)
      const auth = parseAuthPayload(ctx, decrypted, { allowPartial: true })
      if (auth) {
        ctx.host.log.info("auth loaded from file: " + store.path)
        return { auth, source: "file-v2" }
      }
      ctx.host.log.warn("auth file exists but has no valid auth payload: " + store.path)
    } catch (e) {
      ctx.host.log.warn("auth file read failed: " + store.path + ": " + String(e))
    }
    return null
  }

  function loadAuthFromFiles(ctx) {
    for (const store of AUTH_V2_STORES) {
      const v2Auth = loadAuthFromV2(ctx, store)
      if (v2Auth) return v2Auth
    }

    for (const authPath of AUTH_PATHS) {
      if (!ctx.host.fs.exists(authPath)) continue

      try {
        const text = ctx.host.fs.readText(authPath)
        const auth = parseAuthPayload(ctx, text, { allowPartial: true })
        if (!auth) {
          ctx.host.log.warn("auth file exists but has no valid auth payload: " + authPath)
          continue
        }
        ctx.host.log.info("auth loaded from file: " + authPath)
        return { auth, source: "file" }
      } catch (e) {
        ctx.host.log.warn("auth file read failed: " + String(e))
      }
    }

    return null
  }

  function loadAuthFromKeychain(ctx) {
    if (!ctx.host.keychain || typeof ctx.host.keychain.readGenericPassword !== "function") {
      return null
    }

    for (const service of KEYCHAIN_SERVICES) {
      try {
        const value = ctx.host.keychain.readGenericPassword(service)
        if (!value) continue

        const auth = parseAuthPayload(ctx, value)
        if (!auth) {
          ctx.host.log.warn("keychain has data but no valid auth payload: " + service)
          continue
        }

        ctx.host.log.info("auth loaded from keychain: " + service)
        return { auth, source: "keychain" }
      } catch (e) {
        ctx.host.log.info("keychain read failed (may not exist): " + String(e))
      }
    }

    return null
  }

  function loadAuthFromProviderAccount(ctx) {
    const credential = ctx.util.readProviderCredential && ctx.util.readProviderCredential()
    if (!credential) return null
    const auth = normalizeAuthPayload(
      {
        accessToken: typeof credential.accessToken === "string" ? credential.accessToken.trim() : null,
        refreshToken: typeof credential.refreshToken === "string" ? credential.refreshToken.trim() : null,
      },
      { allowPartial: true },
    )
    if (!auth) return null
    return { auth, source: "provider-account" }
  }

  function loadAuth(ctx) {
    const providerAuth = loadAuthFromProviderAccount(ctx)
    if (providerAuth) return providerAuth

    // A separately configured account must never borrow Droid's machine login.
    if (ctx.account?.instanceId && ctx.account.instanceId !== "factory") {
      throw "No saved sign-in. Add this Factory account again."
    }

    const fileAuth = loadAuthFromFiles(ctx)
    if (fileAuth) return fileAuth

    const keychainAuth = loadAuthFromKeychain(ctx)
    if (keychainAuth) return keychainAuth

    ctx.host.log.warn("no readable Droid sign-in in ~/.factory or the system keyring")
    return null
  }

  function getAccessTokenExpiryMs(ctx, accessToken) {
    const payload = ctx.jwt.decodePayload(accessToken)
    return payload && typeof payload.exp === "number" ? payload.exp * 1000 : null
  }

  function needsRefresh(ctx, accessToken, nowMs) {
    return ctx.util.needsRefreshByExpiry({
      nowMs,
      expiresAtMs: getAccessTokenExpiryMs(ctx, accessToken),
      bufferMs: TOKEN_REFRESH_THRESHOLD_MS,
    })
  }

  function canUseExistingAccessToken(ctx, accessToken, nowMs) {
    const expiresAtMs = getAccessTokenExpiryMs(ctx, accessToken)
    return typeof expiresAtMs === "number" && nowMs < expiresAtMs
  }

  function refreshToken(ctx, authState) {
    const auth = authState.auth
    // Droid's refresh token rotates on use. Renewing it here would sign the CLI out, so only
    // accounts added to QuotaBar itself are renewed.
    if (authState.source !== "provider-account") return null
    if (!auth.refresh_token) {
      ctx.host.log.warn("refresh skipped: no refresh token")
      return null
    }

    ctx.host.log.info("attempting token refresh via WorkOS")
    try {
      const resp = ctx.util.request({
        method: "POST",
        url: WORKOS_AUTH_URL,
        headers: { "Content-Type": "application/x-www-form-urlencoded" },
        bodyText:
          "grant_type=refresh_token" +
          "&refresh_token=" + encodeURIComponent(auth.refresh_token) +
          "&client_id=" + encodeURIComponent(WORKOS_CLIENT_ID),
        timeoutMs: 15000,
      })

      if (resp.status === 400 || resp.status === 401) {
        ctx.host.log.error("refresh failed: status=" + resp.status)
        throw "Session expired. Add this Factory account again."
      }
      if (resp.status < 200 || resp.status >= 300) {
        ctx.host.log.warn("refresh returned unexpected status: " + resp.status)
        return null
      }

      const body = ctx.util.tryParseJson(resp.bodyText)
      if (!body) {
        ctx.host.log.warn("refresh response not valid JSON")
        return null
      }
      const newAccessToken = body.access_token
      if (!newAccessToken) {
        ctx.host.log.warn("refresh response missing access_token")
        return null
      }

      // Update auth object with new tokens
      auth.access_token = newAccessToken
      if (body.refresh_token) {
        auth.refresh_token = body.refresh_token
      }

      // Save updated auth
      ctx.util.writeProviderCredential({
        accessToken: auth.access_token,
        refreshToken: auth.refresh_token,
      })
      ctx.host.log.info("refresh succeeded")

      return newAccessToken
    } catch (e) {
      if (typeof e === "string") throw e
      ctx.host.log.error("refresh exception: " + String(e))
      return null
    }
  }

  function send(ctx, method, url, accessToken, organizationId) {
    const headers = {
      Authorization: "Bearer " + accessToken,
      Accept: "application/json",
      "User-Agent": "QuotaBar",
    }
    if (organizationId && /^[\x21-\x7e]+$/.test(organizationId)) headers["X-Factory-Org-Id"] = organizationId
    const request = { method, url, headers, timeoutMs: 10000 }
    if (method === "POST") {
      headers["Content-Type"] = "application/json"
      request.bodyText = JSON.stringify({ useCache: true })
    }
    return ctx.util.request(request)
  }

  /** Current plans report rolling limits; plans without them still use the token-allowance endpoint. */
  function fetchUsage(ctx, accessToken, organizationId) {
    const limits = send(ctx, "GET", LIMITS_URL, accessToken, organizationId)
    if (limits.status !== 404) {
      if (limits.status < 200 || limits.status >= 300) return limits
      const data = ctx.util.tryParseJson(limits.bodyText)
      if (!data || data.usesTokenRateLimitsBilling !== false) return limits
      if (!data.hasActiveSubscription) throw "Factory did not report a quota for this account."
    }
    const usage = send(ctx, "POST", USAGE_URL, accessToken, organizationId)
    return usage.status === 405 ? send(ctx, "GET", USAGE_URL, accessToken, organizationId) : usage
  }

  function limitLines(ctx, limits) {
    const pool = limits && limits.standard
    if (!pool) throw "Usage response missing data. Try again later."
    const lines = []
    const windows = [
      ["Session", pool.fiveHour, 5 * HOUR_MS],
      ["Weekly", pool.weekly, 7 * DAY_MS],
      ["Monthly", pool.monthly, 30 * DAY_MS],
    ]
    for (const [label, window, periodDurationMs] of windows) {
      if (!window || window.unlimited === true) continue
      if (typeof window.usedPercent !== "number") throw "Usage response invalid. Try again later."
      lines.push(ctx.line.progress({
        label,
        used: Math.min(100, Math.max(0, window.usedPercent)),
        limit: 100,
        format: { kind: "percent" },
        resetsAt: window.windowEnd ? ctx.util.toIso(window.windowEnd) : null,
        periodDurationMs,
      }))
    }
    if (!lines.length) throw "Factory did not report a quota for this account."
    return lines
  }

  function probe(ctx) {
    const authState = loadAuth(ctx)
    if (!authState) {
      ctx.host.log.error("probe failed: not logged in")
      throw "Not logged in. Run `droid` to authenticate."
    }

    const auth = authState.auth
    if (!auth.access_token) {
      ctx.host.log.error("probe failed: no access_token in auth data")
      throw authState.source === "provider-account"
        ? "This account has no access token. Add this Factory account again."
        : LOGIN_EXPIRED
    }

    let accessToken = auth.access_token

    // Check if token needs refresh
    const nowMs = Date.now()
    if (authState.source !== "provider-account") {
      const expiresAtMs = getAccessTokenExpiryMs(ctx, accessToken)
      if (expiresAtMs !== null && nowMs >= expiresAtMs) throw LOGIN_EXPIRED
    } else if (needsRefresh(ctx, accessToken, nowMs)) {
      ctx.host.log.info("token near expiry, refreshing")
      try {
        const refreshed = refreshToken(ctx, authState)
        if (refreshed) {
          accessToken = refreshed
        } else {
          ctx.host.log.warn("proactive refresh failed, trying with existing token")
        }
      } catch (e) {
        if (!canUseExistingAccessToken(ctx, accessToken, nowMs)) throw e
        ctx.host.log.warn("proactive refresh failed but access token is still valid, trying existing token")
      }
    }

    let resp
    let didRefresh = false
    try {
      resp = ctx.util.retryOnceOnAuth({
        request: (token) => {
          try {
            return fetchUsage(ctx, token || accessToken, auth.organization_id)
          } catch (e) {
            if (typeof e === "string") throw e
            ctx.host.log.error("usage request exception: " + String(e))
            if (didRefresh) {
              throw "Usage request failed after refresh. Try again."
            }
            throw "Usage request failed. Check your connection."
          }
        },
        refresh: () => {
          ctx.host.log.info("usage returned 401, attempting refresh")
          didRefresh = true
          return refreshToken(ctx, authState)
        },
      })
    } catch (e) {
      if (typeof e === "string") throw e
      ctx.host.log.error("usage request failed: " + String(e))
      throw "Usage request failed. Check your connection."
    }

    if (ctx.util.isAuthStatus(resp.status)) {
      ctx.host.log.error("usage returned auth error after all retries: status=" + resp.status)
      throw authState.source === "provider-account"
        ? "Session expired. Add this Factory account again."
        : LOGIN_EXPIRED
    }

    if (resp.status < 200 || resp.status >= 300) {
      ctx.host.log.error("usage returned error: status=" + resp.status)
      throw "Usage request failed (HTTP " + String(resp.status) + "). Try again later."
    }

    ctx.host.log.info("usage fetch succeeded")

    const data = ctx.util.tryParseJson(resp.bodyText)
    if (data === null) {
      throw "Usage response invalid. Try again later."
    }

    if (data.usesTokenRateLimitsBilling === true) return { plan: null, lines: limitLines(ctx, data.limits) }

    const usage = data.usage
    if (!usage) {
      throw "Usage response missing data. Try again later."
    }

    const lines = []

    // Calculate reset time and period from usage dates
    const endDate = usage.endDate
    const startDate = usage.startDate
    const resetsAt = typeof endDate === "number" ? ctx.util.toIso(endDate) : null
    const periodDurationMs = (typeof endDate === "number" && typeof startDate === "number")
      ? (endDate - startDate)
      : null

    // Standard tokens (primary line)
    const standard = usage.standard
    if (standard && typeof standard.totalAllowance === "number") {
      const used = standard.orgTotalTokensUsed || 0
      const limit = standard.totalAllowance
      lines.push(ctx.line.progress({
        label: "Standard",
        used: used,
        limit: limit,
        format: { kind: "count", suffix: "tokens" },
        resetsAt: resetsAt,
        periodDurationMs: periodDurationMs,
      }))
    }

    // Premium tokens (detail line, only if plan includes premium)
    const premium = usage.premium
    if (premium && typeof premium.totalAllowance === "number" && premium.totalAllowance > 0) {
      const used = premium.orgTotalTokensUsed || 0
      const limit = premium.totalAllowance
      lines.push(ctx.line.progress({
        label: "Premium",
        used: used,
        limit: limit,
        format: { kind: "count", suffix: "tokens" },
        resetsAt: resetsAt,
        periodDurationMs: periodDurationMs,
      }))
    }

    // Infer plan from allowance
    let plan = null
    if (standard && typeof standard.totalAllowance === "number") {
      const allowance = standard.totalAllowance
      if (allowance >= 200000000) {
        plan = "Max"
      } else if (allowance >= 20000000) {
        plan = "Pro"
      } else if (allowance > 0) {
        plan = "Basic"
      }
    }

    if (lines.length === 0) {
      lines.push(ctx.line.badge({ label: "Status", text: "No usage data", color: "#a3a3a3" }))
    }

    return { plan: plan, lines: lines }
  }

  globalThis.__openusage_plugin = { id: "factory", probe }
})()
