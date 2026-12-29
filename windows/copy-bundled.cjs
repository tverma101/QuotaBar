const { cpSync, lstatSync, readFileSync, readdirSync, rmSync, writeFileSync } = require("fs")
const { join } = require("path")

const root = __dirname
// These providers have no supported public data source. Always exclude them.
const exclude = new Set(["mock", "antigravity-ide", "gemini-apps"])
const srcDir = join(root, "plugins")
const dstDir = join(root, "src-tauri", "resources", "bundled_plugins")

function assertDirectory(path) {
  if (!lstatSync(path).isDirectory()) {
    throw new Error("Cursor Nightly generation requires ordinary plugin directories")
  }
}

function ordinaryFile(path, allowMissing = false) {
  let stat
  try {
    stat = lstatSync(path)
  } catch (error) {
    if (allowMissing && error.code === "ENOENT") return false
    throw error
  }
  if (!stat.isFile() || stat.nlink > 1) {
    throw new Error("Cursor Nightly generation requires ordinary, unlinked plugin files")
  }
  return true
}

function buildCursorNightlyPlugin() {
  const cursorDir = join(srcDir, "cursor")
  const nightlyDir = join(srcDir, "cursor-nightly")
  // Do not follow links when regenerating a tracked build input.
  for (const directory of [srcDir, cursorDir, nightlyDir]) assertDirectory(directory)
  const cursorPath = join(cursorDir, "plugin.js")
  const nightlyPath = join(nightlyDir, "plugin.js")
  ordinaryFile(cursorPath)
  const exists = ordinaryFile(nightlyPath, true)
  const cursorJs = readFileSync(cursorPath, "utf8")
  const next = Buffer.from(
    `globalThis.__OPENUSAGE_PLUGIN_REGISTRATION_ID__ = "cursor-nightly";\n${cursorJs}`,
    "utf8",
  )
  // Cargo watches the entire plugins directory. An identical rewrite would
  // needlessly invalidate the CLI build script and its cached artifacts.
  if (exists && readFileSync(nightlyPath).equals(next)) return
  writeFileSync(nightlyPath, next, { flag: exists ? "w" : "wx" })
}

buildCursorNightlyPlugin()

rmSync(dstDir, { recursive: true, force: true })

const plugins = readdirSync(srcDir, { withFileTypes: true })
  .filter((d) => d.isDirectory() && !exclude.has(d.name))
  .map((d) => d.name)

for (const id of plugins) {
  cpSync(join(srcDir, id), join(dstDir, id), {
    recursive: true,
    filter: (src) => {
      if (src.endsWith(".test.js") || src.endsWith("test-helpers.js") || src.endsWith(".md")) {
        return false
      }
      return true
    },
  })
}

console.log(`Bundled ${plugins.length} plugins: ${plugins.join(", ")}`)
