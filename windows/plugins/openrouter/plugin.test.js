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
    expect(result.lines.find((l) => l.label === "Balance")).toBeTruthy();
    expect(result.lines.find((l) => l.label === "Today")).toBeTruthy();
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

  it("does not share a Windows base profile key with an additional account", async () => {
    const ctx = makePluginTestContext();
    ctx.app.platform = "windows";
    ctx.account = { instanceId: "openrouter:extra", baseProviderId: "openrouter" };
    mockEnvKey(ctx, "fixture-machine");
    ctx.host.fs.firstExistingAppSupport = vi.fn();
    const plugin = await loadPlugin();
    expect(() => plugin.probe(ctx)).toThrow("No saved OpenRouter API key for this account.");
    expect(ctx.host.fs.firstExistingAppSupport).not.toHaveBeenCalled();
    expect(ctx.host.http.request).not.toHaveBeenCalled();
  });

  it("loads OpenRouter key from Windows AppSupport path when present", async () => {
    const ctx = makePluginTestContext();
    ctx.app.platform = "windows";
    const appSupportPath = "C:\\Users\\Alice\\AppData\\Roaming\\quotabar\\openrouter.json";
    ctx.host.fs.writeText(appSupportPath, JSON.stringify({ apiKey: "win-roaming-key" }));
    ctx.host.fs.firstExistingAppSupport = vi.fn((rel) =>
      rel === "quotabar/openrouter.json" ? appSupportPath : null
    );
    ctx.host.http.request.mockReturnValue({
      status: 200,
      bodyText: JSON.stringify({ data: { usage_daily: 0 } }),
    });
    const plugin = await loadPlugin();
    plugin.probe(ctx);
    expect(ctx.host.http.request.mock.calls[0][0].headers.Authorization).toBe("Bearer win-roaming-key");
  });
});
