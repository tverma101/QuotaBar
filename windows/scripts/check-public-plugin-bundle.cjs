// Check staged plugin resources before packing portable archives. Never modify inputs.
const fs = require("node:fs")
const path = require("node:path")
const { checkPublicPluginBundle } = require("./public-plugin-resources.cjs")

try {
  const args = process.argv.slice(2)
  if (args.length === 1) {
    checkPublicPluginBundle(args[0])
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
    for (const candidate of candidates) checkPublicPluginBundle(candidate)
  } else {
    throw new Error("Expected bundled_plugins directory or --app bundle")
  }
} catch (error) {
  console.error(`Public plugin bundle check failed: ${error.message}. Run bun run bundle:plugins and rebuild.`)
  process.exitCode = 1
}
