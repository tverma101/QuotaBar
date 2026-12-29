// Freebuff provider for Windows and Linux: measured tokens only. Freebuff no longer publishes usage
// limits, so nothing here needs a login. Desktop's local history is always read; a CLI login, when
// present, also adds hosted runs that never touched this PC.
(function () {
  var CREDENTIALS_FILE = "credentials.json"
  var KEYCHAIN_SERVICE = "freebuff-cli"
  var DAY_MS = 24 * 60 * 60 * 1000
  var ERR_INVALID_RESPONSE = "Freebuff returned unreadable usage data."
  var ERR_NO_HISTORY = "No Freebuff usage on this PC yet. Use Freebuff Desktop, then refresh. No sign-in needed."
  var ERR_SIGNED_OUT = "Freebuff's saved login no longer works."
  var HISTORY_URL = "https://www.codebuff.com/api/v1/cloud/history/"
  var HISTORY_COOLDOWN = 5 * 60 * 1000
  var MAX_HISTORY_RECEIPTS = 10000
  var MAX_HISTORY_BYTES = 2 * 1024 * 1024
  var DESKTOP_RECEIPT_VERSION = 3

  function isAbsolutePath(p) {
    return /^([a-zA-Z]:[\\/]|\\\\|\/)/.test(p)
  }

  function homeDir(ctx) {
    var home = ctx.host.fs.homeDir || ctx.host.env.get("HOME") || ctx.host.env.get("USERPROFILE")
    return typeof home === "string" && home.trim() ? home.trim() : null
  }

  function credentialsPath(ctx) {
    var configured = ctx.host.env.get("FREEBUFF_CONFIG_DIR")
    if (typeof configured === "string" && configured.trim()) {
      var dir = configured.trim()
      if (!isAbsolutePath(dir)) {
        throw "Freebuff's FREEBUFF_CONFIG_DIR must be an absolute path."
      }
      return dir.replace(/[\\/]+$/, "") + "/" + CREDENTIALS_FILE
    }
    var envName = ctx.host.env.get("NEXT_PUBLIC_CB_ENVIRONMENT") || "prod"
    var suffix = envName === "prod" ? "" : "-" + envName
    var home = homeDir(ctx)
    if (!home) return null
    return home + "/.config/manicode" + suffix + "/" + CREDENTIALS_FILE
  }

  function environmentToken(ctx) {
    var token = ctx.host.env.get("CODEBUFF_API_KEY")
    return typeof token === "string" && token.trim() ? token.trim() : null
  }

  /** The CLI login's token, or null. Local history needs none, so a missing or broken login is not an error. */
  function loadToken(ctx) {
    var envToken = environmentToken(ctx)
    try {
      var path = credentialsPath(ctx)
      var text = path && ctx.host.fs.exists(path) ? ctx.host.fs.readText(path) : null
      var object = text ? ctx.util.tryParseJson(text) : null
      var profile = object && typeof object === "object" ? object["default"] : null
      if (!profile || typeof profile !== "object") return envToken
      if (nonempty(profile.authToken)) return nonempty(profile.authToken)
      if (profile.tokenStore === "keychain" && ctx.host.keychain &&
          typeof ctx.host.keychain.readGenericPassword === "function") {
        return nonempty(ctx.host.keychain.readGenericPassword(KEYCHAIN_SERVICE, path)) || envToken
      }
    } catch (e) {
      ctx.host.log.warn("Freebuff login could not be read; using local history only: " + String(e))
    }
    return envToken
  }

  function nonempty(value) {
    return typeof value === "string" && value.trim() ? value.trim() : null
  }

  function historyTokenCount(usage) {
    if (!usage) return null
    var input = usage.inputTokens
    var output = usage.outputTokens
    var total = input + output
    if (!Number.isSafeInteger(input) || input < 0 || !Number.isSafeInteger(output) || output < 0 ||
        !Number.isSafeInteger(total) || (usage.totalTokens != null && usage.totalTokens !== total) ||
        (usage.cachedInputTokens != null && (!Number.isSafeInteger(usage.cachedInputTokens) ||
          usage.cachedInputTokens < 0 || usage.cachedInputTokens > input)) ||
        (usage.reasoningOutputTokens != null && (!Number.isSafeInteger(usage.reasoningOutputTokens) ||
          usage.reasoningOutputTokens < 0 || usage.reasoningOutputTokens > output))) return null
    return total
  }

  function refreshHostedHistory(ctx, token, state, cutoff) {
    var budget = 20
    function pages(path, cursor, visit) {
      var seen = new Set()
      if (cursor) seen.add(cursor)
      while (true) {
        if (--budget < 0) throw "Freebuff history refresh reached its request budget."
        var url = HISTORY_URL + path + "?limit=" + (path.endsWith("/events") ? "500" : "100")
        if (cursor) url += "&cursor=" + encodeURIComponent(cursor)
        var resp = ctx.util.request({
          method: "GET", url: url, timeoutMs: 1000,
          headers: { Authorization: "Bearer " + token, Accept: "application/json", "x-freebuff-device-chats": "1" },
        })
        if (ctx.util.isAuthStatus(resp.status)) throw ERR_SIGNED_OUT
        if (resp.status < 200 || resp.status >= 300) throw "Freebuff hosted history is unavailable."
        var page = ctx.util.tryParseJson(resp.bodyText)
        if (!page || !Array.isArray(page.items) || (page.nextCursor !== null && !nonempty(page.nextCursor)) ||
            (page.nextCursor && seen.has(page.nextCursor))) throw "Freebuff hosted history returned an invalid page."
        visit(page)
        cursor = page.nextCursor
        if (cursor === null) break
        seen.add(cursor)
      }
    }
    function active(run) { return run && (run.status === "queued" || run.status === "running") }
    function readRun(run, chatId) {
      if (!run || !nonempty(run.id)) throw ERR_INVALID_RESPONSE
      var id = "cloud:" + run.id
      if ((run.agent && run.agent !== "codebuff") || (typeof run.model === "string" && run.model.startsWith("byok:"))) {
        delete state.runs[id]
        return
      }
      var stamp = Date.parse(run.finishedAt || run.createdAt)
      if (!Number.isFinite(stamp)) throw ERR_INVALID_RESPONSE
      if (!active(run) && stamp < cutoff) return
      var receipt = state.runs[id]
      if (receipt && receipt.stamp === stamp && receipt.status === run.status && !active(run) &&
          !receipt.partial && !receipt.pending && receipt.tokens !== null) return
      if (!receipt) {
        if (Object.keys(state.runs).length >= MAX_HISTORY_RECEIPTS) throw ERR_INVALID_RESPONSE
        receipt = state.runs[id] = { chatId: chatId, tokens: null, partial: true, cursor: null }
      }
      receipt.stamp = stamp
      receipt.status = run.status
      receipt.pending = true
      pages("runs/" + encodeURIComponent(run.id) + "/events", receipt.cursor, function (page) {
        var tokens = receipt.tokens
        var partial = receipt.incomplete === true
        for (var i = 0; i < page.items.length; i++) {
          var event = page.items[i]
          if (!event || event.kind !== "metrics") continue
          if (!event.payload || typeof event.payload !== "object") throw ERR_INVALID_RESPONSE
          if (event.payload.usage != null) {
            tokens = historyTokenCount(event.payload.usage)
            if (tokens === null) throw ERR_INVALID_RESPONSE
          }
          if (typeof event.payload.usageIncomplete === "boolean") partial = event.payload.usageIncomplete
        }
        receipt.tokens = tokens
        receipt.incomplete = partial
        receipt.partial = tokens === null || partial
        receipt.cursor = nonempty(page.endCursor) || page.nextCursor || receipt.cursor
      })
      receipt.pending = false
    }
    var pendingChats = new Set()
    for (var id of Object.keys(state.runs)) {
      var prior = state.runs[id]
      if (!active(prior) && prior.stamp < cutoff) delete state.runs[id]
      else if (active(prior) || prior.partial || prior.pending) pendingChats.add(prior.chatId)
    }
    var observed = new Set()
    pages("chats", null, function (page) {
      for (var chat of page.items) {
        if (!chat || !nonempty(chat.id) || !nonempty(chat.updatedAt)) throw ERR_INVALID_RESPONSE
        var id = "chat:" + chat.id
        if (!observed.has(id) && observed.size >= MAX_HISTORY_RECEIPTS) throw ERR_INVALID_RESPONSE
        observed.add(id)
        if (state.chats[id] === chat.updatedAt && !active(chat.latestRun) && !pendingChats.has(chat.id)) continue
        pages("chats/" + encodeURIComponent(chat.id) + "/runs", null, function (runs) {
          for (var run of runs.items) readRun(run, chat.id)
        })
        state.chats[id] = chat.updatedAt
        if (Object.keys(state.chats).length > MAX_HISTORY_RECEIPTS) throw ERR_INVALID_RESPONSE
      }
    })
    for (var id of Object.keys(state.chats)) if (!observed.has(id)) delete state.chats[id]
  }

  /** Token receipts from every Freebuff Desktop project, or null when Desktop has none on this PC. */
  function readDesktopHistory(ctx, cutoff) {
    var home = homeDir(ctx)
    var appData = ctx.host.env.get("APPDATA")
    var roots = [home && home + "/.config/freebuff-desktop/projects"]
    if (isAbsolutePath(appData || "")) roots.push(appData.replace(/[\\/]+$/, "") + "/freebuff-desktop/projects")
    var receipts = []
    var found = false
    var query = function (db, sql) { return JSON.parse(ctx.host.sqlite.query(db, sql)) }
    for (var root of roots) {
      if (!root || !ctx.host.fs.exists(root)) continue
      for (var project of ctx.host.fs.listDir(root)) {
        if (!project || /[\\/]/.test(project) || project === ".." || project === ".") continue
        var db = root + "/" + project + "/desktop-v2.db"
        if (!ctx.host.fs.exists(db)) continue
        found = true
        var managers = query(db, "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'auto_run_decision_receipts'")
        var sql = "WITH receipts AS (" +
          "SELECT CASE WHEN substr(m.request_id, 1, 6) = 'cloud:' THEN m.request_id ELSE m.thread_id || ':' || m.seq END AS id," +
          "m.ts AS stamp, m.metrics_json AS metrics, 0 AS malformed_manager, 1 AS is_message," +
          " CASE WHEN m.metrics_json IS NULL THEN 0 WHEN length(m.metrics_json) > 65536 THEN 1" +
          " WHEN trim(m.metrics_json, char(9,10,13,32)) = '' THEN 0 WHEN json_valid(m.metrics_json) IS NOT 1 THEN 1" +
          " WHEN json_type(m.metrics_json) NOT IN ('object','null') THEN 1 ELSE 0 END AS malformed_message" +
          " FROM messages m JOIN threads t ON t.id = m.thread_id" +
          " WHERE t.harness_id = 'codebuff' AND m.role = 'assistant'"
        if (managers.length) {
          // Every JSON expression is guarded, even if SQLite reorders predicates.
          // Keep malformed receipts as unknown-token rows, not invented zeroes.
          var manager = "CASE WHEN json_valid(r.manager_json) THEN r.manager_json END"
          var malformed = "json_valid(r.manager_json) IS NOT 1"
          sql += " UNION ALL SELECT 'mission-manager:' || r.thread_id || ':' || r.id," +
            "COALESCE(json_extract(" + manager + ", '$.startedAt'), r.created_at)," +
            "json_object('usage', json_extract(" + manager + ", '$.usage')," +
            "'usageIncomplete', json_extract(" + manager + ", '$.usageIncomplete'))," + malformed + ", 0, 0" +
            " FROM auto_run_decision_receipts r JOIN threads t ON t.id = r.thread_id" +
            " WHERE t.harness_id = 'codebuff'" +
            " AND (" + malformed + " OR (json_extract(" + manager + ", '$.harnessId') = 'codebuff'" +
            " AND json_type(" + manager + ", '$.usage') = 'object'))"
        }
        var rows = query(db, sql + "), bounded AS (" +
          "SELECT id, stamp, malformed_manager, malformed_message, is_message," +
          " CASE WHEN length(metrics) <= 65536 THEN CASE WHEN json_valid(metrics) THEN metrics END END AS usage" +
          " FROM receipts WHERE length(id) BETWEEN 1 AND 256 AND CAST(stamp AS REAL) >= " + cutoff +
          " ORDER BY CAST(stamp AS REAL) DESC LIMIT " + (MAX_HISTORY_RECEIPTS + 1) + ")" +
          " SELECT id, stamp, malformed_manager AS malformedManager, malformed_message AS malformedMessage," +
          // SQLite json_extract turns JSON booleans into integers. Keep the types for assistant token validation.
          " CASE WHEN is_message = 1 THEN json_type(usage, '$.usage') END AS messageUsageType," +
          " CASE WHEN is_message = 1 AND (" +
          " COALESCE(json_type(usage, '$.usage.inputTokens'), 'null') NOT IN ('integer','real') OR" +
          " COALESCE(json_type(usage, '$.usage.outputTokens'), 'null') NOT IN ('integer','real') OR" +
          " COALESCE(json_type(usage, '$.usage.totalTokens'), 'null') NOT IN ('integer','real','null') OR" +
          " COALESCE(json_type(usage, '$.usage.cachedInputTokens'), 'null') NOT IN ('integer','real','null') OR" +
          " COALESCE(json_type(usage, '$.usage.reasoningOutputTokens'), 'null') NOT IN ('integer','real','null'))" +
          " THEN 1 ELSE 0 END AS invalidMessageTokenType," +
          " json_extract(usage, '$.usage.inputTokens') AS inputTokens," +
          " json_extract(usage, '$.usage.outputTokens') AS outputTokens," +
          " json_extract(usage, '$.usage.totalTokens') AS totalTokens," +
          " json_extract(usage, '$.usage.cachedInputTokens') AS cachedInputTokens," +
          " json_extract(usage, '$.usage.reasoningOutputTokens') AS reasoningOutputTokens," +
          " json_extract(usage, '$.usageIncomplete') AS usageIncomplete FROM bounded")
        if (receipts.length + rows.length > MAX_HISTORY_RECEIPTS) throw "Freebuff Desktop history exceeded its receipt budget."
        for (var row of rows) {
          var stamp = Number(row.stamp)
          if (!nonempty(row.id) || !Number.isFinite(stamp)) continue
          var tokens = historyTokenCount(row)
          var messageUsagePresent = row.messageUsageType != null && row.messageUsageType !== "null"
          var malformedMessage = row.malformedMessage === 1 || (messageUsagePresent &&
            (row.messageUsageType !== "object" || row.invalidMessageTokenType === 1 || tokens === null))
          if (malformedMessage) tokens = null
          var receipt = { id: row.id, stamp: stamp, tokens: tokens, partial: tokens === null || row.usageIncomplete === 1 }
          if (row.malformedManager === 1) receipt.malformedManager = true
          if (malformedMessage) receipt.malformedMessage = true
          receipts.push(receipt)
        }
      }
    }
    return found ? receipts : null
  }

  function probe(ctx) {
    var token = loadToken(ctx)
    var result = { plan: null, lines: [] }
    var fs = ctx.host.fs
    var path = ctx.app.pluginDataDir + "/history-v1.json"
    var account = token ? ctx.host.crypto.sha256Hex(token) : null
    var now = Date.parse(ctx.nowIso)
    var today = new Date(now)
    today.setHours(0, 0, 0, 0)
    var yesterday = new Date(today)
    yesterday.setDate(today.getDate() - 1)
    var window = new Date(today)
    window.setDate(today.getDate() - 29)
    var state = { account: account, runs: {}, chats: {}, desktop: [] }
    if (fs.exists(path)) {
      try {
        var raw = fs.readText(path)
        var cached = raw && raw.length <= MAX_HISTORY_BYTES && ctx.util.tryParseJson(raw)
        if (cached && cached.runs && cached.chats && Array.isArray(cached.desktop)) {
          // Hosted runs belong to one login; Desktop's history belongs to this PC.
          if (!account || cached.account === account) state = cached
          else {
            state.desktop = cached.desktop
            state.desktopAttempt = cached.desktopAttempt
            state.desktopFound = cached.desktopFound
            state.desktopError = cached.desktopError
            state.desktopReceiptVersion = cached.desktopReceiptVersion
          }
        }
      } catch (e) { ctx.host.log.warn("Freebuff history cache could not be loaded.") }
    }
    var due = function (last) { return !last || now < last || now - last >= HISTORY_COOLDOWN }
    var cutoff = Number(window) - DAY_MS
    var changed = false
    if (token && ctx.app.refreshHistory && due(state.attempt)) {
      state.attempt = now
      changed = true
      try {
        refreshHostedHistory(ctx, token, state, cutoff)
        state.hostedError = false
      } catch (e) {
        ctx.host.log.warn("Freebuff hosted history refresh did not complete: " + String(e))
        state.hostedError = e !== ERR_SIGNED_OUT
      }
    }
    // Older caches cannot distinguish absent assistant metrics from malformed JSON.
    // Refresh once, but preserve the ordinary retry cooldown after a failed read.
    var outdatedDesktop = state.desktopReceiptVersion !== DESKTOP_RECEIPT_VERSION && !state.desktopError
    if ((!state.desktop.length && !state.desktopError) || due(state.desktopAttempt) || outdatedDesktop) {
      state.desktopAttempt = now
      changed = true
      try {
        var desktop = readDesktopHistory(ctx, cutoff)
        state.desktopFound = desktop !== null
        state.desktop = desktop || []
        state.desktopError = false
        state.desktopReceiptVersion = DESKTOP_RECEIPT_VERSION
      } catch (e) {
        ctx.host.log.warn("Freebuff Desktop history refresh did not complete: " + String(e))
        state.desktopError = true
      }
    }
    if (changed) {
      try {
        var encoded = JSON.stringify(state)
        if (encoded.length > MAX_HISTORY_BYTES) throw "Freebuff history cache exceeded its budget."
        fs.writeText(path, encoded)
      } catch (e) { ctx.host.log.warn("Freebuff history cache could not be saved.") }
    }
    var totals = [null, null, null]
    var incomplete = !!((token && state.hostedError) || state.desktopError)
    var seen = new Set()
    var malformedReceiptSeen = false
    function count(id, receipt) {
      if (seen.has(id) || receipt.stamp < Number(window) || receipt.stamp > now) return
      if (receipt.partial || receipt.pending) incomplete = true
      if (receipt.malformedManager || receipt.malformedMessage) malformedReceiptSeen = true
      if (!Number.isSafeInteger(receipt.tokens) || receipt.tokens < 0) return
      seen.add(id)
      totals[2] = (totals[2] || 0) + receipt.tokens
      if (receipt.stamp >= Number(today)) totals[0] = (totals[0] || 0) + receipt.tokens
      else if (receipt.stamp >= Number(yesterday)) totals[1] = (totals[1] || 0) + receipt.tokens
    }
    for (var id of Object.keys(state.runs)) count(id, state.runs[id])
    for (var row of state.desktop) count(row.id, row)
    var labels = ["Today", "Yesterday", "Last 30 Days"]
    for (var i = 0; i < labels.length; i++) {
      if (totals[i] !== null) result.lines.push(ctx.line.text({ label: labels[i], value: totals[i] + " tokens" }))
    }
    if (totals[2] === null) {
      if (state.desktopError || malformedReceiptSeen) throw "Freebuff's history on this PC could not be read. Refresh to try again."
      if (!state.desktopFound && !Object.keys(state.runs).length) {
        if (token && state.hostedError) throw "Freebuff's cloud history could not be loaded. Refresh to try again."
        throw ERR_NO_HISTORY
      }
      result.lines.push(ctx.line.text({ label: "Last 30 Days", value: "0 tokens" }))
    }
    if (incomplete) {
      result.warning = "Freebuff usage history is incomplete; measured totals may be lower than actual usage."
    }
    return result
  }

  globalThis.__openusage_plugin = { id: "freebuff", probe }
})()
