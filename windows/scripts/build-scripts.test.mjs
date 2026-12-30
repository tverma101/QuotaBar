import { mkdtempSync, mkdirSync, readFileSync, rmSync, statSync, utimesSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { createRequire } from "node:module"
import { afterEach, describe, expect, it } from "vitest"

const require = createRequire(import.meta.url)
const { syncDir, writeIfChanged } = require("../copy-bundled.cjs")
const { sidecarBuildDirToClear } = require("./prepare-cli-sidecar.cjs")

const created = []
afterEach(() => {
  while (created.length) rmSync(created.pop(), { recursive: true, force: true })
})

describe("build scripts", () => {
  it("keeps unchanged file mtimes and prunes stale files during incremental plugin sync", () => {
    const dir = mkdtempSync(join(tmpdir(), "quotabar-sync-"))
    created.push(dir)
    const src = join(dir, "src")
    const dst = join(dir, "dst")
    mkdirSync(src, { recursive: true })
    writeFileSync(join(src, "plugin.js"), "console.log('v1')\n")
    writeFileSync(join(src, "plugin.test.js"), "test()\n")
    writeFileSync(join(src, "README.md"), "# doc\n")

    expect(syncDir(src, dst)).toBe(1)
    expect(readFileSync(join(dst, "plugin.js"), "utf8")).toBe("console.log('v1')\n")

    const oldTime = new Date(2025, 0, 1)
    utimesSync(join(dst, "plugin.js"), oldTime, oldTime)
    writeFileSync(join(dst, "stale.js"), "old\n")

    // Re-syncing keeps the unchanged file's mtime intact while removing stale artifacts.
    expect(syncDir(src, dst)).toBe(1)
    expect(statSync(join(dst, "plugin.js")).mtimeMs).toBe(oldTime.getTime())
    expect(() => statSync(join(dst, "stale.js"))).toThrow()
    expect(writeIfChanged(join(dst, "plugin.js"), Buffer.from("console.log('v1')\n"))).toBe(false)
    expect(writeIfChanged(join(dst, "plugin.js"), Buffer.from("console.log('v2')\n"))).toBe(true)
  })

  it("clears only Cargo's Unix build/quotabar-cli folder and never Windows or unrelated paths", () => {
    expect(
      sidecarBuildDirToClear(
        "/repo/windows/target/release/build/quotabar-cli/d8ebf6b0f96ceaa3/out",
        "x86_64-unknown-linux-gnu",
      ),
    ).toBe("/repo/windows/target/release/build/quotabar-cli")

    // Classic Cargo layout (`build/quotabar-cli-<hash>/out`) does not collide and is left untouched.
    expect(
      sidecarBuildDirToClear(
        "/repo/windows/target/release/build/quotabar-cli-d8ebf6b0f96ceaa3/out",
        "x86_64-unknown-linux-gnu",
      ),
    ).toBeNull()

    // Windows copies an `.exe` and does not collide with the directory.
    expect(
      sidecarBuildDirToClear(
        "C:\\repo\\windows\\target\\release\\build\\quotabar-cli\\d8ebf6b0\\out",
        "x86_64-pc-windows-msvc",
      ),
    ).toBeNull()

    // Guard against unexpected directory names.
    expect(
      sidecarBuildDirToClear("/repo/windows/target/release/deps/quotabar-cli/hash/out", "aarch64-apple-darwin"),
    ).toBeNull()
  })
})
