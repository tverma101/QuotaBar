const { mkdirSync, rmSync, writeFileSync } = require("node:fs")
const { dirname, join } = require("node:path")
const { publicPluginFiles, checkPublicPluginBundle } = require("./scripts/public-plugin-resources.cjs")

const root = __dirname
const dstDir = join(root, "src-tauri", "resources", "bundled_plugins")
const files = publicPluginFiles()

try {
  checkPublicPluginBundle(dstDir, files)
  console.log("Bundled plugins are up to date.")
  process.exit(0)
} catch {
  // This build-owned directory can contain stale resources from a previous build.
}

rmSync(dstDir, { recursive: true, force: true })
for (const [relative, bytes] of files) {
  const destination = join(dstDir, relative)
  mkdirSync(dirname(destination), { recursive: true })
  writeFileSync(destination, bytes)
}

checkPublicPluginBundle(dstDir, files)
console.log(`Bundled ${files.size} public plugin resources.`)
