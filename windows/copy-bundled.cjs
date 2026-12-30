const { lstatSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } = require("fs")
const { dirname, join } = require("path")

const root = __dirname
// These providers have no supported public data source. Always exclude them.
const exclude = new Set(["mock", "antigravity-ide", "gemini-apps"])
const srcDir = join(root, "plugins")
const dstDir = join(root, "src-tauri", "resources", "bundled_plugins")

function writeIfChanged(filePath, next) {
  try {
    const prev = readFileSync(filePath)
    if (prev.equals(next)) return false
  } catch {
    // Destination does not exist yet.
  }
  mkdirSync(dirname(filePath), { recursive: true })
  writeFileSync(filePath, next)
  return true
}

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

function shouldInclude(name) {
  return !name.endsWith(".test.js") && name !== "test-helpers.js" && !name.endsWith(".md")
}

function syncDir(src, dst) {
  mkdirSync(dst, { recursive: true })
  const entries = readdirSync(src, { withFileTypes: true })
  const keep = new Set()
  let updated = 0
  for (const entry of entries) {
    if (!shouldInclude(entry.name)) continue
    keep.add(entry.name)
    const srcPath = join(src, entry.name)
    const dstPath = join(dst, entry.name)
    if (entry.isDirectory()) {
      updated += syncDir(srcPath, dstPath)
    } else if (entry.isFile()) {
      if (writeIfChanged(dstPath, readFileSync(srcPath))) updated += 1
    }
  }
  for (const existing of readdirSync(dst, { withFileTypes: true })) {
    if (!keep.has(existing.name)) {
      rmSync(join(dst, existing.name), { recursive: true, force: true })
      updated += 1
    }
  }
  return updated
}

function bundlePlugins() {
  const plugins = readdirSync(srcDir, { withFileTypes: true })
    .filter((d) => d.isDirectory() && !exclude.has(d.name))
    .map((d) => d.name)

  buildCursorNightlyPlugin()

  mkdirSync(dstDir, { recursive: true })
  const keepPlugins = new Set(plugins)
  let updated = 0
  for (const existing of readdirSync(dstDir, { withFileTypes: true })) {
    if (!keepPlugins.has(existing.name)) {
      rmSync(join(dstDir, existing.name), { recursive: true, force: true })
      updated += 1
    }
  }
  for (const id of plugins) {
    updated += syncDir(join(srcDir, id), join(dstDir, id))
  }
  console.log(`Bundled ${plugins.length} plugins (${updated} updated): ${plugins.join(", ")}`)
}

if (require.main === module) {
  bundlePlugins()
}

module.exports = { bundlePlugins, syncDir, writeIfChanged }
