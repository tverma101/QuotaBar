import { execFileSync } from "node:child_process"
import { copyFileSync, existsSync, linkSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, symlinkSync, utimesSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { dirname, join } from "node:path"
import { fileURLToPath } from "node:url"
import { afterEach, describe, expect, it } from "vitest"

const script = fileURLToPath(new URL("../copy-bundled.cjs", import.meta.url))
const prefix = 'globalThis.__OPENUSAGE_PLUGIN_REGISTRATION_ID__ = "cursor-nightly";\n'
const oldTime = new Date("2025-01-01T00:00:00Z")
const roots = []

function fixture() {
  const root = mkdtempSync(join(tmpdir(), "quotabar-nightly-build-"))
  roots.push(root)
  const plugins = join(root, "plugins")
  const cursor = join(plugins, "cursor", "plugin.js")
  const nightly = join(plugins, "cursor-nightly", "plugin.js")
  const bundled = join(root, "src-tauri", "resources", "bundled_plugins")
  for (const id of ["cursor", "cursor-nightly", "mock", "antigravity-ide", "gemini-apps"]) {
    mkdirSync(join(plugins, id), { recursive: true })
  }
  writeFileSync(cursor, "fixture v1\n")
  writeFileSync(nightly, prefix + "fixture v1\n")
  writeFileSync(join(plugins, "cursor-nightly", "plugin.test.js"), "fixture test")
  writeFileSync(join(plugins, "mock", "plugin.js"), "fixture excluded")
  copyFileSync(script, join(root, "copy-bundled.cjs"))
  const run = () => execFileSync(process.execPath, [join(root, "copy-bundled.cjs")], { cwd: root, stdio: "pipe" })
  return { root, cursor, nightly, bundled, run }
}

afterEach(() => {
  while (roots.length) rmSync(roots.pop(), { recursive: true, force: true })
})

describe("generated Cursor Nightly build input", () => {
  it("keeps unchanged source mtimes but still stages a clean, filtered bundle", () => {
    const { nightly, bundled, run } = fixture()
    utimesSync(nightly, oldTime, oldTime)
    mkdirSync(bundled, { recursive: true })
    writeFileSync(join(bundled, "stale.js"), "fixture stale")
    run()
    expect(statSync(nightly).mtimeMs).toBe(oldTime.getTime())
    expect(readFileSync(join(bundled, "cursor-nightly", "plugin.js"), "utf8")).toBe(prefix + "fixture v1\n")
    expect(existsSync(join(bundled, "stale.js"))).toBe(false)
    expect(existsSync(join(bundled, "mock"))).toBe(false)
    expect(existsSync(join(bundled, "cursor-nightly", "plugin.test.js"))).toBe(false)
    run()
    expect(statSync(nightly).mtimeMs).toBe(oldTime.getTime())
  })

  it("regenerates changed source bytes and creates a missing output", () => {
    const { cursor, nightly, bundled, run } = fixture()
    utimesSync(nightly, oldTime, oldTime)
    writeFileSync(cursor, "fixture v2\n")
    run()
    expect(statSync(nightly).mtimeMs).not.toBe(oldTime.getTime())
    expect(readFileSync(nightly, "utf8")).toBe(prefix + "fixture v2\n")
    expect(readFileSync(join(bundled, "cursor-nightly", "plugin.js"), "utf8")).toBe(prefix + "fixture v2\n")
    rmSync(nightly)
    run()
    expect(readFileSync(nightly, "utf8")).toBe(prefix + "fixture v2\n")
  })

  it("rejects non-file or hard-linked generated inputs without modifying their targets", () => {
    const { root, nightly, run } = fixture()
    const foreign = join(root, "fixture-foreign.txt")
    writeFileSync(foreign, "fixture untouched")
    rmSync(nightly)
    linkSync(foreign, nightly)
    expect(run).toThrow()
    expect(readFileSync(foreign, "utf8")).toBe("fixture untouched")
    rmSync(nightly)
    mkdirSync(nightly)
    expect(run).toThrow()
  })

  it("rejects a linked generated plugin directory", () => {
    const { root, nightly, run } = fixture()
    const foreignDir = join(root, "fixture-foreign")
    mkdirSync(foreignDir)
    const foreign = join(foreignDir, "plugin.js")
    writeFileSync(foreign, "fixture untouched")
    rmSync(dirname(nightly), { recursive: true })
    symlinkSync(foreignDir, dirname(nightly), "junction")
    expect(run).toThrow()
    expect(readFileSync(foreign, "utf8")).toBe("fixture untouched")
  })

  it.skipIf(process.platform === "win32")("rejects linked source and output files without touching their targets", () => {
    const { root, cursor, nightly, run } = fixture()
    const foreign = join(root, "fixture-foreign.txt")
    writeFileSync(foreign, "fixture untouched")
    rmSync(nightly)
    symlinkSync(foreign, nightly)
    expect(run).toThrow()
    expect(readFileSync(foreign, "utf8")).toBe("fixture untouched")
    rmSync(nightly)
    rmSync(cursor)
    symlinkSync(foreign, cursor)
    expect(run).toThrow()
    expect(existsSync(nightly)).toBe(false)
  })
})
