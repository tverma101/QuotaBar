#!/usr/bin/env node
// Captures the legacy Windows plugin output for one provider fixture case so it can be
// checked in as the information-only oracle (legacyExpected). Needs Node 22+ for node:sqlite.
// This is a developer tool, not a CI gate: the Rust fixture harness compares against the
// checked-in file, so CI never needs Node or QuickJS for the comparison.
//
// Usage: node script/capture_provider_fixture_legacy.mjs fixtures/providers/hermes [--plugin <dir>] [--stdout]
// Shared provider plugins no longer ship under windows/plugins, so pass --plugin with a copy of
// the legacy plugin directory when capturing an oracle.

import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import vm from "node:vm";
import { fileURLToPath } from "node:url";
import { DatabaseSync } from "node:sqlite";

const args = process.argv.slice(2);
let manifestArg;
let pluginArg;
const stdoutOnly = args.includes("--stdout");
for (let index = 0; index < args.length; index += 1) {
  if (args[index] === "--plugin") {
    pluginArg = args[index + 1];
    index += 1;
  } else if (!args[index].startsWith("--")) {
    manifestArg = args[index];
  }
}
if (!manifestArg || args.includes("--plugin") && !pluginArg) {
  console.error("Usage: capture_provider_fixture_legacy.mjs <case-directory> [--plugin <dir>] [--stdout]");
  process.exit(2);
}
const caseDir = path.resolve(manifestArg);
const manifest = JSON.parse(fs.readFileSync(path.join(caseDir, "fixture.json"), "utf8"));
if (manifest.provider !== "hermes") {
  console.error(`No legacy capture adapter for provider ${manifest.provider}; only hermes is supported.`);
  process.exit(2);
}
if (manifest.schemaVersion !== 1 || !Array.isArray(manifest.inputs)) {
  console.error("Unsupported fixture manifest.");
  process.exit(2);
}

function safeTarget(target) {
  if (typeof target !== "string" || target === "" || path.isAbsolute(target) ||
      target.split(/[\\/]/).includes("..")) {
    throw new Error(`unsafe fixture target: ${target}`);
  }
  return target;
}

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const home = fs.mkdtempSync(path.join(os.tmpdir(), "quotabar-fixture-legacy-"));
try {
  for (const input of manifest.inputs) {
    const target = path.join(home, safeTarget(input.target));
    fs.mkdirSync(path.dirname(target), { recursive: true });
    if (input.kind === "sqlite-sql") {
      const sql = input.sql ?? fs.readFileSync(path.join(caseDir, input.source), "utf8");
      const db = new DatabaseSync(target);
      db.exec(sql);
      db.close();
    } else if (input.kind === "write-text") {
      fs.writeFileSync(target, input.text);
    } else if (input.kind === "truncate") {
      fs.truncateSync(target, input.bytes);
    } else if (input.kind === "remove") {
      fs.rmSync(target, { force: true });
    } else {
      throw new Error(`unsupported fixture input kind: ${input.kind}`);
    }
  }

  const pluginDir = pluginArg
    ? path.resolve(pluginArg)
    : path.join(repoRoot, "windows", "plugins", manifest.provider);
  const pluginSourcePath = path.join(pluginDir, "plugin.js");
  if (!fs.existsSync(pluginSourcePath)) {
    console.error(
      `Legacy plugin script not found at ${pluginSourcePath}. Shared provider plugins were retired from windows/plugins; pass --plugin <directory containing plugin.js> to point at a copy of the old plugin.`
    );
    process.exit(2);
  }
  const pluginSource = fs.readFileSync(pluginSourcePath, "utf8");
  const readOnlyDatabases = new Map();
  const openDatabase = file => {
    if (!readOnlyDatabases.has(file)) {
      readOnlyDatabases.set(file, new DatabaseSync(file, { readOnly: true }));
    }
    return readOnlyDatabases.get(file);
  };
  const ctx = {
    nowIso: new Date(manifest.now * 1000).toISOString(),
    app: {
      version: "fixture",
      platform: "win32",
      appDataDir: home,
      pluginDataDir: home,
    },
    account: null,
    host: {
      env: { get: name => name === manifest.homeEnv ? home : null },
      fs: { exists: file => fs.existsSync(file) },
      sqlite: {
        query: (file, sql) => JSON.stringify(openDatabase(file).prepare(sql).all()),
        // The fixture checks output semantics, not memoization, so the legacy
        // plugin always runs its SQL pass and never reuses a saved history value.
        stamp: () => "fixture",
        memoGet: () => "",
        memoSet: () => {},
      },
      usageDaily: { ingest: () => {} },
      log: {
        trace: () => {},
        debug: () => {},
        info: () => {},
        warn: (...parts) => console.error("[legacy]", ...parts),
        error: (...parts) => console.error("[legacy]", ...parts),
      },
    },
    line: {
      text: opts => ({ type: "text", ...opts }),
      progress: opts => ({ type: "progress", ...opts }),
      badge: opts => ({ type: "badge", ...opts }),
      barChart: opts => ({ type: "barChart", ...opts }),
    },
  };
  const sandbox = {
    console,
    JSON,
    Math,
    Date,
    Map,
    Set,
    Number,
    String,
    Array,
    Object,
    Error,
    RegExp,
    encodeURIComponent,
    decodeURIComponent,
  };
  sandbox.globalThis = sandbox;
  vm.runInNewContext(pluginSource, sandbox, { filename: pluginSourcePath });
  const plugin = sandbox.__openusage_plugin;
  if (!plugin || typeof plugin.probe !== "function") {
    throw new Error(`legacy plugin ${manifest.provider} did not register probe()`);
  }
  let result;
  try {
    result = plugin.probe(ctx);
  } catch (error) {
    result = {
      lines: [{ type: "badge", label: "Error", text: String(error), color: null, subtitle: null }],
    };
  }
  const output = {
    providerId: manifest.provider,
    displayName: manifest.displayName,
    plan: null,
    warning: null,
    lines: result.lines ?? [],
    iconUrl: "<icon>",
  };
  const text = JSON.stringify(output, null, 2) + "\n";
  if (stdoutOnly) {
    process.stdout.write(text);
  } else {
    const expectedFile = manifest.legacyExpected;
    if (typeof expectedFile !== "string") {
      throw new Error("fixture manifest has no legacyExpected field");
    }
    const destination = path.join(caseDir, expectedFile);
    fs.mkdirSync(path.dirname(destination), { recursive: true });
    fs.writeFileSync(destination, text);
    console.error(`Wrote ${path.relative(repoRoot, destination)}`);
  }
} finally {
  fs.rmSync(home, { recursive: true, force: true });
}
