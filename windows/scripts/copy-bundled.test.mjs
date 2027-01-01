import { afterEach, describe, expect, it } from "vitest"
import { execFileSync } from "node:child_process"
import { copyFileSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { fileURLToPath } from "node:url"

const script = fileURLToPath(new URL("../copy-bundled.cjs", import.meta.url))
const roots = []

function makeFixture() {
  const root = join(tmpdir(), `quotabar-copy-bundled-${process.pid}-${Math.random().toString(36).slice(2)}`)
  roots.push(root)
  const plugins = join(root, "plugins")
  const crofai = join(plugins, "crofai", "plugin.js")
  const hidden = join(plugins, "mock", "plugin.js")
  const bundled = join(root, "src-tauri", "resources", "bundled_plugins")
  for (const id of ["crofai", "mock", "antigravity-ide", "gemini-apps"]) {
    mkdirSync(join(plugins, id), { recursive: true })
  }
  writeFileSync(crofai, "fixture v1\n")
  writeFileSync(join(plugins, "crofai", "plugin.test.js"), "fixture test")
  writeFileSync(join(plugins, "crofai", "README.md"), "fixture docs")
  writeFileSync(hidden, "fixture excluded")
  copyFileSync(script, join(root, "copy-bundled.cjs"))
  const run = () => execFileSync(process.execPath, [join(root, "copy-bundled.cjs")], { cwd: root, stdio: "pipe" })
  return { root, crofai, bundled, run }
}

afterEach(() => {
  while (roots.length) rmSync(roots.pop(), { recursive: true, force: true })
})

describe("bundled plugin sync", () => {
  it("stages a clean, filtered bundle and removes stale files", () => {
    const { bundled, run } = makeFixture()
    mkdirSync(bundled, { recursive: true })
    writeFileSync(join(bundled, "stale.js"), "fixture stale")
    run()
    expect(readFileSync(join(bundled, "crofai", "plugin.js"), "utf8")).toBe("fixture v1\n")
    expect(existsSync(join(bundled, "stale.js"))).toBe(false)
    expect(existsSync(join(bundled, "mock"))).toBe(false)
    expect(existsSync(join(bundled, "antigravity-ide"))).toBe(false)
    expect(existsSync(join(bundled, "gemini-apps"))).toBe(false)
    expect(existsSync(join(bundled, "crofai", "plugin.test.js"))).toBe(false)
    expect(existsSync(join(bundled, "crofai", "README.md"))).toBe(false)
  })

  it("updates changed source bytes and creates a missing output", () => {
    const { crofai, bundled, run } = makeFixture()
    writeFileSync(crofai, "fixture v2\n")
    run()
    expect(readFileSync(join(bundled, "crofai", "plugin.js"), "utf8")).toBe("fixture v2\n")
    rmSync(join(bundled, "crofai"), { recursive: true, force: true })
    run()
    expect(readFileSync(join(bundled, "crofai", "plugin.js"), "utf8")).toBe("fixture v2\n")
  })
})
