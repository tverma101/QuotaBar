const fs = require("node:fs")
const path = require("node:path")
const publicPlugins = require("./public-plugins.json")

const sourceRoot = path.join(__dirname, "..", "plugins")
const restrictedPlugins = new Set(["mock", "antigravity-ide", "gemini-apps"])

function readSourceFile(id, relativePath) {
  const parts = typeof relativePath === "string" ? relativePath.split(/[/\\]/) : []
  if (parts.length === 0 || parts.some((part) => !part || part === "." || part === ".." || part.includes(":"))) {
    throw new Error(`Expected a relative resource path for ${id}`)
  }
  let location = sourceRoot
  for (const directory of [id, ...parts.slice(0, -1)]) {
    location = path.join(location, directory)
    if (!fs.lstatSync(location).isDirectory()) {
      throw new Error(`Expected a regular source directory for ${id}`)
    }
  }
  location = path.join(location, parts.at(-1))
  if (!fs.lstatSync(location).isFile()) {
    throw new Error(`Expected a regular source file for ${id}/${relativePath}`)
  }
  return fs.readFileSync(location)
}

function publicPluginFiles() {
  if (!fs.lstatSync(sourceRoot).isDirectory()) {
    throw new Error("Expected a regular source plugins directory")
  }
  const files = new Map()
  for (const id of publicPlugins) {
    if (typeof id !== "string" || !/^[a-z0-9]+(?:-[a-z0-9]+)*$/.test(id) || restrictedPlugins.has(id)) {
      throw new Error(`Invalid public plugin ID: ${id}`)
    }
    const manifestBytes = readSourceFile(id, "plugin.json")
    const manifest = JSON.parse(manifestBytes.toString("utf8"))
    if (manifest.id !== id) {
      throw new Error(`Expected public plugin manifest ID ${id}`)
    }
    const entry = readSourceFile(id, manifest.entry)
    const icon = readSourceFile(id, manifest.icon)
    const pluginEntry = id === "cursor-nightly"
      ? Buffer.concat([
          Buffer.from('globalThis.__OPENUSAGE_PLUGIN_REGISTRATION_ID__ = "cursor-nightly";\n'),
          readSourceFile("cursor", "plugin.js"),
        ])
      : entry
    for (const [name, bytes] of [["plugin.json", manifestBytes], [manifest.entry, pluginEntry], [manifest.icon, icon]]) {
      const relative = path.join(id, ...name.split(/[/\\]/))
      if (files.has(relative)) throw new Error(`Duplicate public plugin resource: ${relative}`)
      files.set(relative, bytes)
    }
  }
  return files
}

function checkPublicPluginBundle(directory, expected = publicPluginFiles()) {
  if (!fs.lstatSync(directory).isDirectory()) {
    throw new Error("Expected a regular bundled_plugins directory")
  }
  const directories = new Set()
  for (const file of expected.keys()) {
    for (let parent = path.dirname(file); parent !== "."; parent = path.dirname(parent)) {
      directories.add(parent)
    }
  }
  const remaining = new Map(expected)
  function walk(folder, relative) {
    for (const item of fs.readdirSync(folder, { withFileTypes: true })) {
      const name = path.join(relative, item.name)
      const location = path.join(folder, item.name)
      if (item.isDirectory() && directories.has(name)) {
        walk(location, name)
      } else if (item.isFile() && remaining.has(name)) {
        if (!fs.readFileSync(location).equals(remaining.get(name))) {
          throw new Error(`Stale public plugin resource: ${name}`)
        }
        remaining.delete(name)
      } else {
        throw new Error(`Unexpected bundled plugin resource: ${name}`)
      }
    }
  }
  walk(directory, "")
  if (remaining.size) throw new Error(`Missing public plugin resource: ${remaining.keys().next().value}`)
}

module.exports = { publicPluginFiles, checkPublicPluginBundle }
