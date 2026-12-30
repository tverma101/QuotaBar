(function () {
  const KEYCHAIN_SERVICE = "QuotaBar-copilot";
  // Pre-rebrand entries stored by OpenUsage builds are still readable.
  const LEGACY_KEYCHAIN_SERVICE = "OpenUsage-copilot";
  const GH_KEYCHAIN_SERVICE = "gh:github.com";
  const USAGE_URL = "https://api.github.com/copilot_internal/user";
  const PERIOD_MS = 30 * 24 * 60 * 60 * 1000;

  function readJson(ctx, path) {
    try {
      if (!ctx.host.fs.exists(path)) return null;
      const text = ctx.host.fs.readText(path);
      return ctx.util.tryParseJson(text);
    } catch (e) {
      ctx.host.log.warn("readJson failed for " + path + ": " + String(e));
      return null;
    }
  }

  function writeJson(ctx, path, value) {
    try {
      ctx.host.fs.writeText(path, JSON.stringify(value));
    } catch (e) {
      ctx.host.log.warn("writeJson failed for " + path + ": " + String(e));
    }
  }

  function saveToken(ctx, token) {
    try {
      ctx.host.keychain.writeGenericPassword(
        KEYCHAIN_SERVICE,
        JSON.stringify({ token: token }),
      );
    } catch (e) {
      ctx.host.log.warn("keychain write failed: " + String(e));
    }
    writeJson(ctx, ctx.app.pluginDataDir + "/auth.json", { token: token });
  }

  function clearCachedToken(ctx) {
    try {
      ctx.host.keychain.deleteGenericPassword(KEYCHAIN_SERVICE);
    } catch (e) {
      ctx.host.log.info("keychain delete failed: " + String(e));
    }
    writeJson(ctx, ctx.app.pluginDataDir + "/auth.json", null);
  }

  function loadTokenFromKeychain(ctx) {
    let raw = null;
    try {
      raw = ctx.host.keychain.readGenericPassword(KEYCHAIN_SERVICE);
    } catch (e) {
      ctx.host.log.info("QuotaBar keychain read failed: " + String(e));
    }
    if (!raw) {
      try {
        raw = ctx.host.keychain.readGenericPassword(LEGACY_KEYCHAIN_SERVICE);
      } catch (e) {
        return null;
      }
    }
    if (raw) {
      const parsed = ctx.util.tryParseJson(raw);
      if (parsed && parsed.token) {
        ctx.host.log.info("token loaded from QuotaBar keychain");
        return { token: parsed.token, source: "keychain" };
      }
    }
    return null;
  }

  function loadTokenFromGhCli(ctx, account) {
    try {
      const raw = account
        ? ctx.host.keychain.readGenericPassword(GH_KEYCHAIN_SERVICE, account)
        : ctx.host.keychain.readGenericPassword(GH_KEYCHAIN_SERVICE);
      if (raw) {
        let token = raw;
        if (
          typeof token === "string" &&
          token.indexOf("go-keyring-base64:") === 0
        ) {
          token = ctx.base64.decode(token.slice("go-keyring-base64:".length));
        }
        if (token) {
          ctx.host.log.info("token loaded from gh CLI keychain");
          return { token: token, source: "gh-cli", scoped: Boolean(account) };
        }
      }
    } catch (e) {
      ctx.host.log.info("gh CLI keychain read failed: " + String(e));
    }
    return null;
  }

  function* editorTokens(ctx) {
    const local = ctx.host.env.get("LOCALAPPDATA");
    const roots = local ? [local + "/github-copilot"] : [];
    roots.push("~/.config/github-copilot");
    for (const root of roots) {
      for (const file of ["apps.json", "hosts.json"]) {
        const entries = readJson(ctx, root + "/" + file);
        if (!entries || typeof entries !== "object") continue;
        for (const [host, entry] of Object.entries(entries)) {
          if (host !== "github.com" && !host.startsWith("github.com:")) continue;
          const token = entry && entry.oauth_token;
          if (typeof token === "string" && token.trim()) {
            yield { token: token.trim(), source: "editor" };
          }
        }
      }
    }
  }

  function readGhConfig(ctx) {
    const override = ctx.host.env.get("GH_CONFIG_DIR");
    const roaming = ctx.host.env.get("APPDATA");
    const roots = override
      ? [override]
      : [roaming && roaming + "/GitHub CLI", "~/.config/gh"];
    for (const root of roots) {
      if (!root || !ctx.host.fs.exists(root + "/hosts.yml")) continue;
      try {
        const text = ctx.host.fs.readText(root + "/hosts.yml");
        const config = {};
        let inGitHub = false;
        let indent = null;
        for (const line of text.split(/\r?\n/)) {
          if (!line.trim() || line.trimStart().startsWith("#")) continue;
          const content = line.trim();
          const depth = line.length - line.trimStart().length;
          if (depth === 0) {
            if (inGitHub) break;
            inGitHub = content === "github.com:";
          } else if (inGitHub) {
            if (indent === null) indent = depth;
            if (depth !== indent) continue;
            const match = /^(user|oauth_token):\s*(\S+?)(?:\s+#.*)?$/.exec(content);
            if (match) config[match[1]] = match[2].replace(/^(["'])(.*)\1$/, "$2");
          }
        }
        return config;
      } catch {
        ctx.host.log.warn("could not read GitHub CLI hosts.yml");
        return null;
      }
    }
    return {};
  }

  function loadTokenFromStateFile(ctx) {
    const data = readJson(ctx, ctx.app.pluginDataDir + "/auth.json");
    if (data && data.token) {
      ctx.host.log.info("token loaded from state file");
      return { token: data.token, source: "state" };
    }
    return null;
  }

  function* tokenSources(ctx) {
    const credential = ctx.util.readProviderCredential && ctx.util.readProviderCredential()
    const accessToken = typeof credential?.accessToken === "string" ? credential.accessToken.trim() : "";
    const sessionKey = typeof credential?.sessionKey === "string" ? credential.sessionKey.trim() : "";
    const providerToken = accessToken || sessionKey;
    if (providerToken) {
      ctx.host.log.info("token loaded from provider account");
      yield { token: providerToken, source: "provider-account" };
      return;
    }
    // Only the base provider can discover machine-local GitHub credentials.
    if (ctx.account?.instanceId && ctx.account.instanceId !== "copilot") {
      throw "Add a GitHub token for this Copilot account.";
    }
    yield* editorTokens(ctx);
    const gh = readGhConfig(ctx);
    if (gh && gh.oauth_token) yield { token: gh.oauth_token, source: "gh-config" };
    yield loadTokenFromKeychain(ctx);
    if (gh) yield loadTokenFromGhCli(ctx, gh.user);
    yield loadTokenFromStateFile(ctx);
  }

  function fetchUsage(ctx, token) {
    return ctx.util.request({
      method: "GET",
      url: USAGE_URL,
      headers: {
        Authorization: "token " + token,
        Accept: "application/json",
        "Editor-Version": "vscode/1.96.2",
        "Editor-Plugin-Version": "copilot-chat/0.26.7",
        "User-Agent": "GitHubCopilotChat/0.26.7",
        "X-Github-Api-Version": "2025-04-01",
      },
      timeoutMs: 10000,
    });
  }

  function readNumber(value) {
    if (typeof value === "number" && Number.isFinite(value)) return value;
    if (typeof value === "string" && value.trim()) {
      const n = Number(value);
      return Number.isFinite(n) ? n : null;
    }
    return null;
  }

  function readBool(value) {
    if (typeof value === "boolean") return value;
    if (typeof value === "number") return value !== 0;
    if (typeof value === "string") {
      const v = value.trim().toLowerCase();
      if (v === "true" || v === "1") return true;
      if (v === "false" || v === "0") return false;
    }
    return null;
  }

  function clampPercent(value) {
    if (!Number.isFinite(value)) return 0;
    return Math.min(100, Math.max(0, value));
  }

  function snapshotLine(ctx, label, snapshot, resetDate) {
    if (!snapshot || typeof snapshot !== "object") return null;

    const entitlement = readNumber(snapshot.entitlement);
    const remaining = readNumber(snapshot.remaining);

    if (readBool(snapshot.unlimited) === true || entitlement === -1 || remaining === -1) {
      return null;
    }
    if (entitlement === 0) return null;

    let usedPercent = null;
    const percentRemaining = readNumber(snapshot.percent_remaining);
    if (percentRemaining !== null) {
      usedPercent = clampPercent(100 - percentRemaining);
    } else if (entitlement !== null && entitlement > 0 && remaining !== null) {
      usedPercent = clampPercent(100 - (remaining / entitlement) * 100);
    }
    if (usedPercent === null) return null;

    return ctx.line.progress({
      label: label,
      used: usedPercent,
      limit: 100,
      format: { kind: "percent" },
      resetsAt: ctx.util.toIso(resetDate),
      periodDurationMs: PERIOD_MS,
    });
  }

  function overageLine(ctx, snapshot) {
    if (!snapshot || typeof snapshot !== "object") return null;
    if (readBool(snapshot.overage_permitted) !== true) return null;
    const overage = Math.max(0, readNumber(snapshot.overage_count) || 0);
    return ctx.line.text({
      label: "Extra Usage",
      value: String(Math.floor(overage)),
    });
  }

  function limitedLine(ctx, label, remaining, total, resetDate) {
    const totalNum = readNumber(total);
    const remainingNum = readNumber(remaining);
    if (totalNum === null || totalNum <= 0 || remainingNum === null) return null;
    const used = Math.max(0, totalNum - remainingNum);
    const usedPercent = clampPercent((used / totalNum) * 100);
    return ctx.line.progress({
      label: label,
      used: usedPercent,
      limit: 100,
      format: { kind: "percent" },
      resetsAt: ctx.util.toIso(resetDate),
      periodDurationMs: PERIOD_MS,
    });
  }

  function fetchUserOrgs(ctx, token) {
    return ctx.util.request({
      method: "GET",
      url: "https://api.github.com/user/orgs?per_page=100",
      headers: {
        Authorization: "token " + token,
        Accept: "application/vnd.github+json",
        "User-Agent": "QuotaBar",
        "X-GitHub-Api-Version": "2022-11-28",
      },
      timeoutMs: 15000,
    })
  }

  function fetchOrgBillingSummary(ctx, token, org) {
    const encoded = encodeURIComponent(org)
    return ctx.util.request({
      method: "GET",
      url: "https://api.github.com/orgs/" + encoded + "/settings/billing/usage/summary",
      headers: {
        Authorization: "token " + token,
        Accept: "application/vnd.github+json",
        "User-Agent": "QuotaBar",
        "X-GitHub-Api-Version": "2022-11-28",
      },
      timeoutMs: 15000,
    })
  }

  function orgLoginsFromResponse(ctx, resp) {
    if (resp.status < 200 || resp.status >= 300) return []
    const data = ctx.util.tryParseJson(resp.bodyText)
    if (!Array.isArray(data)) return []
    const out = []
    for (let i = 0; i < data.length; i++) {
      const login = data[i] && data[i].login
      if (typeof login === "string" && login.trim()) out.push(login.trim())
    }
    return out
  }

  function orgBillingLines(ctx, summaryBody) {
    if (!summaryBody || typeof summaryBody !== "object") return null
    const items = summaryBody.usageItems
    if (!Array.isArray(items)) return null
    const creditItems = []
    for (let i = 0; i < items.length; i++) {
      const item = items[i]
      if (!item || typeof item !== "object") continue
      const product = typeof item.product === "string" ? item.product.trim().toLowerCase() : ""
      const unit = typeof item.unitType === "string" ? item.unitType.trim().toLowerCase() : ""
      if (product !== "copilot") continue
      if (unit !== "ai-units" && unit !== "ai-credits") continue
      creditItems.push(item)
    }
    if (creditItems.length === 0) return null
    let credits = 0
    let spend = 0
    for (let i = 0; i < creditItems.length; i++) {
      const item = creditItems[i]
      const qty = readNumber(item.grossQuantity)
      const net = readNumber(item.netAmount)
      if (qty !== null && qty > 0) credits += qty
      if (net !== null && net > 0) spend += net
    }
    return [
      ctx.line.text({ label: "Org Credits", value: String(Math.floor(credits)) + " credits" }),
      ctx.line.text({ label: "Org Spend", value: "$" + spend.toFixed(2) }),
    ]
  }

  function probeOrgBilling(ctx, token) {
    let orgResp
    try {
      orgResp = fetchUserOrgs(ctx, token)
    } catch (e) {
      ctx.host.log.warn("copilot org list failed: " + String(e))
      return []
    }
    const orgs = orgLoginsFromResponse(ctx, orgResp)
    for (let i = 0; i < orgs.length; i++) {
      const org = orgs[i]
      let summaryResp
      try {
        summaryResp = fetchOrgBillingSummary(ctx, token, org)
      } catch (e) {
        ctx.host.log.warn("copilot org billing failed for " + org + ": " + String(e))
        continue
      }
      if (summaryResp.status === 403 || summaryResp.status === 404) continue
      if (summaryResp.status < 200 || summaryResp.status >= 300) continue
      const body = ctx.util.tryParseJson(summaryResp.bodyText)
      const lines = orgBillingLines(ctx, body)
      if (lines && lines.length > 0) return lines
    }
    return []
  }

  function personalCreditsLines(ctx, snapshot) {
    if (!snapshot || typeof snapshot !== "object") return [];
    const creditsUsed = readNumber(snapshot.credits_used);
    if (creditsUsed === null || creditsUsed <= 0) return [];
    return [
      ctx.line.text({
        label: "Credits",
        value: String(Math.floor(creditsUsed)),
      }),
    ];
  }

  function mapUsage(ctx, data, token) {
    const lines = [];
    const resetDate = data.quota_reset_date || data.limited_user_reset_date;
    const snapshots = data.quota_snapshots;

    if (snapshots && typeof snapshots === "object") {
      const premium = snapshots.premium_interactions;
      const creditsLine = snapshotLine(ctx, "Credits", premium, resetDate);
      if (creditsLine) {
        lines.push(creditsLine);
        const extraLine = overageLine(ctx, premium);
        if (extraLine) lines.push(extraLine);
      }

      const chatLine = snapshotLine(ctx, "Chat", snapshots.chat, resetDate);
      if (chatLine) lines.push(chatLine);
      const completionsLine = snapshotLine(ctx, "Completions", snapshots.completions, resetDate);
      if (completionsLine) lines.push(completionsLine);
    }

    if (lines.length === 0 && data.limited_user_quotas && data.monthly_quotas) {
      const lq = data.limited_user_quotas;
      const mq = data.monthly_quotas;
      const reset = data.limited_user_reset_date;
      const chatLine = limitedLine(ctx, "Chat", lq.chat, mq.chat, reset);
      if (chatLine) lines.push(chatLine);
      const completionsLine = limitedLine(ctx, "Completions", lq.completions, mq.completions, reset);
      if (completionsLine) lines.push(completionsLine);
    }

    if (lines.length === 0) {
      if (readBool(data.token_based_billing) === true) {
        const premium = snapshots && typeof snapshots === "object" ? snapshots.premium_interactions : null;
        const personal = personalCreditsLines(ctx, premium);
        const orgLines = token ? probeOrgBilling(ctx, token) : [];
        const managed = personal.concat(orgLines);
        if (!managed.length) {
          managed.push(ctx.line.badge({ label: "Status", text: "No usage data", color: "#a3a3a3" }));
        }
        return { lines: managed };
      }
      throw "Copilot usage data is unavailable for this account.";
    }

    return { lines: lines };
  }

  function probe(ctx) {
    let cred;
    let resp;
    const attempted = new Set();
    for (const candidate of tokenSources(ctx)) {
      if (!candidate || attempted.has(candidate.token)) continue;
      cred = candidate;
      attempted.add(cred.token);
      try {
        resp = fetchUsage(ctx, cred.token);
      } catch (e) {
        ctx.host.log.error("usage request exception: " + String(e));
        throw "Usage request failed. Check your connection.";
      }
      if (resp.status !== 401 && resp.status !== 403) break;
      if (cred.source === "keychain") clearCachedToken(ctx);
    }
    if (!resp) throw "Not logged in. Run `gh auth login` first.";
    if (resp.status === 401 || resp.status === 403) {
      if (cred.source === "provider-account") {
        throw "Token invalid. Update this Copilot account's saved token.";
      }
      throw "Token invalid. Run `gh auth login` to re-authenticate.";
    }

    if (resp.status < 200 || resp.status >= 300) {
      ctx.host.log.error("usage returned error: status=" + resp.status);
      throw (
        "Usage request failed (HTTP " +
        String(resp.status) +
        "). Try again later."
      );
    }

    if (cred.source === "gh-cli" && !cred.scoped) {
      saveToken(ctx, cred.token);
    }

    const data = ctx.util.tryParseJson(resp.bodyText);
    if (data === null) {
      throw "Usage response invalid. Try again later.";
    }

    ctx.host.log.info("usage fetch succeeded");

    let plan = null;
    if (data.copilot_plan) {
      plan = ctx.fmt.planLabel(data.copilot_plan);
    }

    const mapped = mapUsage(ctx, data, cred.token);
    return { plan: plan, lines: mapped.lines };
  }

  globalThis.__openusage_plugin = { id: "copilot", probe };
})();
