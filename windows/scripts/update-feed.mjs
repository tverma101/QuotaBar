// Writes QuotaBar's Windows update feed for a release or a tested installer on update-feed.
//
// The Tauri updater in installed apps reads this feed from the `update-feed` branch, downloads the
// installer from QuotaBar's GitHub repository, and verifies it with the embedded public key.
//
// Usage:
//   node scripts/update-feed.mjs --tag v0.7.3 --repo owner/name --signature-file QuotaBar_0.7.3_x64-setup.exe.sig \
//     --out latest.json [--current latest.json] [--pub-date 2026-11-26T00:00:00Z]

import { readFileSync, writeFileSync, existsSync } from "node:fs"
import { pathToFileURL } from "node:url"

const TAG_PATTERN = /^v(\d+)\.(\d+)\.(\d+)(?:-beta\.(\d+))?$/
const REPO_PATTERN = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/
const UPDATE_VERSION_PATTERN = /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)-beta\.([1-9]\d*)$/
const COMMIT_PATTERN = /^[0-9a-f]{40}$/
export const quickInstallerPath = "windows/quick-update/QuotaBar-x64-setup.exe"

export function checkUpdateVersion(version, currentFeed) {
  const match = typeof version === "string" && UPDATE_VERSION_PATTERN.exec(version)
  if (!match || match[0] !== version || match.slice(1).some((part) => !Number.isSafeInteger(Number(part)))) {
    throw new Error("Enter an approved beta version such as 0.7.10-beta.7")
  }
  if (!shouldReplace(currentFeed, { version })) {
    throw new Error(`Update ${version} must be newer than the feed version ${currentFeed.version}`)
  }
}

/** Compares two semver strings, including prerelease identifiers. */
export function compareVersions(a, b) {
  const parse = (value) => {
    const match = /^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?$/.exec(String(value))
    if (!match) throw new Error(`Not a semantic version: ${value}`)
    return { core: match.slice(1, 4).map(Number), pre: match[4] ? match[4].split(".") : [] }
  }
  const left = parse(a)
  const right = parse(b)
  for (let i = 0; i < 3; i++) {
    if (left.core[i] !== right.core[i]) return left.core[i] < right.core[i] ? -1 : 1
  }
  if (!left.pre.length || !right.pre.length) {
    if (left.pre.length === right.pre.length) return 0
    return left.pre.length ? -1 : 1 // a release outranks its prereleases
  }
  for (let i = 0; i < Math.max(left.pre.length, right.pre.length); i++) {
    const l = left.pre[i]
    const r = right.pre[i]
    if (l === undefined) return -1
    if (r === undefined) return 1
    if (l === r) continue
    const ln = /^\d+$/.test(l)
    const rn = /^\d+$/.test(r)
    if (ln && rn) return Number(l) < Number(r) ? -1 : 1
    if (ln !== rn) return ln ? -1 : 1
    return l < r ? -1 : 1
  }
  return 0
}

export function installerName(version) {
  return `QuotaBar_${version}_x64-setup.exe`
}

/** Builds the same Tauri v2 updater manifest for both delivery paths. */
export function buildFeed({ tag, repo, signature, pubDate, artifactCommit, sourceCommit }) {
  if (!TAG_PATTERN.test(tag)) throw new Error(`Release tag must look like v1.2.3 or v1.2.3-beta.4: ${tag}`)
  if (!REPO_PATTERN.test(repo)) throw new Error(`Repository must be owner/name: ${repo}`)
  const trimmed = String(signature ?? "").trim()
  if (!/^[A-Za-z0-9+/=]{40,}$/.test(trimmed)) throw new Error("Installer signature is missing or malformed")
  const version = tag.slice(1)
  const releaseUrl = `https://github.com/${repo}/releases/tag/${tag}`
  let notes = `QuotaBar ${version}. Release notes: ${releaseUrl}`
  let url = `https://github.com/${repo}/releases/download/${tag}/${installerName(version)}`
  if (artifactCommit !== undefined || sourceCommit !== undefined) {
    checkUpdateVersion(version, null)
    if (!COMMIT_PATTERN.test(artifactCommit) || !COMMIT_PATTERN.test(sourceCommit)) {
      throw new Error("Quick updates require full installer and source commit IDs")
    }
    notes = `QuotaBar ${version}. Source: https://github.com/${repo}/commit/${sourceCommit}`
    url = `https://raw.githubusercontent.com/${repo}/${artifactCommit}/${quickInstallerPath}`
  }
  return {
    version,
    notes,
    pub_date: pubDate,
    platforms: {
      "windows-x86_64": {
        signature: trimmed,
        url,
      },
    },
  }
}

/** The feed only moves forward, so re-running an older release can never downgrade installs. */
export function shouldReplace(currentFeed, nextFeed) {
  if (!currentFeed) return true
  return compareVersions(nextFeed.version, currentFeed.version) > 0
}

function parseArgs(argv) {
  const args = {}
  for (let i = 0; i < argv.length; i += 2) {
    const key = argv[i]
    if (!key.startsWith("--") || argv[i + 1] === undefined) throw new Error(`Unexpected argument: ${key}`)
    args[key.slice(2)] = argv[i + 1]
  }
  return args
}

function main() {
  const args = parseArgs(process.argv.slice(2))
  const quickUpdate = args["check-update-version"] !== undefined || args["artifact-commit"] !== undefined
  const current = quickUpdate || (args.current && existsSync(args.current))
    ? JSON.parse(readFileSync(args.current, "utf8"))
    : null
  if (quickUpdate && typeof current?.version !== "string") throw new Error("Current update feed is missing a version")
  if (args["check-update-version"] !== undefined) {
    checkUpdateVersion(args["check-update-version"], current)
    return
  }
  for (const required of ["tag", "repo", "signature-file", "out"]) {
    if (!args[required]) throw new Error(`Missing --${required}`)
  }
  const next = buildFeed({
    tag: args.tag,
    repo: args.repo,
    signature: readFileSync(args["signature-file"], "utf8"),
    pubDate: args["pub-date"] ?? new Date().toISOString().replace(/\.\d{3}Z$/, "Z"),
    artifactCommit: args["artifact-commit"],
    sourceCommit: args["source-commit"],
  })
  if (args["artifact-commit"] !== undefined) checkUpdateVersion(next.version, current)
  if (!shouldReplace(current, next)) {
    console.log(`Feed already offers ${current.version}; not replacing it with ${next.version}.`)
    process.exitCode = 0
    return
  }
  writeFileSync(args.out, JSON.stringify(next, null, 2) + "\n")
  console.log(`Wrote ${args.out} for ${next.version}`)
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  try {
    main()
  } catch (error) {
    console.error(String(error?.message ?? error))
    process.exit(1)
  }
}
