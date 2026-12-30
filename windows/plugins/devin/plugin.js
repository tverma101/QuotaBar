(function () {
  var CLOUD_SERVICE = "exa.seat_management_pb.SeatManagementService"
  var DEFAULT_API_SERVER_URL = "https://server.codeium.com"
  var CLOUD_COMPAT_VERSION = "1.108.2"
  // Windows uses Roaming AppData first. Keep older Local AppData and Unix paths as fallbacks.
  // Legacy cognition CLI dir kept during migration (docs.devin.ai/cli/changelog/stable).
  var CREDENTIALS_PATHS = [
    "~/.local/share/devin/credentials.toml",
    "~/AppData/Local/devin/credentials.toml",
    "~/.local/share/cognition/credentials.toml",
    "~/AppData/Local/cognition/credentials.toml",
  ]
  // Devin Desktop FAQ: Devin app data under Devin/; legacy Windsurf/ still read.
  var APP_STATE_VARIANTS = [
    {
      source: "Devin app",
      appSupportRel: "Devin/User/globalStorage/state.vscdb",
      stateDbFallback:
        "~/Library/Application Support/Devin/User/globalStorage/state.vscdb",
    },
    {
      source: "Devin - Next app",
      appSupportRel: "Devin - Next/User/globalStorage/state.vscdb",
      stateDbFallback:
        "~/Library/Application Support/Devin - Next/User/globalStorage/state.vscdb",
    },
    {
      source: "Devin app (legacy Windsurf)",
      appSupportRel: "Windsurf/User/globalStorage/state.vscdb",
      stateDbFallback:
        "~/Library/Application Support/Windsurf/User/globalStorage/state.vscdb",
    },
  ]
  var LOGIN_HINT = "Run devin auth login or sign in to Devin and try again."
  var QUOTA_HINT = "Devin quota data unavailable. Try again later."
  var DAY_MS = 24 * 60 * 60 * 1000
  var WEEK_MS = 7 * DAY_MS

  function readFiniteNumber(value) {
    if (typeof value === "number") return Number.isFinite(value) ? value : null
    if (typeof value !== "string") return null
    var trimmed = value.trim()
    if (!trimmed) return null
    var parsed = Number(trimmed)
    return Number.isFinite(parsed) ? parsed : null
  }

  function clampPercent(value) {
    if (!Number.isFinite(value)) return 0
    if (value < 0) return 0
    if (value > 100) return 100
    return value
  }

  function readTomlString(text, key) {
    var lines = String(text || "").split(/\r?\n/)
    var prefix = new RegExp("^\\s*" + key + "\\s*=\\s*(.*)$")
    for (var i = 0; i < lines.length; i++) {
      var match = prefix.exec(lines[i])
      if (!match) continue
      var value = match[1].trim()
      if (!value) return null
      if (value[0] === '"' || value[0] === "'") {
        var quote = value[0]
        var out = ""
        for (var j = 1; j < value.length; j++) {
          var ch = value[j]
          if (ch === quote && value[j - 1] !== "\\") return out.trim() || null
          out += ch
        }
        return null
      }
      var commentIndex = value.indexOf("#")
      if (commentIndex >= 0) value = value.slice(0, commentIndex).trim()
      return value || null
    }
    return null
  }

  function cleanApiServerUrl(value) {
    if (typeof value !== "string") return null
    var trimmed = value.trim().replace(/\/+$/, "")
    if (!/^https:\/\//.test(trimmed)) return null
    return trimmed
  }

  function effectiveApiServerUrl(auth) {
    return (auth && auth.apiServerUrl) || DEFAULT_API_SERVER_URL
  }

  function hasOwn(obj, key) {
    return Boolean(obj && Object.prototype.hasOwnProperty.call(obj, key))
  }

  function readHost(value) {
    if (typeof value !== "string") return null
    var match = /^https?:\/\/([^/]+)/.exec(value.trim())
    return match ? match[1] : null
  }

  function valueOrMissing(value) {
    return value === null || value === undefined || value === "" ? "missing" : String(value)
  }

  function logQuotaDiagnostics(ctx, auth, userStatus) {
    var planStatus = (userStatus && userStatus.planStatus) || {}
    var planInfo = planStatus.planInfo || {}
    var devinInfo = planInfo.devinInfo || {}
    var apiServerHost = readHost(auth.apiServerUrl || DEFAULT_API_SERVER_URL)
    var webappHost = readHost(devinInfo.webappHost) || devinInfo.webappHost || null
    var devinApiHost = readHost(devinInfo.apiUrl)

    ctx.host.log.info(
      "Devin quota diagnostics" +
        " source=" + auth.source +
        " apiServerHost=" + valueOrMissing(apiServerHost) +
        " planName=" + valueOrMissing(planInfo.planName) +
        " teamsTier=" + valueOrMissing(userStatus && userStatus.teamsTier) +
        " planTeamsTier=" + valueOrMissing(planInfo.teamsTier) +
        " billingStrategy=" + valueOrMissing(planInfo.billingStrategy) +
        " isDevin=" + String(planInfo.isDevin === true) +
        " hideDailyQuota=" + String(planInfo.hideDailyQuota === true) +
        " hasDailyQuotaPercent=" + String(hasOwn(planStatus, "dailyQuotaRemainingPercent")) +
        " hasWeeklyQuotaPercent=" + String(hasOwn(planStatus, "weeklyQuotaRemainingPercent")) +
        " hasOverageBalance=" + String(hasOwn(planStatus, "overageBalanceMicros")) +
        " hasDailyReset=" + String(hasOwn(planStatus, "dailyQuotaResetAtUnix")) +
        " hasWeeklyReset=" + String(hasOwn(planStatus, "weeklyQuotaResetAtUnix")) +
        " hasTopUpStatus=" + String(hasOwn(planStatus, "topUpStatus")) +
        " availablePromptCredits=" + valueOrMissing(planStatus.availablePromptCredits) +
        " canUseCli=" + String(devinInfo.canUseCli === true) +
        " canUseCascade=" + String(devinInfo.canUseCascade === true) +
        " devinReviewEnabled=" + String(devinInfo.devinReviewEnabled === true) +
        " webappHost=" + valueOrMissing(webappHost) +
        " devinApiHost=" + valueOrMissing(devinApiHost)
    )
  }

  function resolveCredentialsPath(ctx) {
    if (ctx.app.platform === "windows" && typeof ctx.host.fs.firstExistingAppSupport === "function") {
      var roaming = ctx.host.fs.firstExistingAppSupport("devin/credentials.toml")
      if (roaming) return roaming
    }
    var local = ctx.host.env.get("LOCALAPPDATA")
    var paths = local
      ? [
          local + "/devin/credentials.toml",
          local + "/cognition/credentials.toml",
        ].concat(CREDENTIALS_PATHS)
      : CREDENTIALS_PATHS
    if (ctx.host.fs && typeof ctx.host.fs.firstExisting === "function") {
      var found = ctx.host.fs.firstExisting(paths)
      if (found) return found
    }
    for (var i = 0; i < paths.length; i++) {
      if (ctx.host.fs.exists(paths[i])) return paths[i]
    }
    return null
  }

  function resolveStateDbForVariant(ctx, variant) {
    if (
      ctx.host.fs &&
      typeof ctx.host.fs.firstExistingAppSupport === "function"
    ) {
      var found = ctx.host.fs.firstExistingAppSupport(variant.appSupportRel)
      if (found) return found
    }
    if (ctx.host.fs.exists(variant.stateDbFallback)) return variant.stateDbFallback
    return null
  }

  function loadCredentialsFile(ctx) {
    const saved = ctx.util.providerApiKey && ctx.util.providerApiKey()
    const providerKey = typeof saved === "string" ? saved.trim() : ""
    if (providerKey) {
      ctx.host.log.info("api key loaded from provider account")
      return {
        apiKey: providerKey,
        apiServerUrl: null,
        source: "provider-account",
      }
    }
    if (ctx.account?.instanceId && ctx.account.instanceId !== "devin") {
      throw "No saved Devin API key for this account."
    }
    var credentialsPath = resolveCredentialsPath(ctx)
    if (!credentialsPath) return null
    try {
      var text = ctx.host.fs.readText(credentialsPath)
      var apiKey = readTomlString(text, "windsurf_api_key")
      if (!apiKey) {
        ctx.host.log.warn("Devin credentials missing windsurf_api_key")
        return null
      }
      return {
        apiKey: apiKey,
        apiServerUrl: cleanApiServerUrl(readTomlString(text, "api_server_url")),
        source: "credentials.toml",
      }
    } catch (e) {
      ctx.host.log.warn("failed to read Devin credentials: " + String(e))
      return null
    }
  }

  function readAppAuth(ctx, variant) {
    var stateDb = resolveStateDbForVariant(ctx, variant)
    if (!stateDb) return null
    try {
      var rows = ctx.host.sqlite.query(
        stateDb,
        "SELECT value FROM ItemTable WHERE key = 'windsurfAuthStatus' LIMIT 1"
      )
      var parsed = ctx.util.tryParseJson(rows)
      if (!parsed || !parsed.length || !parsed[0].value) return null
      var auth = ctx.util.tryParseJson(parsed[0].value)
      if (!auth || !auth.apiKey) return null
      return {
        apiKey: auth.apiKey,
        apiServerUrl: null,
        source: variant.source,
      }
    } catch (e) {
      ctx.host.log.warn("failed to read " + variant.source + " auth: " + String(e))
      return null
    }
  }

  function callCloud(ctx, auth) {
    var apiServerUrl = effectiveApiServerUrl(auth)
    try {
      var resp = ctx.host.http.request({
        method: "POST",
        url: apiServerUrl + "/" + CLOUD_SERVICE + "/GetUserStatus",
        headers: {
          "Content-Type": "application/json",
          "Connect-Protocol-Version": "1",
        },
        bodyText: JSON.stringify({
          metadata: {
            apiKey: auth.apiKey,
            ideName: "devin",
            ideVersion: CLOUD_COMPAT_VERSION,
            extensionName: "devin",
            extensionVersion: CLOUD_COMPAT_VERSION,
            locale: "en",
          },
        }),
        timeoutMs: 15000,
      })
      if (resp.status < 200 || resp.status >= 300) {
        ctx.host.log.warn("cloud request returned status " + resp.status + " for " + auth.source)
        if (ctx.util && typeof ctx.util.isAuthStatus === "function" && ctx.util.isAuthStatus(resp.status)) {
          return { __openusageAuthError: true }
        }
        return null
      }
      return ctx.util.tryParseJson(resp.bodyText)
    } catch (e) {
      ctx.host.log.warn("cloud request failed for " + auth.source + ": " + String(e))
      return null
    }
  }

  function tryAuth(ctx, auth) {
    var data = callCloud(ctx, auth)
    if (data && data.__openusageAuthError) {
      return { authFailure: true }
    }
    if (!data || !data.userStatus) return {}

    try {
      logQuotaDiagnostics(ctx, auth, data.userStatus)
      return { output: buildOutput(ctx, data.userStatus) }
    } catch (e) {
      if (e === QUOTA_HINT) {
        ctx.host.log.warn("quota contract unavailable for " + auth.source)
        return {}
      }
      throw e
    }
  }

  function unixSecondsToIso(ctx, seconds) {
    if (seconds === null || seconds <= 0) return null
    var resetMs = seconds * 1000
    var now = ctx.util.parseDateMs(ctx.nowIso) ?? Date.now()
    if (resetMs <= now || resetMs - now > 2 * 365 * DAY_MS) return null
    return ctx.util.toIso(resetMs)
  }

  function formatDollarsFromMicros(value) {
    var micros = readFiniteNumber(value)
    if (micros === null) return null
    if (!Number.isFinite(micros)) return null
    if (micros < 0) micros = 0
    return "$" + (micros / 1000000).toFixed(2)
  }

  function buildQuotaLine(ctx, label, remaining, resetsAt, periodDurationMs) {
    if (remaining === null) return null
    return buildUsedQuotaLine(ctx, label, 100 - remaining, resetsAt, periodDurationMs)
  }

  function buildUsedQuotaLine(ctx, label, used, resetsAt, periodDurationMs) {
    if (used === null) return null
    var line = {
      label: label,
      used: clampPercent(used),
      limit: 100,
      format: { kind: "percent" },
      periodDurationMs: periodDurationMs,
    }
    if (resetsAt) line.resetsAt = resetsAt
    return ctx.line.progress(line)
  }

  function buildOutput(ctx, userStatus) {
    var planStatus = (userStatus && userStatus.planStatus) || {}

    var planInfo = planStatus.planInfo || {}
    var planName = typeof planInfo.planName === "string" && planInfo.planName.trim()
      ? planInfo.planName.trim()
      : "Unknown"

    var hideDailyQuota = planInfo.hideDailyQuota === true
    var dailyRemaining = readFiniteNumber(planStatus.dailyQuotaRemainingPercent)
    var weeklyRemaining = readFiniteNumber(planStatus.weeklyQuotaRemainingPercent)
    if (hasOwn(planStatus, "weeklyQuotaRemainingPercent") && weeklyRemaining === null) {
      throw QUOTA_HINT
    }
    var dailyReset = !hideDailyQuota
      ? unixSecondsToIso(ctx, readFiniteNumber(planStatus.dailyQuotaResetAtUnix))
      : null
    var weeklyResetSeconds = readFiniteNumber(planStatus.weeklyQuotaResetAtUnix)
    var weeklyReset = unixSecondsToIso(ctx, weeklyResetSeconds)
    var extraUsageBalance = formatDollarsFromMicros(planStatus.overageBalanceMicros)
    // Proto3 JSON omits zeros. A weekly reset with no percentage is an exhausted window (0 remaining).
    if (weeklyRemaining === null && weeklyResetSeconds > 0) weeklyRemaining = 0

    var dailyLine = !hideDailyQuota
      ? buildQuotaLine(ctx, "Daily quota", dailyRemaining, dailyReset, DAY_MS)
      : null
    var weeklyLine = weeklyRemaining !== null
      ? buildQuotaLine(ctx, "Weekly quota", weeklyRemaining, weeklyReset, WEEK_MS)
      : hideDailyQuota
        ? buildQuotaLine(ctx, "Weekly quota", dailyRemaining, weeklyReset, WEEK_MS)
        : null

    var lines = []
    if (dailyLine) lines.push(dailyLine)
    if (weeklyLine) lines.push(weeklyLine)
    if (extraUsageBalance) {
      lines.push(ctx.line.text({ label: "Extra usage balance", value: extraUsageBalance }))
    }

    if (!lines.length) throw QUOTA_HINT

    return {
      plan: planName,
      lines: lines,
    }
  }

  function authFingerprint(auth) {
    return auth.apiKey + "\n" + effectiveApiServerUrl(auth)
  }

  function alreadyAttempted(attempts, auth) {
    var fingerprint = authFingerprint(auth)
    for (var i = 0; i < attempts.length; i++) {
      if (attempts[i] === fingerprint) return true
    }
    return false
  }

  function probeQuota(ctx) {
    var sawApiKey = false
    var sawAuthFailure = false
    var attempts = []

    var credentials = loadCredentialsFile(ctx)
    if (credentials) {
      sawApiKey = true
      attempts.push(authFingerprint(credentials))
      var credentialsAttempt = tryAuth(ctx, credentials)
      if (credentialsAttempt.output) return credentialsAttempt.output
      if (credentials.source === "provider-account") {
        throw credentialsAttempt.authFailure ? LOGIN_HINT : QUOTA_HINT
      }
      if (credentialsAttempt.authFailure) sawAuthFailure = true
    }

    for (var i = 0; i < APP_STATE_VARIANTS.length; i++) {
      var appAuth = readAppAuth(ctx, APP_STATE_VARIANTS[i])
      if (!appAuth) continue
      if (alreadyAttempted(attempts, appAuth)) continue
      sawApiKey = true
      attempts.push(authFingerprint(appAuth))
      var appAttempt = tryAuth(ctx, appAuth)
      if (appAttempt.output) return appAttempt.output
      if (appAttempt.authFailure) sawAuthFailure = true
    }

    if (sawAuthFailure) throw LOGIN_HINT
    if (sawApiKey) throw QUOTA_HINT
    throw LOGIN_HINT
  }

  function localDay(date) {
    return [date.getFullYear(), date.getMonth() + 1, date.getDate()]
      .map(value => String(value).padStart(2, "0")).join("-")
  }

  function appendHistory(ctx, output, daily) {
    const today = new Date(ctx.nowIso || Date.now())
    const yesterday = new Date(today)
    const cutoff = new Date(today)
    yesterday.setDate(today.getDate() - 1)
    cutoff.setDate(today.getDate() - 29)
    const todayKey = localDay(today)
    const yesterdayKey = localDay(yesterday)
    const cutoffKey = localDay(cutoff)
    const days = daily.filter(day => day.date <= todayKey)
    if (!days.length) return
    ctx.host.usageDaily.ingest({ displayName: "Devin", daily: days })
    const recent = days.filter(day => day.date >= cutoffKey)
      .sort((a, b) => a.date.localeCompare(b.date))
    if (!recent.length) return

    const tokensLabel = count => count.toLocaleString() + " tokens"
    output.lines.push(ctx.line.barChart({
      label: "Usage Trend",
      note: "From Local Devin Sessions",
      points: recent.map(day => ({
        label: Number(day.date.slice(5, 7)) + "/" + Number(day.date.slice(8)),
        value: day.totalTokens,
        valueLabel: tokensLabel(day.totalTokens),
      })),
    }))
    for (const [label, rows] of [
      ["Today", recent.filter(day => day.date === todayKey)],
      ["Yesterday", recent.filter(day => day.date === yesterdayKey)],
      ["Last 30 Days", recent],
    ]) {
      const tokens = rows.reduce((total, day) => total + day.totalTokens, 0)
      output.lines.push(ctx.line.text({ label, value: tokensLabel(tokens) }))
    }
  }

  function probe(ctx) {
    // The host only exposes machine-local history on the base Devin card.
    const ownsHistory = !ctx.account?.instanceId || ctx.account.instanceId === "devin"
    const daily = ownsHistory && ctx.host.devin ? ctx.util.tryParseJson(ctx.host.devin.history()) : []
    let output
    try {
      output = probeQuota(ctx)
    } catch (error) {
      if (!daily?.length) throw error
      ctx.host.log.warn("Devin quota refresh failed while local usage was available")
      output = { plan: null, lines: [ctx.line.badge({ label: "Status", text: String(error), color: "#d69b43" })] }
    }
    if (Array.isArray(daily)) {
      appendHistory(ctx, output, daily)
    } else {
      output.lines.push(ctx.line.badge({ label: "History", text: "Couldn't Read Local Devin Sessions", color: "#d69b43" }))
    }
    return output
  }

  globalThis.__openusage_plugin = { id: "devin", probe: probe }
})()
