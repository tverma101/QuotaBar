(function () {
  var API_URL = "https://api.synthetic.new/v2/quotas";
  var ONE_HOUR_MS = 60 * 60 * 1000;

  var QUOTABAR_CONFIG_PATH = "~/.quotabar/config.json";
  var DEFAULT_PI_AGENT_DIR = "~/.pi/agent";
  var FACTORY_SETTINGS_PATH = "~/.factory/settings.json";
  var DEFAULT_OPENCODE_DIR = "~/.local/share/opencode";

  // Provider names a user might register Synthetic under in various harnesses
  var PROVIDER_NAMES = ["synthetic", "synthetic.new", "syn"];

  function resolvePiAgentDir(ctx) {
    var envDir = ctx.host.env.get("PI_CODING_AGENT_DIR");
    if (typeof envDir === "string" && envDir.trim()) {
      return envDir.trim();
    }
    return DEFAULT_PI_AGENT_DIR;
  }

  function joinOpenCodePath(ctx, root, child) {
    var windows = ctx.app && ctx.app.platform === "windows";
    if (windows ? /[\\/]$/.test(root) : /\/$/.test(root)) return root + child;
    // Preserve UNC/extended namespace separators; don't strip a drive-root slash.
    return root + (windows && /^\\\\/.test(root) ? "\\" : "/") + child;
  }

  function openCodeRoot(ctx) {
    var explicit = ctx.host.env.get("OPENCODE_DATA_DIR");
    if (typeof explicit === "string" && explicit.trim()) {
      return explicit.trim();
    }
    var xdg = ctx.host.env.get("XDG_DATA_HOME");
    var root = typeof xdg === "string" && xdg.trim()
      ? joinOpenCodePath(ctx, xdg.trim(), "opencode") : DEFAULT_OPENCODE_DIR;
    return root;
  }

  // Only the selected OpenCode profile owns the login. Never search extra history roots.
  function loadOpenCodeKey(ctx) {
    var root = openCodeRoot(ctx);
    if (ctx.app?.platform === "windows" && ctx.host.fs.exists(root)) {
      try {
        var names = ctx.host.fs.listDir(root).filter(name => /^opencode[^\\/]*\.db$/.test(name)).sort();
        var imported = false;
        for (var name of names) {
          var db = joinOpenCodePath(ctx, root, name);
          var query = function (sql) {
            var raw = ctx.host.sqlite.query(db, sql);
            return Array.isArray(raw) ? raw : JSON.parse(raw);
          };
          var tables = query("SELECT name FROM sqlite_schema WHERE type='table' AND name IN ('credential','migration')");
          if (tables.some(row => row.name === "migration") &&
              query("SELECT 1 FROM migration WHERE id='20260805200742_import_legacy_credentials' LIMIT 1").length) {
            imported = true;
          }
          if (!tables.some(row => row.name === "credential")) continue;
          var rows = query("SELECT json_extract(value,'$.key') AS key FROM credential " +
            "WHERE integration_id IN ('synthetic','synthetic.new','syn') AND (active IS NULL OR active = 1) " +
            "AND json_valid(value) ORDER BY active DESC, time_updated DESC, id DESC LIMIT 1");
          var key = extractKey(rows[0]?.key);
          if (key) return key;
        }
        if (imported) return null;
      } catch {
        ctx.host.log.warn("Could not read the selected OpenCode profile for Synthetic.");
        return null;
      }
    }
    return findKeyInProviderMap(tryReadJson(ctx, joinOpenCodePath(ctx, root, "auth.json")));
  }

  function isSyntheticBaseUrl(value) {
    if (typeof value !== "string") return false;
    var url = value;
    // QuickJS has no built-in WHATWG URL. Match only a bounded, ASCII HTTPS
    // authority at the start, never a substring in userinfo, another host, or path.
    if (/[\\\s\x00-\x1f\x7f]/.test(url)) return false;
    var match = /^https:\/\/((?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)*synthetic\.new)(?::443)?(?:[/?#]|$)/i.exec(url);
    return !!match && match[1].length <= 253;
  }

  function extractKey(value) {
    if (typeof value === "string" && value.trim()) return value.trim();
    return null;
  }

  // Search a parsed JSON object for a Synthetic API key under known provider names
  function findKeyInProviderMap(obj) {
    if (!obj || typeof obj !== "object") return null;
    for (var i = 0; i < PROVIDER_NAMES.length; i++) {
      var entry = obj[PROVIDER_NAMES[i]];
      if (!entry) continue;
      // Pi auth.json style: { "synthetic": { "type": "api_key", "key": "syn_..." } }
      var k = extractKey(entry.key);
      if (k) return k;
      // Pi models.json style: { "providers": { "synthetic": { "apiKey": "syn_..." } } }
      k = extractKey(entry.apiKey);
      if (k) return k;
    }
    return null;
  }

  function tryReadJson(ctx, path) {
    try {
      if (!ctx.host.fs.exists(path)) return null;
      return ctx.util.tryParseJson(ctx.host.fs.readText(path));
    } catch (e) {
      ctx.host.log.warn("Failed to read " + path + ": " + e);
      return null;
    }
  }

  function toFiniteNumber(v) {
    if (typeof v === "number" && Number.isFinite(v)) return v;
    if (typeof v === "string" && v.trim() !== "") {
      var n = Number(v);
      if (Number.isFinite(n)) return n;
    }
    return null;
  }

  /** API may nest the payload under `data`. */
  function unwrapQuotasJson(raw) {
    if (!raw || typeof raw !== "object") return raw;
    if (raw.data && typeof raw.data === "object") {
      return Object.assign({}, raw.data, raw);
    }
    return raw;
  }

  function pickRollingFiveHour(json) {
    return json.rollingFiveHourLimit || json.rolling_five_hour_limit || null;
  }

  function pickWeeklyToken(json) {
    return json.weeklyTokenLimit || json.weekly_token_limit || null;
  }

  function pickFreeToolCalls(json) {
    return json.freeToolCalls || json.free_tool_calls || null;
  }

  function hasUsableRollingFiveHourLimit(value) {
    if (!value || typeof value !== "object") return false;
    var max = toFiniteNumber(value.max);
    var remaining = toFiniteNumber(value.remaining);
    return max !== null && remaining !== null;
  }

  function hasUsableWeeklyTokenLimit(value) {
    if (!value || typeof value !== "object") return false;
    return toFiniteNumber(value.percentRemaining) !== null;
  }

  function normalizeApiErrorMessage(json, status) {
    var fallback = "Request failed (HTTP " + status + ")";
    if (!json || typeof json !== "object") return fallback;

    var direct = typeof json.error === "string" ? json.error.trim() : "";
    if (direct) return direct;

    if (json.error && typeof json.error === "object") {
      var nested = typeof json.error.message === "string" ? json.error.message.trim() : "";
      if (nested) return nested;

      var serialized = JSON.stringify(json.error);
      if (serialized && serialized !== "{}") return serialized;
    }

    var message = typeof json.message === "string" ? json.message.trim() : "";
    if (message) return message;

    return fallback;
  }

  function loadApiKey(ctx) {
    const providerKey = ctx.util.providerApiKey && ctx.util.providerApiKey()
    if (providerKey) {
      ctx.host.log.info("api key loaded from provider account")
      return providerKey
    }
    if (ctx.account?.instanceId && ctx.account.instanceId !== "synthetic") {
      throw "No saved Synthetic API key for this account."
    }
    // 0. QuotaBar user config (created on first app launch)
    var cu = tryReadJson(ctx, QUOTABAR_CONFIG_PATH);
    var sk;
    if (cu && cu.synthetic && typeof cu.synthetic === "object") {
      sk = extractKey(cu.synthetic.apiKey);
      if (sk) return sk;
    }
    if (cu && typeof cu.syntheticApiKey === "string") {
      sk = extractKey(cu.syntheticApiKey);
      if (sk) return sk;
    }

    var piDir = resolvePiAgentDir(ctx);

    // 1. Pi auth.json — primary source
    var piAuth = tryReadJson(ctx, piDir + "/auth.json");
    var key = findKeyInProviderMap(piAuth);
    if (key) return key;

    // 2. Pi models.json — custom provider config with apiKey field
    var piModels = tryReadJson(ctx, piDir + "/models.json");
    if (piModels && piModels.providers) {
      key = findKeyInProviderMap(piModels.providers);
      if (key) return key;
    }

    // 3. Factory/Droid settings.json — custom models with a Synthetic HTTPS authority
    var factorySettings = tryReadJson(ctx, FACTORY_SETTINGS_PATH);
    if (factorySettings && Array.isArray(factorySettings.customModels)) {
      for (var i = 0; i < factorySettings.customModels.length; i++) {
        var model = factorySettings.customModels[i];
        if (
          model &&
          isSyntheticBaseUrl(model.baseUrl)
        ) {
          key = extractKey(model.apiKey);
          if (key) return key;
        }
      }
    }

    // 4. OpenCode's selected profile.
    key = loadOpenCodeKey(ctx);
    if (key) return key;

    // 5. SYNTHETIC_API_KEY env var
    var envKey = ctx.host.env.get("SYNTHETIC_API_KEY");
    if (typeof envKey === "string" && envKey.trim()) {
      return envKey.trim();
    }

    return null;
  }

  function probe(ctx) {
    var apiKey = loadApiKey(ctx);
    if (!apiKey) {
      throw "Synthetic API key not found. Put your syn_ key in ~/.quotabar/config.json under synthetic.apiKey, set SYNTHETIC_API_KEY, or configure Pi / Factory / OpenCode.";
    }

    var resp, json;
    try {
      var result = ctx.util.requestJson({
        method: "GET",
        url: API_URL,
        headers: {
          Authorization: "Bearer " + apiKey,
          Accept: "application/json",
        },
        timeoutMs: 15000,
      });
      resp = result.resp;
      json = result.json;
    } catch (e) {
      throw "Request failed. Check your connection.";
    }

    if (ctx.util.isAuthStatus(resp.status)) {
      throw "API key invalid or expired. Check your Synthetic API key.";
    }

    if (resp.status < 200 || resp.status >= 300) {
      var msg = normalizeApiErrorMessage(json, resp.status);
      throw msg;
    }

    if (!json) {
      throw "Could not parse usage data.";
    }

    json = unwrapQuotasJson(json);

    var rfl = pickRollingFiveHour(json);
    var wtl = pickWeeklyToken(json);

    var lines = [];

    // 5h Rate Limit — hero metric (immediate blocker)
    if (hasUsableRollingFiveHourLimit(rfl)) {
      var rflMax = toFiniteNumber(rfl.max);
      var rflRem = toFiniteNumber(rfl.remaining);
      var rflUsed = Math.max(0, rflMax - rflRem);
      lines.push(ctx.line.progress({
        label: "5h Rate Limit",
        used: rflUsed,
        limit: rflMax,
        format: { kind: "count", suffix: "requests" },
      }));
    }

    // Mana Bar — longer-term weekly budget
    if (hasUsableWeeklyTokenLimit(wtl)) {
      var pct = toFiniteNumber(wtl.percentRemaining);
      var manaUsed = Math.max(0, Math.round(100 - pct));
      lines.push(ctx.line.progress({
        label: "Mana Bar",
        used: manaUsed,
        limit: 100,
        format: { kind: "percent" },
      }));
    }

    // Rate Limited badge — only when actively limited
    if (rfl && rfl.limited === true) {
      lines.push(
        ctx.line.badge({
          label: "Rate Limited",
          text: "Rate limited",
          color: "#ef4444",
        })
      );
    }

    // Subscription — legacy request count, only shown if NOT on v3 rate limits
    var onV3 = hasUsableRollingFiveHourLimit(rfl) || hasUsableWeeklyTokenLimit(wtl);
    if (!onV3 && json.subscription) {
      var sub = json.subscription;
      var subLimit = toFiniteNumber(sub.limit);
      var subReq = toFiniteNumber(sub.requests);
      if (subLimit !== null && subReq !== null) {
        var subOpts = {
          label: "Subscription",
          used: subReq,
          limit: subLimit,
          format: { kind: "count", suffix: "requests" },
        };
        var subReset = ctx.util.toIso(sub.renewsAt);
        if (subReset) subOpts.resetsAt = subReset;
        lines.push(ctx.line.progress(subOpts));
      }
    }

    // Free Tool Calls — legacy only, zeroed out on v3
    var ftc = pickFreeToolCalls(json);
    if (!onV3 && ftc) {
      var ftcLimit = toFiniteNumber(ftc.limit);
      var ftcReq = toFiniteNumber(ftc.requests);
      if (ftcLimit !== null && ftcLimit > 0 && ftcReq !== null) {
        var ftcOpts = {
          label: "Free Tool Calls",
          used: Math.round(ftcReq),
          limit: ftcLimit,
          format: { kind: "count", suffix: "requests" },
        };
        var ftcReset = ctx.util.toIso(ftc.renewsAt);
        if (ftcReset) ftcOpts.resetsAt = ftcReset;
        lines.push(ctx.line.progress(ftcOpts));
      }
    }

    // Search — hourly search quota (detail)
    if (json.search && json.search.hourly) {
      var srch = json.search.hourly;
      var srchLimit = toFiniteNumber(srch.limit);
      var srchReq = toFiniteNumber(srch.requests);
      if (srchLimit !== null && srchReq !== null) {
        var srchOpts = {
          label: "Search",
          used: srchReq,
          limit: srchLimit,
          format: { kind: "count", suffix: "requests" },
          periodDurationMs: ONE_HOUR_MS,
        };
        var srchReset = ctx.util.toIso(srch.renewsAt);
        if (srchReset) srchOpts.resetsAt = srchReset;
        lines.push(ctx.line.progress(srchOpts));
      }
    }

    if (lines.length === 0) {
      var keys = Object.keys(json).filter(function (k) {
        return k !== "data";
      });
      ctx.host.log.warn(
        "Synthetic /v2/quotas: no quota rows matched; top-level keys: " + keys.join(", ")
      );
      lines.push(
        ctx.line.badge({
          label: "Quotas",
          text:
            "API OK — no fields matched (check Synthetic API changes or open a GitHub issue)",
          color: "#64748b",
        })
      );
    }

    return { lines: lines };
  }

  globalThis.__openusage_plugin = { id: "synthetic", probe: probe };
})();
