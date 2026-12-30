import { readFileSync } from "node:fs";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { makePluginTestContext } from "../test-helpers.js";

const AUTH_FILE = "~/.commandcode/auth.json";
const API_BASE = "https://api.commandcode.ai";

const loadPlugin = async () => {
  await import("./plugin.js");
  return globalThis.__openusage_plugin;
};

// Synthetic fixtures matching the expected API response shapes.
function makeCreditsResponse(overrides = {}) {
  return {
    credits: {
      belowThreshold: false,
      creditThreshold: 0,
      monthlyCredits: 6.5961,
      purchasedCredits: 0,
      freeCredits: 0,
      ...overrides,
    },
  };
}

function makeUsageSummaryResponse(overrides = {}) {
  return {
    totalCount: 1146,
    totalCost: 3.4101,
    averageCost: 0.00297565445026178,
    successRate: 100,
    completedCount: 1146,
    failedCount: 0,
    totalTokensIn: "43405968",
    totalTokensOut: "364377",
    totalTokens: "43770345",
    totalCredits: 3.4101,
    totalFreeCredits: 0,
    totalMonthlyCredits: 3.4101,
    totalPurchasedCredits: 0,
    models: [
      { model: "deepseek/deepseek-v4-pro", totalCost: 3.1629, count: 1027 },
      { model: "moonshotai/Kimi-K2.5", totalCost: 0.2185, count: 41 },
    ],
    ...overrides,
  };
}

function makeSubscriptionResponse(overrides = {}) {
  return {
    success: true,
    data: {
      id: "sub_abc123",
      status: "active",
      userId: "user_abc",
      orgId: null,
      planId: "individual-go",
      currentPeriodStart: "2026-05-05T05:34:26.000Z",
      currentPeriodEnd: "2026-06-05T05:34:26.000Z",
      ...overrides,
    },
  };
}

function makeWhoamiResponse() {
  return {
    success: true,
    user: {
      id: "00000000-0000-4000-8000-000000000001",
      name: "Fixture User",
      email: "fixture-user@example.invalid",
      userName: "fixture-user",
    },
    org: null,
  };
}

function mockEndpoints(ctx, credits, usage, sub, extraMatcher) {
  ctx.host.http.request.mockImplementation((opts) => {
    var url = String(opts.url);

    if (opts.method === "GET" && url.includes("/alpha/whoami")) {
      return { status: 200, bodyText: JSON.stringify(makeWhoamiResponse()) };
    }
    if (opts.method === "GET" && url.includes("/alpha/billing/credits")) {
      return { status: 200, bodyText: JSON.stringify(credits) };
    }
    if (opts.method === "GET" && url.includes("/alpha/usage/summary")) {
      return { status: 200, bodyText: JSON.stringify(usage) };
    }
    if (opts.method === "GET" && url.includes("/alpha/billing/subscriptions")) {
      return { status: 200, bodyText: JSON.stringify(sub) };
    }

    if (extraMatcher) return extraMatcher(opts);
    return { status: 500, bodyText: "unexpected: " + url };
  });
}

function setAuth(ctx, apiKey) {
  ctx.host.fs.writeText(
    AUTH_FILE,
    JSON.stringify({
      apiKey: apiKey || "user_test_key_abc123",
      userId: "00000000-0000-4000-8000-000000000001",
      userName: "fixture-user",
    }),
  );
}

