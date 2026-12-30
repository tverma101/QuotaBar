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
  var DESKTOP_VERSION = 3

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

  // Desktop turns name no model, so they fall back to their thread's saved selection.
  function modelID(value) {
    if (typeof value !== "string") return null
    var name = value.trim()
    return name.length > 0 && name.length <= 256 && !/[\x00-\x1f\x7f]/.test(name) ? name : null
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
      if (receipt && !receipt.model) receipt.model = modelID(run.model)
      if (receipt && receipt.stamp === stamp && receipt.status === run.status && !active(run) &&
          !receipt.partial && !receipt.pending && receipt.tokens !== null) return
      if (!receipt) {
        if (Object.keys(state.runs).length >= MAX_HISTORY_RECEIPTS) throw ERR_INVALID_RESPONSE
        receipt = state.runs[id] = { chatId: chatId, model: modelID(run.model), tokens: null, partial: true, cursor: null }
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
            receipt.model = modelID(event.payload.usage.model) || modelID(run.model)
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

  /** Every Freebuff Desktop project database on this PC. */
  function desktopDatabases(ctx) {
    var home = homeDir(ctx)
    var appData = ctx.host.env.get("APPDATA")
    var roots = [home && home + "/.config/freebuff-desktop/projects"]
    if (isAbsolutePath(appData || "")) roots.push(appData.replace(/[\\/]+$/, "") + "/freebuff-desktop/projects")
    var databases = []
    for (var root of roots) {
      if (!root || !ctx.host.fs.exists(root)) continue
      for (var project of ctx.host.fs.listDir(root)) {
        if (!project || /[\\/]/.test(project) || project === ".." || project === ".") continue
        var db = root + "/" + project + "/desktop-v2.db"
        if (ctx.host.fs.exists(db)) databases.push(db)
      }
    }
    return databases
  }

  /** Identifies the current contents of every Desktop database, or null when unknown. */
  function desktopStamp(ctx, databases, window) {
    var sqlite = ctx.host.sqlite
    if (typeof sqlite.stamp !== "function") return null
    var parts = [String(Number(window))]
    for (var db of databases) {
      var stamp = sqlite.stamp(db)
      if (!stamp) return null
      parts.push(db + "=" + stamp)
    }
    return ctx.host.crypto.sha256Hex(parts.join("\n"))
  }

  function desktopSQL(ctx, db, window, now) {
    var query = function (sql) { return JSON.parse(ctx.host.sqlite.query(db, sql)) }
    var schema = query("SELECT name, 0 AS manager FROM pragma_table_info('threads')" +
      " UNION ALL SELECT name, 1 FROM sqlite_schema WHERE type = 'table' AND name = 'auto_run_decision_receipts'")
    var columns = new Set(schema.filter(row => !row.manager).map(row => row.name))
    var selected = []
    if (columns.has("model")) selected.push("NULLIF(t.model, '')")
    if (columns.has("world_snapshot")) {
      selected.push("CASE WHEN json_valid(t.world_snapshot) THEN json_extract(t.world_snapshot, '$.model') END")
    }
    var threadModel = selected.length ? "COALESCE(" + selected.join(", ") + ", NULL)" : "NULL"
    var sql = "WITH receipts AS (" +
      "SELECT CASE WHEN substr(m.request_id, 1, 6) = 'cloud:' THEN m.request_id ELSE m.thread_id || ':' || m.seq END AS id," +
      "m.ts AS stamp, m.metrics_json AS metrics, 0 AS malformed_manager, 1 AS is_message, " + threadModel + " AS selected" +
      " FROM messages m JOIN threads t ON t.id = m.thread_id" +
      " WHERE t.harness_id = 'codebuff' AND m.role = 'assistant'"
    if (schema.some(row => row.manager)) {
      // Every JSON expression is guarded, even if SQLite reorders predicates.
      // Keep malformed receipts as unknown-token rows, not invented zeroes.
      var manager = "CASE WHEN json_valid(r.manager_json) THEN r.manager_json END"
      var malformed = "json_valid(r.manager_json) IS NOT 1"
      sql += " UNION ALL SELECT 'mission-manager:' || r.thread_id || ':' || r.id," +
        "COALESCE(json_extract(" + manager + ", '$.startedAt'), r.created_at)," +
        "json_object('usage', json_extract(" + manager + ", '$.usage')," +
        "'model', json_extract(" + manager + ", '$.model')," +
        "'usageIncomplete', json_extract(" + manager + ", '$.usageIncomplete'))," + malformed + ", 0, " + threadModel +
        " FROM auto_run_decision_receipts r JOIN threads t ON t.id = r.thread_id" +
        " WHERE t.harness_id = 'codebuff'" +
        " AND (" + malformed + " OR (json_extract(" + manager + ", '$.harnessId') = 'codebuff'" +
        " AND json_type(" + manager + ", '$.usage') = 'object'))"
    }
    // SQLite's json_extract turns booleans into integers. Check the original JSON
    // types before folding, including optional fields where null is legitimate.
    var fields = ["inputTokens", "outputTokens", "totalTokens", "cachedInputTokens", "reasoningOutputTokens"]
    var field = function (name) { return "json_extract(usage, '$.usage." + name + "') AS " + name }
    var numericTypes = fields.map(function (name, index) {
      return "COALESCE(json_type(usage, '$.usage." + name + "'), 'null') IN " +
        (index < 2 ? "('integer','real')" : "('integer','real','null')")
    }).join(" AND ")
    var count = function (name) {
      return "(typeof(" + name + ") IN ('integer', 'real') AND " + name + " >= 0 AND " + name +
        " <= 9007199254740991 AND " + name + " = CAST(" + name + " AS INTEGER))"
    }
    var within = function (name, limit) { return "(" + name + " IS NULL OR (" + count(name) + " AND " + name + " <= " + limit + "))" }
    var valid = count("inputTokens") + " AND " + count("outputTokens") +
      " AND inputTokens + outputTokens <= 9007199254740991" +
      " AND (totalTokens IS NULL OR (typeof(totalTokens) IN ('integer', 'real') AND totalTokens = inputTokens + outputTokens))" +
      " AND " + within("cachedInputTokens", "inputTokens") + " AND " + within("reasoningOutputTokens", "outputTokens")
    var days = []
    var day = new Date(window)
    for (var i = 0; i < 31; i++) {
      days.push("(" + Number(day) + ")")
      day.setDate(day.getDate() + 1)
    }
    return sql + "), bounded AS MATERIALIZED (" +
      "SELECT id, CAST(stamp AS REAL) AS stamp, malformed_manager, selected, is_message," +
      " CASE WHEN metrics IS NULL THEN 0 WHEN length(metrics) > 65536 THEN 1" +
      " WHEN trim(metrics, char(9,10,13,32)) = '' THEN 0 WHEN json_valid(metrics) IS NOT 1 THEN 1" +
      " WHEN json_type(metrics) NOT IN ('object','null') THEN 1 ELSE 0 END AS bad_metrics," +
      " CASE WHEN length(metrics) <= 65536 THEN CASE WHEN json_valid(metrics) THEN metrics END END AS usage" +
      " FROM receipts WHERE length(id) BETWEEN 1 AND 256 AND CAST(stamp AS REAL) >= " + Number(window) + ")," +
      " fields AS MATERIALIZED (SELECT id, stamp, malformed_manager, selected, is_message, bad_metrics," +
      " COALESCE(json_type(usage, '$.usage'), 'null') AS usage_type, " + numericTypes + " AS numeric_types, " +
      fields.map(field).join(", ") + "," +
      " COALESCE(NULLIF(json_extract(usage, '$.usage.model'), ''), NULLIF(json_extract(usage, '$.model'), '')) AS recorded," +
      " json_extract(usage, '$.usageIncomplete') AS usageIncomplete FROM bounded)," +
      " measured AS (SELECT *, CASE WHEN numeric_types AND " + valid +
      " THEN CAST(inputTokens + outputTokens AS INTEGER) END AS tokens FROM fields)," +
      " counted AS MATERIALIZED (SELECT id, stamp, malformed_manager, selected, recorded, tokens," +
      " is_message AND (bad_metrics OR (usage_type != 'null' AND tokens IS NULL)) AS malformed_message," +
      " usageIncomplete = 1 AS incomplete FROM measured)," +
      " days(start) AS (VALUES " + days.join(", ") + ")" +
      // Cloud receipts stay separate so hosted history can replace them; later ones wait for their time.
      " SELECT id, stamp, tokens, recorded, selected, (tokens IS NULL OR incomplete IS 1) AS partial," +
      " malformed_manager AS malformedManager, malformed_message AS malformedMessages" +
      " FROM counted WHERE substr(id, 1, 6) = 'cloud:' OR stamp > " + now +
      " UNION ALL SELECT NULL, dayStart, SUM(tokens), recorded, selected," +
      " MAX(tokens IS NULL OR incomplete IS 1), MAX(malformed_manager), SUM(malformed_message) FROM (" +
      " SELECT *, (SELECT MAX(start) FROM days WHERE start <= stamp) AS dayStart FROM counted" +
      " WHERE substr(id, 1, 6) != 'cloud:' AND stamp <= " + now + ") GROUP BY dayStart, recorded, selected"
  }

  /** Token totals from every Freebuff Desktop project, or null when Desktop has none on this PC. */
  function readDesktopHistory(ctx, databases, window, now) {
    if (!databases.length) return null
    var receipts = []
    for (var db of databases) {
      var rows = JSON.parse(ctx.host.sqlite.query(db, desktopSQL(ctx, db, window, now)))
      for (var row of rows) {
        var stamp = Number(row.stamp)
        if (!Number.isFinite(stamp) || (row.id !== null && !nonempty(row.id))) continue
        var receipt = { stamp: stamp, tokens: row.tokens, model: modelID(row.recorded) || modelID(row.selected), partial: row.partial === 1 }
        if (row.id !== null) receipt.id = row.id
        if (row.malformedManager === 1) receipt.malformedManager = true
        if (row.malformedMessages) receipt.malformedMessages = row.malformedMessages
        receipts.push(receipt)
      }
    }
    return receipts
  }

  function probe(ctx) {
    var providerAccount = ctx.account
    if (providerAccount && providerAccount.instanceId !== providerAccount.baseProviderId) {
      throw "Extra Freebuff accounts need a separate Freebuff login. QuotaBar reads this PC's Freebuff history."
    }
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
            for (var key of ["desktop", "desktopAttempt", "desktopFound", "desktopStamp", "desktopVersion", "desktopError"]) {
              state[key] = cached[key]
            }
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
    var databases = []
    var stamp = null
    var listed = true
    try {
      databases = desktopDatabases(ctx)
      stamp = desktopStamp(ctx, databases, window)
    } catch (e) {
      listed = false
      ctx.host.log.warn("Freebuff Desktop history refresh did not complete: " + String(e))
      if (!state.desktopError) changed = true
      state.desktopError = true
    }
    var stale = state.desktopError ? due(state.desktopAttempt) :
      state.desktopVersion !== DESKTOP_VERSION || (stamp
        ? stamp !== state.desktopStamp
        : !state.desktop.length || due(state.desktopAttempt))
    if (listed && stale) {
      state.desktopAttempt = now
      changed = true
      try {
        var desktop = readDesktopHistory(ctx, databases, window, now)
        state.desktopFound = desktop !== null
        state.desktop = desktop || []
        state.desktopError = false
        state.desktopVersion = DESKTOP_VERSION
        state.desktopStamp = stamp && desktopStamp(ctx, databases, window) === stamp ? stamp : null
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
    function localDateKey(date) {
      return [date.getFullYear(), date.getMonth() + 1, date.getDate()]
        .map(part => String(part).padStart(2, "0")).join("-")
    }
    var daily = new Map()
    var incomplete = !!((token && state.hostedError) || state.desktopError)
    var seen = new Set()
    var malformedReceiptSeen = false
    function count(id, receipt) {
      if (seen.has(id) || receipt.stamp < Number(window) || receipt.stamp > now) return
      if (receipt.partial || receipt.pending) incomplete = true
      if (receipt.malformedManager || receipt.malformedMessage || receipt.malformedMessages) malformedReceiptSeen = true
      if (!Number.isSafeInteger(receipt.tokens) || receipt.tokens < 0) return
      seen.add(id)
      var key = localDateKey(new Date(receipt.stamp))
      var day = daily.get(key) || { date: key, totalTokens: 0 }
      day.totalTokens += receipt.tokens
      var model = modelID(receipt.model)
      if (model) {
        if (!day.models) day.models = Object.create(null)
        if (!day.models[model]) day.models[model] = { totalTokens: 0 }
        day.models[model].totalTokens += receipt.tokens
      }
      daily.set(key, day)
    }
    for (var id of Object.keys(state.runs)) count(id, state.runs[id])
    for (var row of state.desktop) count(row.id || row, row)
    var days = Array.from(daily.values())
    if (days.length && (!ctx.account?.instanceId || ctx.account.instanceId === "freebuff")) {
      ctx.host.usageDaily?.ingest({ displayName: "Freebuff", daily: days })
    }
    function addDay(label, date) {
      var entry = daily.get(localDateKey(date))
      if (entry) result.lines.push(ctx.line.usage({ label, daily: [entry], tokensOnly: true }))
    }
    addDay("Today", today)
    addDay("Yesterday", yesterday)
    if (!days.length) {
      if (state.desktopError || malformedReceiptSeen) throw "Freebuff's history on this PC could not be read. Refresh to try again."
      if (!state.desktopFound && !Object.keys(state.runs).length) {
        if (token && state.hostedError) throw "Freebuff's cloud history could not be loaded. Refresh to try again."
        throw ERR_NO_HISTORY
      }
    }
    result.lines.push(ctx.line.usage({ label: "Last 30 Days", daily: days, tokensOnly: true }))
    if (incomplete) {
      result.warning = "Freebuff usage history is incomplete; measured totals may be lower than actual usage."
    }
    return result
  }

  globalThis.__openusage_plugin = { id: "freebuff", probe }
})()
