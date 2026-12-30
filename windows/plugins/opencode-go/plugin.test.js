// @vitest-environment node
import { readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { makeCtx } from "../test-helpers.js";

const AUTH_PATH = "~/.local/share/opencode/auth.json";

const loadPlugin = async () => {
  await import("./plugin.js");
  return globalThis.__openusage_plugin;
};

function setAuth(ctx, value = "go-key") {
  ctx.host.fs.writeText(
    AUTH_PATH,
    JSON.stringify({
      "opencode-go": { type: "api-key", key: value },
    }),
  );
}

function mockDatabase(ctx, path) {
  const db = new DatabaseSync(":memory:");
  ctx.host.fs.writeText(path, "");
  ctx.host.sqlite.query.mockImplementation((actualPath, sql) => {
    expect(actualPath).toBe(path);
    return JSON.stringify(db.prepare(sql).all());
  });
  db.exec("CREATE TABLE migration(id); CREATE TABLE credential(value, integration_id, active, time_updated, id);");
  return db;
}

function withHistoryMemo(ctx) {
  const entries = new Map();
  const memo = { stamp: "original" };
  Object.assign(ctx.host.sqlite, {
    stamp: () => memo.stamp,
    memoGet: (key, stamp) => entries.get(key)?.stamp === stamp ? entries.get(key).value : "",
    memoSet: vi.fn((key, stamp, value) => entries.set(key, { stamp, value })),
  });
  return memo;
}

function setHistoryQuery(ctx, rows) {
  const db = mockDatabase(ctx, "~/.local/share/opencode/opencode.db");
  db.exec("CREATE TABLE message(id, time_created, data)");
  const insert = db.prepare("INSERT INTO message VALUES (?, ?, ?)");
  rows.forEach(({ createdMs, cost }, id) => insert.run(String(id), createdMs,
    JSON.stringify({ role: "assistant", providerID: "opencode-go", cost })));
}

function setUsageApi(ctx, { status = 200, headers = {}, body } = {}) {
  ctx.host.http.request.mockImplementation((opts) => {
    expect(opts.method).toBe("GET");
    expect(opts.url).toBe("https://opencode.ai/zen/go/v1/usage");
    expect(opts.headers.Authorization).toBe("Bearer go-key");
    return {
      status,
      headers,
      bodyText: typeof body === "string" ? body : JSON.stringify(body),
    };
  });
}

const API_USAGE = {
  usage: {
    rolling: { percent: 12.5, resetsAt: "2026-03-06T17:00:00.000Z" },
    weekly: { percent: 40, resetsAt: "2026-03-09T00:00:00.000Z" },
    monthly: { percent: 8, resetsAt: "2026-04-01T00:00:00.000Z" },
  },
};

describe("opencode-go plugin", () => {
  beforeEach(() => {
    delete globalThis.__openusage_plugin;
    vi.resetModules();
  });

  afterEach(() => {
    vi.restoreAllMocks();
    vi.useRealTimers();
  });

  it("ships plugin metadata with links and expected line layout", () => {
    const manifest = JSON.parse(
      readFileSync("plugins/opencode-go/plugin.json", "utf8"),
    );

    expect(manifest.id).toBe("opencode-go");
    expect(manifest.name).toBe("OpenCode Go");
    expect(manifest.brandColor).toBe("#000000");
    expect(manifest.links).toEqual([
      { label: "Console", url: "https://opencode.ai/auth" },
      { label: "Docs", url: "https://opencode.ai/docs/go/" },
    ]);
    expect(manifest.lines).toEqual([
      { type: "progress", label: "Session", scope: "overview", primaryOrder: 1 },
      { type: "progress", label: "Weekly", scope: "overview" },
      { type: "progress", label: "Monthly", scope: "detail" },
      { type: "text", label: "Today", scope: "detail" },
      { type: "text", label: "Yesterday", scope: "detail" },
      { type: "text", label: "Last 30 Days", scope: "detail" },
      { type: "barChart", label: "Usage Trend", scope: "detail" },
    ]);
  });

  it("refreshes time windows, Go meters and projections without querying unchanged messages", async () => {
    vi.useFakeTimers();
    const now = new Date(2026, 2, 6, 12);
    vi.setSystemTime(now);
    const ctx = makeCtx();
    const memo = withHistoryMemo(ctx);
    const db = mockDatabase(ctx, "~/.local/share/opencode/opencode.db");
    db.exec("CREATE TABLE message(id, time_created, data)");
    const insert = db.prepare("INSERT INTO message VALUES (?, ?, ?)");
    const data = JSON.stringify({ role: "assistant", providerID: "opencode-go", cost: 3, tokens: { total: 10 } });
    insert.run("first", now.getTime() - 60_000, data);
    const scan = vi.fn(() => JSON.stringify([{ createdMs: Date.now(), tokens: 2, cost: 0, go: false }]));
    ctx.host.opencodeGateway = { scan };
    const { probe } = await loadPlugin();
    const reads = () => ctx.host.sqlite.query.mock.calls.filter(([, sql]) => sql.includes("FROM message")).length;
    try {
      const first = probe(ctx);
      expect(first.lines.find(line => line.label === "Session").used).toBe(25);
      expect(first.lines.find(line => line.label === "Today").value).toBe("$3.00 · 12 tokens");
      vi.setSystemTime(new Date(2026, 2, 7, 12));
      const tomorrow = probe(ctx);
      expect(tomorrow.lines.find(line => line.label === "Session").used).toBe(0);
      expect(tomorrow.lines.find(line => line.label === "Today").value).toBe("$0.00 · 2 tokens");
      expect(tomorrow.lines.find(line => line.label === "Yesterday").value).toBe("$3.00 · 10 tokens");
      setAuth(ctx);
      setUsageApi(ctx, { body: API_USAGE });
      expect(probe(ctx).lines[0].used).toBe(12.5);
      expect(scan).toHaveBeenCalledTimes(3);
      expect(reads()).toBe(1);
      insert.run("second", Date.now(), data);
      memo.stamp = "changed";
      expect(probe(ctx).lines.find(line => line.label === "Today").value).toBe("$3.00 · 12 tokens");
      expect(reads()).toBe(2);
    } finally {
      db.close();
    }
  });

  it("retries an unreadable or changing source without caching partial rows or using stale login", async () => {
    const ctx = makeCtx();
    const db = mockDatabase(ctx, "~/.local/share/opencode/opencode.db");
    db.exec("CREATE TABLE session_message(id, created_at, data)");
    db.exec("INSERT INTO session_message VALUES ('broken', 0, 'bad json')");
    db.prepare("INSERT INTO session_message VALUES (?, ?, ?)").run("ok", new Date().toISOString(),
      JSON.stringify({ role: "assistant", providerID: "opencode", tokens: { total: 9 } }));
    const { probe } = await loadPlugin();
    const memo = withHistoryMemo(ctx);
    const query = ctx.host.sqlite.query.getMockImplementation();
    ctx.host.sqlite.query.mockImplementation(() => { throw new Error("database is busy"); });
    setAuth(ctx, "stale-go-key");
    try {
      expect(probe(ctx).lines[0].text).toContain("Couldn't Read");
      expect(ctx.host.http.request).not.toHaveBeenCalled();
      expect(ctx.host.sqlite.memoSet).not.toHaveBeenCalled();
      ctx.host.sqlite.query.mockImplementation((path, sql) => {
        if (sql.includes("FROM session_message")) memo.stamp = "changed";
        return query(path, sql);
      });
      expect(probe(ctx).lines.find(line => line.label === "Today").value).toBe("9 tokens");
      expect(ctx.host.sqlite.memoSet).not.toHaveBeenCalled();
      ctx.host.sqlite.query.mockImplementation(query);
      memo.stamp = "";
      expect(probe(ctx).lines.find(line => line.label === "Today").value).toBe("9 tokens");
      expect(ctx.host.sqlite.memoSet).not.toHaveBeenCalled();
      memo.stamp = "stable";
      probe(ctx);
      expect(ctx.host.sqlite.memoSet).toHaveBeenCalledTimes(1);
      expect(ctx.host.sqlite.memoSet.mock.calls[0][2]).not.toContain("stale-go-key");
    } finally {
      db.close();
    }
  });

  it("reuses local history while the database is unchanged", async () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date("2026-03-06T12:00:00.000Z"));
    const ctx = makeCtx();
    setHistoryQuery(ctx, [{ createdMs: Date.parse("2026-03-06T11:00:00.000Z"), cost: 3 }]);
    const memo = withHistoryMemo(ctx);
    const plugin = await loadPlugin();
    const historyReads = () => ctx.host.sqlite.query.mock.calls.filter(([, sql]) => sql.includes("FROM message")).length;
    const first = plugin.probe(ctx);
    expect(plugin.probe(ctx)).toEqual(first);
    expect(historyReads()).toBe(1);
    memo.stamp = "two";
    plugin.probe(ctx);
    expect(historyReads()).toBe(2);
  });

  it("throws when neither auth nor local history is present", async () => {
    const ctx = makeCtx();
    setHistoryQuery(ctx, []);

    const plugin = await loadPlugin();
    expect(() => plugin.probe(ctx)).toThrow(
      "OpenCode Go not detected. Log in with OpenCode Go or use it locally first.",
    );
  });

  it("enables with auth only and uses the official usage API", async () => {
    const ctx = makeCtx();
    setAuth(ctx);
    setUsageApi(ctx, { body: API_USAGE });

    const plugin = await loadPlugin();
    const result = plugin.probe(ctx);

    expect(result.plan).toBe("Go");
    expect(result.lines.map((line) => line.label)).toEqual([
      "Session",
      "Weekly",
      "Monthly",
    ]);
    expect(result.lines[0].used).toBe(12.5);
    expect(result.lines[1].used).toBe(40);
    expect(result.lines[2].used).toBe(8);
    expect(result.lines[0].resetsAt).toBe("2026-03-06T17:00:00.000Z");
    expect(ctx.host.sqlite.query).not.toHaveBeenCalled();
  });

  it("enables with history only when auth is absent", async () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date("2026-03-06T12:00:00.000Z"));

    const ctx = makeCtx();
    setHistoryQuery(ctx, [
      { createdMs: Date.parse("2026-03-06T11:00:00.000Z"), cost: 3 },
    ]);

    const plugin = await loadPlugin();
    const result = plugin.probe(ctx);

    expect(result.plan).toBe("Go");
    expect(result.lines[0].used).toBe(25);
  });

  it("uses row timestamp fallback when JSON timestamp is missing", async () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date("2026-03-06T12:00:00.000Z"));

    const ctx = makeCtx();
    setHistoryQuery(ctx, [
      { createdMs: Date.parse("2026-03-06T09:30:00.000Z"), cost: 1.2 },
    ]);

    const plugin = await loadPlugin();
    const result = plugin.probe(ctx);

    expect(result.lines[0].used).toBe(10);
    expect(result.lines[0].resetsAt).toBe("2026-03-06T14:30:00.000Z");
  });

  it("counts only the rolling 5h window", async () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date("2026-03-06T12:00:00.000Z"));

    const ctx = makeCtx();
    setHistoryQuery(ctx, [
      { createdMs: Date.parse("2026-03-06T06:30:00.000Z"), cost: 9 },
      { createdMs: Date.parse("2026-03-06T08:00:00.000Z"), cost: 2.4 },
      { createdMs: Date.parse("2026-03-06T10:00:00.000Z"), cost: 1.2 },
    ]);

    const plugin = await loadPlugin();
    const result = plugin.probe(ctx);

    expect(result.lines[0].used).toBe(30);
    expect(result.lines[0].resetsAt).toBe("2026-03-06T13:00:00.000Z");
  });

  it("uses UTC Monday boundaries for weekly aggregation", async () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date("2026-03-06T12:00:00.000Z"));

    const ctx = makeCtx();
    setHistoryQuery(ctx, [
      { createdMs: Date.parse("2026-03-01T23:59:59.000Z"), cost: 10 },
      { createdMs: Date.parse("2026-03-02T00:00:00.000Z"), cost: 6 },
      { createdMs: Date.parse("2026-03-05T09:00:00.000Z"), cost: 3 },
    ]);

    const plugin = await loadPlugin();
    const result = plugin.probe(ctx);
    const weeklyLine = result.lines.find((line) => line.label === "Weekly");

    expect(weeklyLine.used).toBe(30);
    expect(weeklyLine.resetsAt).toBe("2026-03-09T00:00:00.000Z");
  });

  it("uses the earliest local usage timestamp as the monthly anchor", async () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date("2026-03-06T12:00:00.000Z"));

    const ctx = makeCtx();
    setHistoryQuery(ctx, [
      { createdMs: Date.parse("2026-02-25T07:53:16.000Z"), cost: 2.181 },
      { createdMs: Date.parse("2026-03-01T00:00:00.000Z"), cost: 0.2 },
      { createdMs: Date.parse("2026-03-04T12:00:00.000Z"), cost: 0.2904 },
    ]);

    const plugin = await loadPlugin();
    const result = plugin.probe(ctx);
    const monthlyLine = result.lines.find((line) => line.label === "Monthly");

    expect(monthlyLine.used).toBe(4.5);
    expect(monthlyLine.resetsAt).toBe("2026-03-25T07:53:16.000Z");
    expect(monthlyLine.periodDurationMs).toBe(28 * 24 * 60 * 60 * 1000);
  });

  it("clamps percentages at 100", async () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date("2026-03-06T12:00:00.000Z"));

    const ctx = makeCtx();
    setHistoryQuery(ctx, [
      { createdMs: Date.parse("2026-03-06T11:00:00.000Z"), cost: 40 },
    ]);

    const plugin = await loadPlugin();
    const result = plugin.probe(ctx);

    expect(result.lines[0].used).toBe(100);
  });

  it("throws when the Go key is rejected", async () => {
    const ctx = makeCtx();
    setAuth(ctx);
    setUsageApi(ctx, { status: 401, body: { error: { type: "AuthError" } } });

    const plugin = await loadPlugin();
    expect(() => plugin.probe(ctx)).toThrow(
      "OpenCode Go key was rejected. Log into OpenCode Go again.",
    );
  });

  it("throws when the key has no Go subscription", async () => {
    const ctx = makeCtx();
    setAuth(ctx);
    setUsageApi(ctx, { status: 403, body: { error: { type: "EntitlementError" } } });

    const plugin = await loadPlugin();
    expect(() => plugin.probe(ctx)).toThrow("No OpenCode Go subscription on this key.");
  });

  it("drops untouched 5h placeholder reset on Session while keeping sub-1% active reset (#1340)", async () => {
    const serverDateMs = Date.parse("2026-07-12T12:00:00.000Z");
    const placeholderIso = new Date(serverDateMs + 5 * 3600 * 1000 + 800).toISOString();
    const ctx = makeCtx();
    setAuth(ctx);
    setUsageApi(ctx, {
      headers: { date: "Sun, 12 Jul 2026 12:00:00 GMT" },
      body: {
        usage: {
          rolling: { percent: 0, resetsAt: placeholderIso },
          weekly: { percent: 0, resetsAt: new Date(serverDateMs + 7 * 86400 * 1000).toISOString() },
          monthly: { percent: 0, resetsAt: new Date(serverDateMs + 30 * 86400 * 1000).toISOString() },
        },
      },
    });

    const plugin = await loadPlugin();
    const untouched = plugin.probe(ctx);
    expect(untouched.lines[0].used).toBe(0);
    expect(untouched.lines[0].resetsAt).toBeUndefined();
    expect(untouched.lines[0].sessionStartSignal).toBe("missingResetDate");
    expect(untouched.lines[1].resetsAt).toBeTruthy();
    expect(untouched.lines[2].resetsAt).toBeTruthy();

    const activeResetIso = new Date(serverDateMs + (5 * 3600 - 30) * 1000).toISOString();
    setUsageApi(ctx, {
      headers: { date: "Sun, 12 Jul 2026 12:00:00 GMT" },
      body: {
        usage: {
          rolling: { percent: 0, resetsAt: activeResetIso },
          weekly: { percent: 1, resetsAt: "2026-07-13T00:00:00.000Z" },
          monthly: { percent: 0, resetsAt: "2026-08-04T11:18:32.000Z" },
        },
      },
    });
    const active = plugin.probe(ctx);
    expect(active.lines[0].used).toBe(0);
    expect(active.lines[0].resetsAt).toBe(activeResetIso);
    expect(active.lines[0].sessionStartSignal).toBe("missingResetDate");
  });

  it("falls back to auth.json when credential table exists before legacy migration (#1358)", async () => {
    const ctx = makeCtx();
    const db = mockDatabase(ctx, "~/.local/share/opencode/opencode.db");
    setAuth(ctx, "go-key");
    setUsageApi(ctx, { body: API_USAGE });

    const plugin = await loadPlugin();
    const result = plugin.probe(ctx);
    db.close();
    expect(result.plan).toBe("Go");
    expect(result.lines[0].used).toBe(12.5);
  });

  it("treats empty credential table as authoritative after legacy import migration (#1358)", async () => {
    const ctx = makeCtx();
    const db = mockDatabase(ctx, "~/.local/share/opencode/opencode.db");
    db.exec("INSERT INTO migration VALUES ('20260805200742_import_legacy_credentials')");
    setAuth(ctx, "stale-go-key");

    const plugin = await loadPlugin();
    expect(() => plugin.probe(ctx)).toThrow(
      "OpenCode Go not detected. Log in with OpenCode Go or use it locally first.",
    );
    db.close();
  });

  it("reads a channel DB at the Windows override and counts migrated messages only once", async () => {
    vi.useFakeTimers();
    const now = new Date(2026, 2, 6, 12);
    vi.setSystemTime(now);
    const ctx = makeCtx();
    ctx.host.env.get.mockImplementation(name => name === "OPENCODE_DATA_DIR" ? "C:\\OpenCode Data" : null);
    const db = mockDatabase(ctx, "C:\\OpenCode Data/opencode-preview.db");
    db.exec("CREATE TABLE message(id, time_created, data); CREATE TABLE session_message(id, time_created, type, data);");
    const ts = now.getTime() - 3600000;
    db.prepare("INSERT INTO message VALUES (?, ?, ?)").run("copy", ts,
      JSON.stringify({ role: "assistant", providerID: "opencode-go", tokens: { total: 10 }, cost: 9 }));
    const insert = db.prepare("INSERT INTO session_message VALUES (?, ?, 'assistant', ?)");
    insert.run("copy", ts, JSON.stringify({ model: { providerID: "opencode-go" }, tokens: { total: 20 }, cost: 3 }));
    insert.run("zen", ts, JSON.stringify({ model: { providerID: "opencode" }, tokens: { total: 30 } }));
    const { lines } = (await loadPlugin()).probe(ctx);
    expect(lines.find(line => line.label === "Session").used).toBe(25);
    expect(lines.find(line => line.label === "Today").value).toBe("50 tokens");
    expect(ctx.host.usageDaily.ingest.mock.calls[0][0].daily).toEqual([
      { date: "2026-03-06", totalTokens: 50, totalCost: null },
    ]);
    db.close();
  });

  it("reads Windows additional history profiles without reading their credentials or double-counting messages", async () => {
    vi.useFakeTimers();
    const now = new Date(2026, 2, 6, 12);
    vi.setSystemTime(now);
    const ctx = makeCtx();
    ctx.app.platform = "windows";
    const primary = "C:\\Primary, Profile";
    const extra = "D:\\Other Profile";
    ctx.host.env.get.mockImplementation(name => name === "OPENCODE_DATA_DIR" ? primary : null);
    const historyRoots = vi.fn(() => JSON.stringify([primary, extra]));
    ctx.host.opencodeGateway = { historyRoots, historyListDir: path => ctx.host.fs.listDir(path), scan: () => "[]" };
    const databases = new Map();
    const ts = now.getTime() - 60_000;
    for (const [root, rows] of [[primary, [["shared", 10]]], [extra, [["shared", 100], ["extra", 20]]]]) {
      const path = root + "/opencode.db";
      const db = new DatabaseSync(":memory:");
      databases.set(path, db);
      ctx.host.fs.writeText(path, "");
      db.exec("CREATE TABLE migration(id); CREATE TABLE credential(value, integration_id, active, time_updated, id); CREATE TABLE message(id, time_created, data);");
      const insert = db.prepare("INSERT INTO message VALUES (?, ?, ?)");
      for (const [id, tokens] of rows) insert.run(id, ts,
        JSON.stringify({ role: "assistant", providerID: "opencode-go", tokens: { total: tokens }, cost: 1 }));
    }
    databases.get(extra + "/opencode.db").exec("INSERT INTO credential VALUES ('{\"key\":\"fixture-extra-key\"}', 'opencode-go', 1, 1, 1)");
    ctx.host.fs.writeText(extra + "/auth.json", '{"opencode-go":{"key":"fixture-extra-key"}}');
    ctx.host.sqlite.query.mockImplementation((actualPath, sql) => {
      expect(databases.has(actualPath)).toBe(true);
      if (actualPath.startsWith(extra)) expect(sql).not.toMatch(/FROM (credential|migration)/);
      return JSON.stringify(databases.get(actualPath).prepare(sql).all());
    });
    const { lines } = (await loadPlugin()).probe(ctx);
    expect(historyRoots).toHaveBeenCalledExactlyOnceWith(primary, "");
    expect(lines.find(line => line.label === "Today").value).toBe("$2.00 · 30 tokens");
    expect(ctx.host.http.request).not.toHaveBeenCalled();
    for (const db of databases.values()) db.close();
  });

  it("uses the existing native Windows local-data fallback for history only", async () => {
    vi.useFakeTimers();
    const now = new Date(2026, 2, 6, 12);
    vi.setSystemTime(now);
    const ctx = makeCtx();
    ctx.app.platform = "windows";
    const root = "C:\\Fixture Local/opencode";
    ctx.host.opencodeGateway = { historyRoots: () => JSON.stringify([root]), historyListDir: path => ctx.host.fs.listDir(path), scan: () => "[]" };
    const db = mockDatabase(ctx, root + "/opencode.db");
    db.exec("CREATE TABLE message(id, time_created, data)");
    db.prepare("INSERT INTO message VALUES (?, ?, ?)").run("fixture", now.getTime() - 60000,
      JSON.stringify({ role: "assistant", providerID: "opencode-go", tokens: { total: 7 }, cost: 1 }));
    db.exec("INSERT INTO credential VALUES ('{\"key\":\"fixture-local-key\"}', 'opencode-go', 1, 1, 1)");
    ctx.host.fs.writeText(root + "/auth.json", '{"opencode-go":{"key":"fixture-local-key"}}');
    const { lines } = (await loadPlugin()).probe(ctx);
    expect(lines.find(line => line.label === "Today").value).toBe("$1.00 · 7 tokens");
    expect(ctx.host.http.request).not.toHaveBeenCalled();
    expect(ctx.host.sqlite.query.mock.calls.every(([, sql]) => !/FROM (credential|migration)/.test(sql))).toBe(true);
    db.close();
  });

  it("does not publish partial history if Windows history-root resolution fails", async () => {
    vi.useFakeTimers();
    const now = new Date(2026, 2, 6, 12);
    vi.setSystemTime(now);
    const ctx = makeCtx();
    ctx.app.platform = "windows";
    const shellOnly = "D:\\ShellOnly";
    ctx.host.env.get.mockImplementation(name => name === "OPENCODE_DATA_DIR" ? shellOnly : null);
    const db = mockDatabase(ctx, shellOnly + "/opencode.db");
    db.exec("CREATE TABLE message(id, time_created, data)");
    db.prepare("INSERT INTO message VALUES (?, ?, ?)").run("fixture", now.getTime() - 60000,
      JSON.stringify({ role: "assistant", providerID: "opencode-go", tokens: { total: 7 }, cost: 1 }));
    const historyRoots = vi.fn(() => "null");
    const scan = vi.fn(() => "[]");
    ctx.host.opencodeGateway = { historyRoots, historyListDir: path => ctx.host.fs.listDir(path), scan };
    const { lines } = (await loadPlugin()).probe(ctx);
    expect(lines.find(line => line.label === "History")?.text).toBe("Couldn't Read Local OpenCode Usage");
    expect(ctx.host.usageDaily.ingest).not.toHaveBeenCalled();
    expect(historyRoots).toHaveBeenCalledExactlyOnceWith(shellOnly, "");
    expect(scan).not.toHaveBeenCalled();
    db.close();
  });

  it.each(["disappeared", "unreadable"])("rejects partial Windows history when returned extra root is %s", async (failure) => {
    vi.useFakeTimers();
    const now = new Date(2026, 2, 6, 12);
    vi.setSystemTime(now);
    const ctx = makeCtx();
    ctx.app.platform = "windows";
    const primary = "C:\\Primary";
    const extra = "D:\\Extra";
    ctx.host.env.get.mockImplementation(name => name === "OPENCODE_DATA_DIR" ? primary : null);
    const db = mockDatabase(ctx, primary + "/opencode.db");
    db.exec("CREATE TABLE message(id, time_created, data)");
    db.prepare("INSERT INTO message VALUES (?, ?, ?)").run("fixture", now.getTime() - 60000,
      JSON.stringify({ role: "assistant", providerID: "opencode-go", tokens: { total: 7 }, cost: 1 }));
    const exists = ctx.host.fs.exists;
    ctx.host.fs.exists = path => path === extra ? failure === "unreadable" : exists(path);
    const listDir = ctx.host.fs.listDir;
    ctx.host.fs.listDir = vi.fn(path => {
      if (path === extra) throw new Error("fixture directory read failed");
      return listDir(path);
    });
    const scan = vi.fn(() => "[]");
    ctx.host.opencodeGateway = {
      historyRoots: () => JSON.stringify([primary, extra]),
      historyListDir: path => ctx.host.fs.listDir(path), scan,
    };
    try {
      const { lines } = (await loadPlugin()).probe(ctx);
      expect(lines.find(line => line.label === "History")?.text).toBe("Couldn't Read Local OpenCode Usage");
      expect(lines.find(line => line.label === "Today")).toBeUndefined();
      expect(ctx.host.usageDaily.ingest).not.toHaveBeenCalled();
      expect(scan).not.toHaveBeenCalled();
    } finally { db.close(); }
  });

  it.each([
    ["C:\\", "C:\\"],
    ["\\\\?\\C:\\", "\\\\?\\C:\\"],
    ["\\\\server\\share\\", "\\\\server\\share\\"],
    ["\\\\?\\UNC\\server\\share\\", "\\\\?\\UNC\\server\\share\\"],
    ["\\\\?\\UNC\\server\\share", "\\\\?\\UNC\\server\\share\\"],
  ])("keeps Windows root %s absolute for primary auth and history", async (root, prefix) => {
    vi.useFakeTimers();
    const now = new Date(2026, 2, 6, 12);
    vi.setSystemTime(now);
    const ctx = makeCtx();
    ctx.app.platform = "windows";
    ctx.host.env.get.mockImplementation(name => name === "OPENCODE_DATA_DIR" ? root : null);
    const dbPath = prefix + "opencode.db";
    const authPath = prefix + "auth.json";
    const db = mockDatabase(ctx, dbPath);
    db.exec("CREATE TABLE message(id, time_created, data)");
    db.prepare("INSERT INTO message VALUES (?, ?, ?)").run("fixture", now.getTime() - 60000,
      JSON.stringify({ role: "assistant", providerID: "opencode-go", tokens: { total: 7 }, cost: 1 }));
    ctx.host.fs.writeText(authPath, '{"opencode-go":{"key":"go-key"}}');
    const exists = ctx.host.fs.exists;
    ctx.host.fs.exists = path => path === root || exists(path);
    ctx.host.fs.listDir = vi.fn(path => {
      expect(path).toBe(root);
      return ["opencode.db", "auth.json"];
    });
    ctx.host.opencodeGateway = {
      historyRoots: () => JSON.stringify([root]),
      historyListDir: path => ctx.host.fs.listDir(path), scan: () => "[]",
    };
    setUsageApi(ctx, { body: API_USAGE });
    try {
      const { lines } = (await loadPlugin()).probe(ctx);
      expect(lines.find(line => line.label === "Today").value).toBe("$1.00 · 7 tokens");
      expect(lines.find(line => line.label === "Session")?.used).toBe(12.5);
      expect(ctx.host.http.request).toHaveBeenCalledTimes(1);
      expect(ctx.host.sqlite.query.mock.calls.every(([path]) => path === dbPath)).toBe(true);
    } finally { db.close(); }
  });

  it("keeps a Windows drive-root XDG directory absolute", async () => {
    vi.useFakeTimers();
    const now = new Date(2026, 2, 6, 12);
    vi.setSystemTime(now);
    const ctx = makeCtx();
    ctx.app.platform = "windows";
    const xdg = "C:\\";
    const root = "C:\\opencode";
    ctx.host.env.get.mockImplementation(name => name === "XDG_DATA_HOME" ? xdg : null);
    const db = mockDatabase(ctx, root + "/opencode.db");
    db.exec("CREATE TABLE message(id, time_created, data)");
    db.prepare("INSERT INTO message VALUES (?, ?, ?)").run("fixture", now.getTime() - 60_000,
      JSON.stringify({ role: "assistant", providerID: "opencode-go", tokens: { total: 7 }, cost: 1 }));
    ctx.host.fs.writeText(root + "/auth.json", '{"opencode-go":{"key":"go-key"}}');
    const historyRoots = vi.fn(() => JSON.stringify([root]));
    ctx.host.opencodeGateway = { historyRoots, historyListDir: path => ctx.host.fs.listDir(path), scan: () => "[]" };
    setUsageApi(ctx, { body: API_USAGE });
    try {
      const { lines } = (await loadPlugin()).probe(ctx);
      expect(lines.find(line => line.label === "Session")?.used).toBe(12.5);
      expect(lines.find(line => line.label === "Today")?.value).toBe("$1.00 · 7 tokens");
      expect(historyRoots).toHaveBeenCalledExactlyOnceWith("", xdg);
      expect(ctx.host.http.request).toHaveBeenCalledTimes(1);
    } finally { db.close(); }
  });

  it("never resolves shared Windows profile roots from an additional account card", async () => {
    const ctx = makeCtx();
    ctx.app.platform = "windows";
    ctx.account = { instanceId: "opencode-go:account" };
    ctx.util.providerApiKey = () => "go-key";
    const historyRoots = vi.fn(() => "[]");
    const scan = vi.fn(() => "[]");
    ctx.host.opencodeGateway = { historyRoots, historyListDir: path => ctx.host.fs.listDir(path), scan };
    setUsageApi(ctx, { body: API_USAGE });
    const { lines } = (await loadPlugin()).probe(ctx);
    expect(lines.find(line => line.label === "Session")?.used).toBe(12.5);
    expect(ctx.host.env.get).not.toHaveBeenCalled();
    expect(historyRoots).not.toHaveBeenCalled();
    expect(scan).not.toHaveBeenCalled();
    expect(ctx.host.usageDaily.ingest).not.toHaveBeenCalled();
  });

  it("includes projected tokens without saving shared history again for an account instance", async () => {
    vi.useFakeTimers();
    const now = new Date(2026, 2, 6, 12);
    vi.setSystemTime(now);
    const ctx = makeCtx();
    const scan = vi.fn(() => JSON.stringify([
      { createdMs: now.getTime() - 60000, tokens: 123, cost: null, go: true },
    ]));
    ctx.host.opencodeGateway = { scan };
    const { probe } = await loadPlugin();
    expect(probe(ctx).lines.find(line => line.label === "Today").value).toBe("123 tokens");
    ctx.account = { instanceId: "opencode-go:account" };
    setUsageApi(ctx, { body: API_USAGE });
    ctx.util.providerApiKey = () => "go-key";
    expect(probe(ctx).lines.map(line => line.label)).toEqual(["Session", "Weekly", "Monthly"]);
    expect(scan).toHaveBeenCalledTimes(1);
    expect(ctx.host.usageDaily.ingest).toHaveBeenCalledTimes(1);
  });

  it("uses the schema's provider precedence for Go quota and total spend", async () => {
    vi.useFakeTimers();
    const now = new Date(2026, 2, 6, 12);
    vi.setSystemTime(now);
    const ctx = makeCtx();
    const db = mockDatabase(ctx, "~/.local/share/opencode/opencode.db");
    db.exec("CREATE TABLE message(id, time_created, data);");
    db.prepare("INSERT INTO message VALUES (?, ?, ?)").run("zen", now.getTime(),
      JSON.stringify({ role: "assistant", providerID: "opencode", model: { providerID: "opencode-go" },
        tokens: { total: 15 }, cost: 3 }));
    const result = (await loadPlugin()).probe(ctx);
    expect(result.plan).toBe("Zen");
    expect(result.lines.find(line => line.label === "Session")).toBeUndefined();
    expect(result.lines.find(line => line.label === "Today").value).toBe("$3.00 · 15 tokens");
    db.close();
  });

  it("normalizes epoch-seconds timestamps and handles missing time_created or created_at columns", async () => {
    vi.useFakeTimers();
    const now = new Date(2026, 2, 6, 12);
    vi.setSystemTime(now);
    const ctx = makeCtx();
    const db = mockDatabase(ctx, "~/.local/share/opencode/opencode.db");
    db.exec("CREATE TABLE session_message(id, created_at, data); CREATE TABLE message(id, data);");
    const tsSeconds = Math.floor((now.getTime() - 60_000) / 1000);
    db.prepare("INSERT INTO session_message VALUES (?, ?, ?)").run(
      "v2-sec",
      tsSeconds,
      JSON.stringify({ role: "assistant", model: { providerID: "opencode-go" }, tokens: { input: 100, output: 20 }, cost: 1.2 }),
    );
    db.prepare("INSERT INTO message VALUES (?, ?)").run(
      "v1-notimecol",
      JSON.stringify({
        role: "assistant",
        providerID: "opencode-go",
        time: { created: tsSeconds },
        tokens: { input: 50, output: 10 },
        cost: 0.6,
      }),
    );
    try {
      const result = (await loadPlugin()).probe(ctx);
      expect(result.plan).toBe("Go");
      expect(result.lines.find(line => line.label === "Session")?.used).toBe(15);
      expect(result.lines.find(line => line.label === "Today")?.value).toBe("$1.80 · 180 tokens");
      expect(result.lines.find(line => line.label === "History")).toBeUndefined();
    } finally {
      db.close();
    }
  });

  it("reads OPENCODE_DB explicit database override on Windows", async () => {
    vi.useFakeTimers();
    const now = new Date(2026, 2, 6, 12);
    vi.setSystemTime(now);
    const ctx = makeCtx();
    ctx.app.platform = "windows";
    const explicitDb = "D:\\CustomOpenCode\\custom.sqlite";
    ctx.host.env.get.mockImplementation(name => name === "OPENCODE_DB" ? explicitDb : null);
    const db = mockDatabase(ctx, explicitDb);
    db.exec("INSERT INTO credential VALUES ('{\"key\":\"fixture-history-only\"}', 'opencode-go', 1, 1, 1)");
    db.exec("CREATE TABLE session_message(id, type, time_created, data);");
    db.prepare("INSERT INTO session_message VALUES (?, 'assistant', ?, ?)").run(
      "m1",
      now.getTime() - 60_000,
      JSON.stringify({ model: { providerID: "opencode-go" }, tokens: { total: 42 }, cost: 2.4 }),
    );
    ctx.host.opencodeGateway = {
      historyRoots: () => JSON.stringify([]),
      historyListDir: () => [],
      scan: () => "[]",
    };
    try {
      const result = (await loadPlugin()).probe(ctx);
      expect(ctx.host.http.request).not.toHaveBeenCalled();
      expect(ctx.host.sqlite.query.mock.calls.every(([, sql]) => !/credential|migration/.test(sql))).toBe(true);
      expect(result.lines.find(line => line.label === "Session")?.used).toBe(20);
      expect(result.lines.find(line => line.label === "Today")?.value).toBe("$2.40 · 42 tokens");
    } finally {
      db.close();
    }
  });
});
