(function () {
  var PROVIDER_ID = "amp"
  var SECRETS_FILE = "~/.local/share/amp/secrets.json"
  var SECRETS_KEY = "apiKey@https://ampcode.com/"
  var API_URL = "https://ampcode.com/api/internal"

  function secretsPaths(ctx) {
    var paths = []
    var envDir = ctx.host.env && typeof ctx.host.env.get === "function" ? ctx.host.env.get("AMP_DATA_DIR") : null
    if (typeof envDir === "string" && envDir.trim()) {
      return [envDir.trim().replace(/[\\/]+$/, "") + "/secrets.json"]
    }
    paths.push(SECRETS_FILE)
    if (ctx.app?.platform !== "windows") return paths
    var localAppData = ctx.host.env && typeof ctx.host.env.get === "function" ? ctx.host.env.get("LOCALAPPDATA") : null
    if (typeof localAppData === "string" && localAppData.trim()) {
      paths.push(localAppData.trim().replace(/[\\/]+$/, "") + "/amp/secrets.json")
    } else paths.push("~/AppData/Local/amp/secrets.json")
    return paths
  }

  function loadApiKey(ctx) {
    const providerKey = ctx.util.providerApiKey && ctx.util.providerApiKey()
    if (providerKey) {
      ctx.host.log.info("api key loaded from provider account")
      return providerKey
    }
    if (ctx.account?.instanceId && ctx.account.instanceId !== PROVIDER_ID) {
      throw "No saved Amp API key for this account."
    }
    var envKey = ctx.host.env.get("AMP_API_KEY")
    if (typeof envKey === "string" && envKey.trim()) {
      ctx.host.log.info("api key loaded from AMP_API_KEY")
      return envKey.trim()
    }
    var candidates = secretsPaths(ctx)
    for (var i = 0; i < candidates.length; i += 1) {
      var path = candidates[i]
      if (!ctx.host.fs.exists(path)) continue
      try {
        var text = ctx.host.fs.readText(path)
        var parsed = ctx.util.tryParseJson(text)
        if (typeof parsed?.[SECRETS_KEY] === "string" && parsed[SECRETS_KEY].trim()) {
          ctx.host.log.info("api key loaded from secrets file")
          return parsed[SECRETS_KEY].trim()
        }
      } catch (e) {
        ctx.host.log.warn("Amp secrets file could not be read")
      }
    }
    return null
  }

  function fetchBalanceInfo(ctx, apiKey) {
    return ctx.util.requestJson({
      method: "POST",
      url: API_URL,
      headers: {
        "Authorization": "Bearer " + apiKey,
        "Content-Type": "application/json",
      },
      bodyText: JSON.stringify({ method: "userDisplayBalanceInfo", params: {} }),
      timeoutMs: 15000,
    })
  }

  function parseMoney(s) {
    return Number(s.replace(/,/g, ""))
  }

  function parseBalanceText(text) {
    if (!text || typeof text !== "string") return null

    var result = {
      remaining: null,
      total: null,
      hourlyRate: 0,
      bonusPct: null,
      bonusDays: null,
      credits: null,
    }

    var balanceMatch = text.match(/\$([0-9][0-9,]*(?:\.[0-9]+)?)\/\$([0-9][0-9,]*(?:\.[0-9]+)?) remaining/)
    if (balanceMatch) {
      var remaining = parseMoney(balanceMatch[1])
      var total = parseMoney(balanceMatch[2])
      if (Number.isFinite(remaining) && Number.isFinite(total)) {
        result.remaining = remaining
        result.total = total
      }
    }

    var rateMatch = text.match(/replenishes \+\$([0-9][0-9,]*(?:\.[0-9]+)?)\/hour/)
    if (rateMatch) {
      var rate = parseMoney(rateMatch[1])
      if (Number.isFinite(rate)) result.hourlyRate = rate
    }

    var bonusMatch = text.match(/\+(\d+)% bonus for (\d+) more days?/)
    if (bonusMatch) {
      var pct = Number(bonusMatch[1])
      var days = Number(bonusMatch[2])
      if (Number.isFinite(pct) && Number.isFinite(days)) {
        result.bonusPct = pct
        result.bonusDays = days
      }
    }

    var creditsMatch = text.match(/Individual credits: \$([0-9][0-9,]*(?:\.[0-9]+)?) remaining/)
    if (creditsMatch) {
      var credits = parseMoney(creditsMatch[1])
      if (Number.isFinite(credits)) result.credits = credits
    }

    if (result.total === null && result.credits === null) return null

    return result
  }

  function probe(ctx) {
    var apiKey = loadApiKey(ctx)
    if (!apiKey) {
      throw "Amp not installed. Install Amp Code to get started."
    }

    var result
    try {
      result = fetchBalanceInfo(ctx, apiKey)
    } catch (e) {
      ctx.host.log.error("balance info request failed: " + String(e))
      throw "Request failed. Check your connection."
    }

    var resp = result.resp
    var json = result.json

    if (resp.status === 401 || resp.status === 403) {
      throw "Session expired. Re-authenticate in Amp Code."
    }
    if (resp.status < 200 || resp.status >= 300) {
      var detail = json && json.error && json.error.message ? json.error.message : ""
      if (detail) {
        ctx.host.log.error("api returned " + resp.status + ": " + detail)
        throw detail
      }
      ctx.host.log.error("api returned: " + resp.status)
      throw "Request failed (HTTP " + resp.status + "). Try again later."
    }

    if (!json || !json.ok || !json.result || !json.result.displayText) {
      ctx.host.log.error("unexpected response structure")
      throw "Could not parse usage data."
    }

    var balance = parseBalanceText(json.result.displayText)
    if (!balance) {
      if (/Amp Free/.test(json.result.displayText)) {
        ctx.host.log.error("failed to parse display text: " + json.result.displayText)
        throw "Could not parse usage data."
      }
      ctx.host.log.warn("no balance data found, assuming credits-only: " + json.result.displayText)
      balance = { remaining: null, total: null, hourlyRate: 0, bonusPct: null, bonusDays: null, credits: 0 }
    }

    var lines = []
    var plan = "Free"

    if (balance.total !== null) {
      var used = Math.max(0, balance.total - balance.remaining)
      var total = balance.total

      var resetsAtMs = null
      if (used > 0 && balance.hourlyRate > 0) {
        var hoursToFull = used / balance.hourlyRate
        resetsAtMs = Date.now() + hoursToFull * 3600 * 1000
      }

      lines.push(ctx.line.progress({
        label: "Free",
        used: used,
        limit: total,
        format: { kind: "dollars" },
        resetsAt: ctx.util.toIso(resetsAtMs),
        periodDurationMs: 24 * 3600 * 1000,
      }))

      if (balance.bonusPct && balance.bonusDays) {
        lines.push(ctx.line.text({
          label: "Bonus",
          value: "+" + balance.bonusPct + "% for " + balance.bonusDays + "d",
        }))
      }
    }

    if (balance.credits !== null && balance.total === null) plan = "Credits"

    if (balance.credits !== null && (balance.credits > 0 || balance.total === null)) {
      lines.push(ctx.line.text({
        label: "Credits",
        value: "$" + balance.credits.toFixed(2),
      }))
    }

    return { plan: plan, lines: lines }
  }

  globalThis.__openusage_plugin = { id: PROVIDER_ID, probe: probe }
})()
