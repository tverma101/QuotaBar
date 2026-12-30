import { beforeEach, describe, expect, it, vi } from "vitest";
import { makePluginTestContext } from "../test-helpers.js";

const loadPlugin = async () => {
  await import("./plugin.js");
  return globalThis.__openusage_plugin;
};

function mockEnvKey(ctx, key) {
  ctx.host.env.get.mockImplementation((name) => {
    if (name === "OPENROUTER_API_KEY") return key;
    return null;
  });
}

describe("openrouter plugin", () => {
  beforeEach(() => {
    delete globalThis.__openusage_plugin;
    if (vi.resetModules) vi.resetModules();
  });

  it("throws when no API key is configured", async () => {
    const ctx = makePluginTestContext();
    const plugin = await loadPlugin();
    expect(() => plugin.probe(ctx)).toThrow("No OpenRouter API key");
  });

  it("maps credits and key endpoints independently", async () => {
    const ctx = makePluginTestContext();
    mockEnvKey(ctx, "sk-or-test");
    ctx.host.http.request.mockImplementation((req) => {
      if (req.url.includes("/credits")) {
        return {
          status: 200,
          bodyText: JSON.stringify({ data: { total_usage: 4.5, total_credits: 10 } }),
        };
      }
      if (req.url.includes("/key")) {
        return {
          status: 200,
          bodyText: JSON.stringify({
            data: {
              is_free_tier: false,
              usage_daily: 1.25,
              usage_weekly: 3.5,
              usage_monthly: 8,
              limit: 20,
              limit_remaining: 15,
              usage: 99,
            },
          }),
        };
      }
      return { status: 404, bodyText: "" };
    });

    const plugin = await loadPlugin();
    const result = plugin.probe(ctx);
    expect(result.plan).toBe("Pay as you go");
    expect(result.lines.find((l) => l.label === "Credits")).toBeTruthy();
    expect(result.lines).toEqual(expect.arrayContaining([
      expect.objectContaining({ label: "Balance", value: "$5.5" }),
      expect.objectContaining({ label: "Today", value: "$1.25" }),
      expect.objectContaining({ label: "This Week", value: "$3.5" }),
      expect.objectContaining({ label: "This Month", value: "$8" }),
    ]));
    expect(result.lines.find((l) => l.label === "Key Limit")).toMatchObject({
      used: 5,
      limit: 20,
    });
  });

  it("throws invalid key only when both endpoints reject auth", async () => {
    const ctx = makePluginTestContext();
    mockEnvKey(ctx, "sk-or-bad");
    ctx.host.http.request.mockReturnValue({ status: 403, bodyText: "" });
    const plugin = await loadPlugin();
    expect(() => plugin.probe(ctx)).toThrow("OpenRouter API key invalid");
  });

  it("still returns key metrics when credits endpoint is forbidden", async () => {
    const ctx = makePluginTestContext();
    mockEnvKey(ctx, "sk-or-test");
    ctx.host.http.request.mockImplementation((req) => {
      if (req.url.includes("/credits")) return { status: 403, bodyText: "" };
      return {
        status: 200,
        bodyText: JSON.stringify({ data: { usage_daily: 0.5, is_free_tier: true } }),
      };
    });
    const plugin = await loadPlugin();
    const result = plugin.probe(ctx);
    expect(result.plan).toBe("Free tier");
    expect(result.lines.find((l) => l.label === "Today")).toBeTruthy();
  });

  it("omits unmeasured balances and caps but preserves reported zeroes", async () => {
    const ctx = makePluginTestContext();
    mockEnvKey(ctx, "sk-or-test");
    ctx.host.http.request.mockImplementation(({ url }) => ({
      status: 200,
      bodyText: JSON.stringify({ data: url.endsWith("/credits")
        ? { total_usage: 4.5 }
        : { usage_daily: 0, limit: 20 } }),
    }));
    const plugin = await loadPlugin();
    expect(plugin.probe(ctx).lines.map((line) => line.label)).toEqual(["Today"]);
    expect(ctx.host.log.warn).toHaveBeenCalledWith(expect.stringContaining("remaining amount"));
  });

  it("uses the saved key, then config, then environment", async () => {
    const ctx = makePluginTestContext();
    const path = "~/.config/openusage/openrouter.json";
    mockEnvKey(ctx, "environment-key");
    ctx.host.fs.writeText(path, JSON.stringify({ apiKey: "config-key" }));
    ctx.util.providerApiKey = vi.fn().mockReturnValueOnce("saved-key");
    ctx.host.http.request.mockReturnValue({
      status: 200,
      bodyText: JSON.stringify({ data: { usage_daily: 0 } }),
    });
    const plugin = await loadPlugin();
    plugin.probe(ctx);
    plugin.probe(ctx);
    ctx.host.fs.writeText(path, "");
    plugin.probe(ctx);
    expect(ctx.host.http.request.mock.calls.map(([req]) => req.headers.Authorization)).toEqual([
      "Bearer saved-key", "Bearer saved-key",
      "Bearer config-key", "Bearer config-key",
      "Bearer environment-key", "Bearer environment-key",
    ]);
  });
  it.each([null, "", "  ", false, true, 123, {}, []].map(key => [key]))("fails closed before machine key lookup for an extra account with %j", async (key) => {
    const ctx = makePluginTestContext();
    ctx.app.platform = "windows";
    ctx.account = { instanceId: "openrouter:extra", baseProviderId: "openrouter" };
    ctx.util.providerApiKey = vi.fn(() => key);
    mockEnvKey(ctx, "fixture-machine-key");
    ctx.host.fs.firstExistingAppSupport = vi.fn(() => "C:/fixture/roaming/openrouter.json");
    ctx.host.fs.exists = vi.fn(() => true);
    ctx.host.fs.readText = vi.fn(() => JSON.stringify({ apiKey: "fixture-machine-config" }));
    ctx.host.http.request.mockReturnValue({ status: 200, bodyText: JSON.stringify({ data: { usage_daily: 0 } }) });
    const plugin = await loadPlugin();
    expect(() => plugin.probe(ctx)).toThrow("No saved OpenRouter API key for this account.");
    expect(ctx.host.fs.firstExistingAppSupport).not.toHaveBeenCalled();
    expect(ctx.host.fs.exists).not.toHaveBeenCalled();
    expect(ctx.host.fs.readText).not.toHaveBeenCalled();
    expect(ctx.host.env.get).not.toHaveBeenCalled();
    expect(ctx.host.http.request).not.toHaveBeenCalled();
  });

  it.each(["openrouter", "openrouter:extra"])("uses only the trimmed saved key for %s and retains measured zero", async (id) => {
    const ctx = makePluginTestContext();
    ctx.app.platform = "windows";
    ctx.account = { instanceId: id, baseProviderId: "openrouter" };
    ctx.util.providerApiKey = vi.fn(() => "  fixture-saved-key  ");
    ctx.host.fs.firstExistingAppSupport = vi.fn();
    ctx.host.fs.exists = vi.fn();
    mockEnvKey(ctx, "fixture-machine-key");
    ctx.host.http.request.mockImplementation(({ url }) => ({
      status: 200,
      bodyText: JSON.stringify({ data: url.endsWith("/credits")
        ? { total_usage: 0, total_credits: 0 }
        : { usage_daily: 0, limit: 20, limit_remaining: 20 } }),
    }));
    const result = (await loadPlugin()).probe(ctx);
    expect(result.lines).toEqual(expect.arrayContaining([
      expect.objectContaining({ label: "Today", value: "$0" }),
      expect.objectContaining({ label: "Balance", value: "$0" }),
      expect.objectContaining({ label: "Key Limit", used: 0, limit: 20 }),
    ]));
    expect(ctx.host.http.request.mock.calls.map(([req]) => req.headers.Authorization)).toEqual([
      "Bearer fixture-saved-key", "Bearer fixture-saved-key",
    ]);
    expect(ctx.host.fs.firstExistingAppSupport).not.toHaveBeenCalled();
    expect(ctx.host.fs.exists).not.toHaveBeenCalled();
    expect(ctx.host.env.get).not.toHaveBeenCalled();
  });

  it("loads a base Windows key from a redirected roaming profile before environment", async () => {
    const ctx = makePluginTestContext();
    ctx.app.platform = "windows";
    ctx.account = { instanceId: "openrouter", baseProviderId: "openrouter" };
    const path = "D:/fixture/redirected-roaming/quotabar/openrouter.json";
    ctx.host.fs.writeText(path, JSON.stringify({ apiKey: "fixture-roaming-key" }));
    ctx.host.fs.firstExistingAppSupport = vi.fn((rel) => rel === "quotabar/openrouter.json" ? path : null);
    mockEnvKey(ctx, "fixture-environment-key");
    ctx.host.http.request.mockReturnValue({ status: 200, bodyText: JSON.stringify({ data: { usage_daily: 0 } }) });
    const result = (await loadPlugin()).probe(ctx);
    expect(result.lines).toContainEqual(expect.objectContaining({ label: "Today", value: "$0" }));
    expect(ctx.host.http.request.mock.calls.map(([req]) => req.headers.Authorization)).toEqual([
      "Bearer fixture-roaming-key", "Bearer fixture-roaming-key",
    ]);
    expect(ctx.host.env.get).not.toHaveBeenCalled();
  });

  it.each(["windows", "linux", "darwin"])("retains the legacy config then environment fallbacks on %s", async (platform) => {
    const ctx = makePluginTestContext();
    ctx.app.platform = platform;
    ctx.account = { instanceId: "openrouter", baseProviderId: "openrouter" };
    ctx.host.fs.firstExistingAppSupport = vi.fn(() => null);
    const path = "~/.config/quotabar/openrouter.json";
    ctx.host.fs.writeText(path, JSON.stringify({ apiKey: "fixture-legacy-key" }));
    mockEnvKey(ctx, "fixture-environment-key");
    ctx.host.http.request.mockReturnValue({ status: 200, bodyText: JSON.stringify({ data: { usage_daily: 0 } }) });
    const plugin = await loadPlugin();
    plugin.probe(ctx);
    ctx.host.fs.writeText(path, "");
    plugin.probe(ctx);
    expect(ctx.host.http.request.mock.calls.map(([req]) => req.headers.Authorization)).toEqual([
      "Bearer fixture-legacy-key", "Bearer fixture-legacy-key",
      "Bearer fixture-environment-key", "Bearer fixture-environment-key",
    ]);
    if (platform !== "windows") expect(ctx.host.fs.firstExistingAppSupport).not.toHaveBeenCalled();
  });
  it("keeps the primary config ahead of a lower-priority redirected legacy config", async () => {
    const ctx = makePluginTestContext();
    ctx.app.platform = "windows";
    const legacyPath = "D:/fixture/redirected-roaming/openusage/openrouter.json";
    ctx.host.fs.writeText("~/.config/quotabar/openrouter.json", "fixture-primary-key");
    ctx.host.fs.writeText(legacyPath, "fixture-legacy-roaming-key");
    ctx.host.fs.firstExistingAppSupport = vi.fn((rel) => rel === "openusage/openrouter.json" ? legacyPath : null);
    ctx.host.http.request.mockReturnValue({ status: 200, bodyText: JSON.stringify({ data: { usage_daily: 0 } }) });
    (await loadPlugin()).probe(ctx);
    expect(ctx.host.http.request.mock.calls.map(([req]) => req.headers.Authorization)).toEqual([
      "Bearer fixture-primary-key", "Bearer fixture-primary-key",
    ]);
  });

  it("retains base config fallback if Windows known-folder resolution throws", async () => {
    const ctx = makePluginTestContext();
    ctx.app.platform = "windows";
    ctx.host.fs.firstExistingAppSupport = vi.fn(() => { throw new Error("fixture sensitive path"); });
    ctx.host.fs.writeText("~/.config/quotabar/openrouter.json", "fixture-config-key");
    ctx.host.http.request.mockReturnValue({ status: 200, bodyText: JSON.stringify({ data: { usage_daily: 0 } }) });
    (await loadPlugin()).probe(ctx);
    expect(ctx.host.http.request.mock.calls.map(([req]) => req.headers.Authorization)).toEqual([
      "Bearer fixture-config-key", "Bearer fixture-config-key",
    ]);
    expect(ctx.host.log.warn).toHaveBeenCalledWith("OpenRouter configuration location could not be resolved");
    expect(JSON.stringify(ctx.host.log.warn.mock.calls)).not.toContain("fixture sensitive path");
  });
});