describe("command-code plugin", () => {
  beforeEach(() => {
    delete globalThis.__openusage_plugin;
    vi.resetModules();
  });

  afterEach(() => {
    vi.restoreAllMocks();
    vi.useRealTimers();
  });

  it("ships plugin metadata with links and expected line layout", () => {
    var manifest = JSON.parse(
      readFileSync("plugins/command-code/plugin.json", "utf8"),
    );

    expect(manifest.id).toBe("command-code");
    expect(manifest.name).toBe("Command Code");
    expect(manifest.brandColor).toBe("#000000");
    expect(manifest.links).toEqual([
      { label: "Studio", url: "https://commandcode.ai/studio" },
    ]);
    expect(manifest.lines).toEqual([
      { type: "progress", label: "Monthly credits", scope: "overview", primaryOrder: 1 },
      { type: "text", label: "Total spent", scope: "overview" },
      { type: "text", label: "Tokens used", scope: "detail" },
      { type: "text", label: "Models", scope: "detail" },
    ]);
  });

  it.each(["windows", "linux", "darwin"])("gives a safe login command when auth is missing on %s", async (platform) => {
    var ctx = makePluginTestContext();
    ctx.app.platform = platform;
    var plugin = await loadPlugin();
    expect(function () { plugin.probe(ctx); }).toThrow("Not logged in. Run `command-code login` to authenticate.");
    expect(ctx.host.http.request).not.toHaveBeenCalled();
  });

  it("gives the same safe login command when the Windows auth file key is empty", async () => {
    var ctx = makePluginTestContext();
    ctx.app.platform = "windows";
    ctx.host.fs.writeText(AUTH_FILE, JSON.stringify({ apiKey: "", userId: "test" }));
    var plugin = await loadPlugin();
    expect(function () { plugin.probe(ctx); }).toThrow("Not logged in. Run `command-code login` to authenticate.");
    expect(ctx.host.http.request).not.toHaveBeenCalled();
  });

  it.each([null, "   "])("does not inherit machine credentials for an additional account with key %j", async (key) => {
    const ctx = makePluginTestContext();
    ctx.account = { instanceId: "command-code:work", baseProviderId: "command-code" };
    ctx.util.providerApiKey = vi.fn(() => key);
    setAuth(ctx, "fixture-base-file-key");
    ctx.host.fs.exists = vi.fn(ctx.host.fs.exists);
    ctx.host.fs.readText = vi.fn(ctx.host.fs.readText);
    ctx.host.env.get.mockImplementation(name => name === "COMMAND_CODE_API_KEY" ? "fixture-base-env-key" : null);
    mockEndpoints(ctx, makeCreditsResponse(), makeUsageSummaryResponse(), makeSubscriptionResponse());
    const plugin = await loadPlugin();
    expect(() => plugin.probe(ctx)).toThrow("No saved Command Code API key for this account");
    expect(ctx.host.env.get).not.toHaveBeenCalled();
    expect(ctx.host.fs.exists).not.toHaveBeenCalled();
    expect(ctx.host.fs.readText).not.toHaveBeenCalled();
    expect(ctx.host.http.request).not.toHaveBeenCalled();
  });

  it.each(["command-code", "command-code:work"])("prioritizes the saved account key for %s", async (instanceId) => {
    const ctx = makePluginTestContext();
    ctx.account = { instanceId, baseProviderId: "command-code" };
    ctx.util.providerApiKey = vi.fn(() => "fixture-saved-key");
    setAuth(ctx, "fixture-base-file-key");
    ctx.host.fs.exists = vi.fn(ctx.host.fs.exists);
    ctx.host.env.get.mockReturnValue("fixture-base-env-key");
    mockEndpoints(ctx, makeCreditsResponse(), makeUsageSummaryResponse(), makeSubscriptionResponse());
    (await loadPlugin()).probe(ctx);
    expect(ctx.host.http.request.mock.calls.every(([opts]) => opts.headers.Authorization === "Bearer fixture-saved-key")).toBe(true);
    expect(ctx.host.env.get).not.toHaveBeenCalled();
    expect(ctx.host.fs.exists).not.toHaveBeenCalled();
  });

  it.each([["command-code", 401], ["command-code", 403], ["command-code:work", 401], ["command-code:work", 403]])(
    "gives saved-account guidance for %s rejected whoami status %s", async (instanceId, status) => {
    const ctx = makePluginTestContext();
    ctx.account = { instanceId, baseProviderId: "command-code" };
    ctx.util.providerApiKey = vi.fn(() => "fixture-saved-key");
    ctx.host.env.get.mockReturnValue("fixture-base-env-key");
    ctx.host.http.request.mockReturnValue({ status, bodyText: "{}" });
    const plugin = await loadPlugin();
    expect(() => plugin.probe(ctx)).toThrow("Command Code API key rejected. Update this account's saved API key.");
    expect(ctx.host.http.request).toHaveBeenCalledTimes(1);
    expect(ctx.host.http.request.mock.calls[0][0].headers.Authorization).toBe("Bearer fixture-saved-key");
    expect(ctx.host.env.get).not.toHaveBeenCalled();
  });

  it.each([401, 403])("gives base account recovery guidance for rejected whoami status %s", async (status) => {
    const ctx = makePluginTestContext();
    ctx.account = { instanceId: "command-code", baseProviderId: "command-code" };
    setAuth(ctx, "fixture-base-file-key");
    ctx.host.env.get.mockImplementation(name => name === "COMMAND_CODE_API_KEY" ? "fixture-base-env-key" : null);
    ctx.host.http.request.mockReturnValue({ status, bodyText: "{}" });
    const plugin = await loadPlugin();
    expect(() => plugin.probe(ctx)).toThrow("Command Code API key rejected. Run `command-code login` or check COMMAND_CODE_API_KEY.");
    expect(ctx.host.http.request).toHaveBeenCalledTimes(1);
    expect(ctx.host.http.request.mock.calls[0][0].headers.Authorization).toBe("Bearer fixture-base-env-key");
  });

  it("retains base auth-file fallback when the environment key is blank", async () => {
    const ctx = makePluginTestContext();
    ctx.account = { instanceId: "command-code", baseProviderId: "command-code" };
    setAuth(ctx, "fixture-base-file-key");
    ctx.host.env.get.mockImplementation(name => name === "COMMAND_CODE_API_KEY" ? "  " : null);
    mockEndpoints(ctx, makeCreditsResponse(), makeUsageSummaryResponse(), makeSubscriptionResponse());
    (await loadPlugin()).probe(ctx);
    expect(ctx.host.http.request.mock.calls.every(([opts]) => opts.headers.Authorization === "Bearer fixture-base-file-key")).toBe(true);
  });

  it("throws when API is unreachable", async () => {
    var ctx = makePluginTestContext();
    setAuth(ctx);
    ctx.host.http.request.mockImplementation(function () {
      throw new Error("network error");
    });
    var plugin = await loadPlugin();
    expect(function () { plugin.probe(ctx); }).toThrow("Command Code API unreachable");
  });

  it.each([{ status: 500, bodyText: "{}" }, { status: 200, bodyText: "not-json" }])(
    "preserves non-auth whoami failure behavior for %j", async (response) => {
    const ctx = makePluginTestContext();
    setAuth(ctx, "fixture-base-file-key");
    ctx.host.http.request.mockReturnValue(response);
    const plugin = await loadPlugin();
    expect(() => plugin.probe(ctx)).toThrow("Command Code API unreachable. Check your connection.");
    expect(ctx.host.http.request).toHaveBeenCalledTimes(1);
  });

  it("returns progress bar with correct percentage from real API values", async () => {
    var ctx = makePluginTestContext();
    setAuth(ctx);
    mockEndpoints(
      ctx,
      makeCreditsResponse(),   // monthlyCredits: 6.5961 (remaining)
      makeUsageSummaryResponse(), // totalMonthlyCredits: 3.4101 (used)
      makeSubscriptionResponse(),
    );

    var plugin = await loadPlugin();
    var result = plugin.probe(ctx);

    // total plan = 3.4101 + 6.5961 = 10.0062
    // used% = 3.4101 / 10.0062 = 34.1%
    expect(result.plan).toBe("Individual Go");

    var monthlyLine = result.lines.find(function (l) { return l.label === "Monthly credits"; });
    expect(monthlyLine).toBeTruthy();
    expect(monthlyLine.type).toBe("progress");
    expect(Math.round(monthlyLine.used)).toBe(34);

    var spentLine = result.lines.find(function (l) { return l.label === "Total spent"; });
    expect(spentLine).toBeTruthy();
    expect(spentLine.value).toContain("$3.41");
  });

  it.each([null, "", false, [], {}])("omits unknown monthly balances or usage (%#) without hiding other measurements", async (value) => {
    for (const [remaining, used] of [[value, 5], [10, value]]) {
      const ctx = makePluginTestContext()
      setAuth(ctx)
      mockEndpoints(ctx, makeCreditsResponse({monthlyCredits: remaining}), makeUsageSummaryResponse({totalMonthlyCredits: used}), makeSubscriptionResponse())
      const result = (await loadPlugin()).probe(ctx)
      expect(result.lines.find(l => l.label === "Monthly credits")).toBeUndefined()
      expect(result.lines.find(l => l.label === "Total spent")).toBeTruthy()
      expect(result.lines.find(l => l.label === "Tokens used")).toBeTruthy()
    }
  })

  it("includes Authorization header with bearer token", async () => {
    var ctx = makePluginTestContext();
    setAuth(ctx, "my-secret-key");
    mockEndpoints(ctx, makeCreditsResponse(), makeUsageSummaryResponse(), makeSubscriptionResponse());

    var plugin = await loadPlugin();
    plugin.probe(ctx);

    var calls = ctx.host.http.request.mock.calls;
    for (var i = 0; i < calls.length; i++) {
      var headers = calls[i][0].headers;
      expect(headers.Authorization).toBe("Bearer my-secret-key");
    }
  });

  it("shows model breakdown in detail view", async () => {
    var ctx = makePluginTestContext();
    setAuth(ctx);
    mockEndpoints(ctx, makeCreditsResponse(), makeUsageSummaryResponse(), makeSubscriptionResponse());

    var plugin = await loadPlugin();
    var result = plugin.probe(ctx);

    var modelsLine = result.lines.find(function (l) { return l.label === "Models"; });
    expect(modelsLine).toBeTruthy();
    expect(modelsLine.value).toContain("deepseek-v4-pro");
    expect(modelsLine.value).toContain("Kimi-K2.5");
  });

  it("handles empty models array gracefully", async () => {
    var ctx = makePluginTestContext();
    setAuth(ctx);
    mockEndpoints(
      ctx,
      makeCreditsResponse(),
      makeUsageSummaryResponse({ models: [] }),
      makeSubscriptionResponse(),
    );

    var plugin = await loadPlugin();
    var result = plugin.probe(ctx);

    var modelsLine = result.lines.find(function (l) { return l.label === "Models"; });
    expect(modelsLine).toBeUndefined();

    // Should still show progress and text lines
    expect(result.lines.length).toBeGreaterThanOrEqual(2);
    expect(result.lines[0].type).toBe("progress");
  });

  it("handles API returning empty/minimal responses gracefully", async () => {
    var ctx = makePluginTestContext();
    setAuth(ctx);
    // Return empty object for all non-whoami calls
    ctx.host.http.request.mockImplementation(function (opts) {
      var url = String(opts.url);
      if (url.includes("/alpha/whoami")) {
        return { status: 200, bodyText: JSON.stringify(makeWhoamiResponse()) };
      }
      return { status: 200, bodyText: JSON.stringify({}) };
    });

    var plugin = await loadPlugin();
    var result = plugin.probe(ctx);

    expect(result.lines.length).toBe(0);
    expect(result.plan).toBeNull();
  });

  it("uses COMMAND_CODE_API_KEY env var when auth file is missing", async () => {
    var ctx = makePluginTestContext();
    ctx.host.env.get.mockImplementation(function (name) {
      if (name === "COMMAND_CODE_API_KEY") return "env-override-key";
      return null;
    });
    mockEndpoints(ctx, makeCreditsResponse(), makeUsageSummaryResponse(), makeSubscriptionResponse());

    var plugin = await loadPlugin();
    var result = plugin.probe(ctx);

    expect(result.plan).toBe("Individual Go");
    var calls = ctx.host.http.request.mock.calls;
    var firstCall = calls[0];
    expect(firstCall[0].headers.Authorization).toBe("Bearer env-override-key");
  });

  it("shows token count from usage summary", async () => {
    var ctx = makePluginTestContext();
    setAuth(ctx);
    mockEndpoints(ctx, makeCreditsResponse(), makeUsageSummaryResponse(), makeSubscriptionResponse());

    var plugin = await loadPlugin();
    var result = plugin.probe(ctx);

    var tokensLine = result.lines.find(function (l) { return l.label === "Tokens used"; });
    expect(tokensLine).toBeTruthy();
    // 43,770,345 → "44M" tokens
    expect(tokensLine.value).toMatch(/^\d+[KM]?$/);
  });

  it("handles zero totalCost gracefully", async () => {
    var ctx = makePluginTestContext();
    setAuth(ctx);
    mockEndpoints(
      ctx,
      makeCreditsResponse(),
      makeUsageSummaryResponse({ totalCost: 0, totalMonthlyCredits: 0, models: [] }),
      makeSubscriptionResponse(),
    );

    var plugin = await loadPlugin();
    var result = plugin.probe(ctx);

    var spentLine = result.lines.find(function (l) { return l.label === "Total spent"; });
    expect(spentLine).toBeUndefined();
  });

  it("clamps usage percentage at 100", async () => {
    var ctx = makePluginTestContext();
    setAuth(ctx);
    // monthlyUsed (12) + creditsRemaining (5) = total plan (17)
    // used% = 12 / 17 = 70.6% — not hitting clamp.
    // To hit clamp, make used >= total plan:
    mockEndpoints(
      ctx,
      makeCreditsResponse({ monthlyCredits: 0 }),  // remaining = 0
      makeUsageSummaryResponse({ totalMonthlyCredits: 15 }), // used = 15
      makeSubscriptionResponse(),
    );

    var plugin = await loadPlugin();
    var result = plugin.probe(ctx);

    var monthlyLine = result.lines.find(function (l) { return l.label === "Monthly credits"; });
    expect(monthlyLine.used).toBe(100);
  });
});
