// Check staged plugin resources before packing portable archives. Never modify inputs.
const fs = require("node:fs")
const path = require("node:path")
const restricted = new Set(["antigravity-ide", "gemini-apps"])
const allowedGoogle = new Set(["antigravity", "antigravity-cli"])
const sourceRoot = path.join(__dirname, "..", "plugins")

// Match the normal bundler's exclusions. Compare complete packaged file trees, so an
// older otherwise-allowed plugin cannot carry removed private transport or stale assets.
function filesUnder(directory, excludeSourceOnly) {
  const files = new Map()
  function walk(folder, relative) {
    for (const item of fs.readdirSync(folder, { withFileTypes: true })) {
      const fullPath = path.join(folder, item.name)
      const key = path.join(relative, item.name)
      if (excludeSourceOnly && (fullPath.endsWith(".test.js") ||
          fullPath.endsWith("test-helpers.js") || fullPath.endsWith(".md"))) continue
      if (item.isSymbolicLink()) throw new Error("Unexpected symlink in Google plugin resources")
      if (item.isDirectory()) walk(fullPath, key)
      else if (item.isFile()) files.set(key, fullPath)
      else throw new Error("Unexpected non-file plugin resource")
    }
  }
  walk(directory, "")
  return files
}

function checkAllowedGooglePlugin(directory, manifestId, directoryName) {
  const id = manifestId.toLowerCase()
  if (manifestId !== id || directoryName !== id) {
    throw new Error("Unexpected Google plugin name; rebuild public plugin resources")
  }
  const expected = filesUnder(path.join(sourceRoot, id), true)
  const actual = filesUnder(directory, false)
  if (expected.size !== actual.size) {
    throw new Error("Stale allowed Google plugin resources; rebuild from this checkout")
  }
  for (const [key, file] of expected) {
    if (!actual.has(key) || !fs.readFileSync(file).equals(fs.readFileSync(actual.get(key)))) {
      throw new Error("Stale allowed Google plugin resources; rebuild from this checkout")
    }
  }
}

function checkPluginTree(directory) {
  for (const item of fs.readdirSync(directory, { withFileTypes: true })) {
    if (item.isSymbolicLink()) throw new Error("Unexpected symlink in bundled plugin resources")
    if (item.isDirectory()) checkPluginTree(path.join(directory, item.name))
  }
}

function checkBundle(directory) {
  const metadata = fs.lstatSync(directory)
  if (!metadata.isDirectory() || metadata.isSymbolicLink()) {
    throw new Error("Expected a regular bundled_plugins directory")
  }
  for (const item of fs.readdirSync(directory, { withFileTypes: true })) {
    if (restricted.has(item.name.toLowerCase())) {
      throw new Error("Restricted Google-only plugin is present; rebuild public plugin resources")
    }
    if (item.isSymbolicLink()) throw new Error("Unexpected symlink in bundled plugin resources")
    if (!item.isDirectory()) continue
    checkPluginTree(path.join(directory, item.name))
    const manifestPath = path.join(directory, item.name, "plugin.json")
    const manifestMetadata = fs.lstatSync(manifestPath)
    if (!manifestMetadata.isFile() || manifestMetadata.isSymbolicLink()) {
      throw new Error("Expected regular plugin manifest")
    }
    const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8"))
    if (typeof manifest.id !== "string" || restricted.has(manifest.id.toLowerCase())) {
      throw new Error("Invalid or restricted plugin manifest; rebuild public plugin resources")
    }
    if (allowedGoogle.has(manifest.id.toLowerCase()) || allowedGoogle.has(item.name.toLowerCase())) {
      if (!allowedGoogle.has(manifest.id.toLowerCase())) {
        throw new Error("Unexpected Google plugin manifest; rebuild public plugin resources")
      }
      checkAllowedGooglePlugin(path.join(directory, item.name), manifest.id, item.name)
    }
  }
}

try {
  const args = process.argv.slice(2)
  if (args.length === 1) {
    checkBundle(args[0])
  } else if (args.length === 2 && args[0] === "--app") {
    const resourceRoot = path.join(args[1], "Contents", "Resources")
    const candidates = [
      path.join(resourceRoot, "resources", "bundled_plugins"),
      path.join(resourceRoot, "bundled_plugins"),
    ].filter((candidate) => {
      try {
        fs.lstatSync(candidate)
        return true
      } catch (error) {
        if (error.code === "ENOENT") return false
        throw error
      }
    })
    if (candidates.length === 0) throw new Error("Missing bundled plugin resources")
    for (const candidate of candidates) checkBundle(candidate)
  } else {
    throw new Error("Expected bundled_plugins directory or --app bundle")
  }
} catch (error) {
  console.error(`Public plugin bundle check failed: ${error.message}. Run bun run bundle:plugins and rebuild.`)
  process.exitCode = 1
}
