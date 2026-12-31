import { invoke, isTauri } from "@tauri-apps/api/core"
import catalogJson from "../../../Rust/quotabar-engine/src/customization/customization_catalog.json"
import { metricId } from "@/lib/metric-id"

export const SHARED_CUSTOMIZATION_CATALOG = catalogJson
export const SHARED_MAX_PINS_PER_PROVIDER: number = catalogJson.maxPinsPerProvider
export const SHARED_DEFAULT_ENABLED_PROVIDERS: readonly string[] = catalogJson.defaults.enabledProviderIDs
export const SHARED_PROVIDER_ORDER_HEAD: readonly string[] = catalogJson.defaults.providerOrderHead
export const SHARED_RETIRED_METRIC_KEYS: ReadonlySet<string> = new Set(catalogJson.retired.metricIDs)

type CatalogProvider = (typeof catalogJson.providers)[number] & {
  windowsId?: string
}

const CATALOG_PROVIDER_BY_ID: ReadonlyMap<string, CatalogProvider> = new Map(
  (catalogJson.providers as readonly CatalogProvider[]).map((provider) => [provider.id, provider]),
)

const PROVIDER_ALIASES: ReadonlyMap<string, string> = new Map([
  ...Object.entries(catalogJson.retired.providerAliases as Record<string, string>),
  ...(catalogJson.providers as readonly CatalogProvider[])
    .filter((provider): provider is CatalogProvider & { windowsId: string } => typeof provider.windowsId === "string")
    .map((provider): [string, string] => [provider.windowsId, provider.id]),
])

const DEFAULT_METRIC_KEY_SET: ReadonlySet<string> = new Set(catalogJson.defaults.metricIDs)

/**
 * Resolve a Windows or legacy provider ID (e.g. `"opencode-go"`, `"antigravity-cli"`, `"windsurf"`)
 * to its canonical cross-platform catalog ID (`"opencode"`, `"antigravity"`, `"devin"`).
 */
export function canonicalProviderId(id: string): string {
  return PROVIDER_ALIASES.get(id) ?? id
}

/**
 * Map a canonical catalog provider ID (e.g. `"opencode"`) to its Windows plugin ID (`"opencode-go"`).
 */
export function windowsProviderId(canonicalId: string): string {
  return CATALOG_PROVIDER_BY_ID.get(canonicalId)?.windowsId ?? canonicalId
}

/**
 * Curated default visible labels for a provider on Windows, derived directly from the shared
 * customization catalog (`customization_catalog.json`).
 *
 * - Labels defined in the catalog for `baseProviderId` are included iff `"{canonicalId}.{key}"`
 *   appears in `defaults.metricIDs`.
 * - Labels not present in the catalog (e.g. provider-specific or runtime-only lines) stay visible
 *   so unknown lines are never hidden unexpectedly.
 */
export function defaultVisibleLabelsForProvider(
  baseProviderId: string,
  availableLabels: readonly string[],
): string[] {
  const canonicalId = canonicalProviderId(baseProviderId)
  const provider = CATALOG_PROVIDER_BY_ID.get(canonicalId)
  if (!provider) return [...availableLabels]

  const knownLabels = new Map<string, string>()
  for (const metric of provider.metrics) {
    knownLabels.set(metric.label.toLowerCase(), `${canonicalId}.${metric.key}`)
  }

  const filtered = availableLabels.filter((label) => {
    const key = knownLabels.get(label.toLowerCase())
    if (!key) return true
    return DEFAULT_METRIC_KEY_SET.has(key)
  })
  return filtered.length > 0 ? filtered : [...availableLabels]
}

/**
 * Default tray pins mapped from the shared customization catalog (`defaults.pinnedMetricIDs`)
 * into Windows `provider::Label` metric IDs.
 */
export function sharedDefaultPinnedMetricIds(): string[] {
  const out: string[] = []
  for (const canonicalId of catalogJson.defaults.pinnedMetricIDs) {
    const dot = canonicalId.indexOf(".")
    if (dot <= 0) continue
    const providerId = canonicalId.slice(0, dot)
    const metricKey = canonicalId.slice(dot + 1)
    const provider = CATALOG_PROVIDER_BY_ID.get(providerId)
    const metric = provider?.metrics.find((entry) => entry.key === metricKey)
    if (!metric) continue
    out.push(metricId(windowsProviderId(providerId), metric.label))
  }
  return out
}

const RETIRED_METRIC_LABELS_BY_PROVIDER: ReadonlyMap<string, ReadonlySet<string>> = new Map(
  Object.entries(
    (catalogJson.retired as { metricLabels?: Record<string, string[]> }).metricLabels ?? {},
  ).map(([providerId, labels]) => [
    providerId,
    new Set(labels.map((label) => label.trim().toLowerCase())),
  ]),
)

/**
 * Retired Windows metric labels derived directly from the shared catalog (`retired.metricIDs`
 * and `retired.metricLabels`). Only explicitly retired entries may ever be pruned; unknown or
 * dormant metrics are preserved.
 */
export function isRetiredWindowsMetricId(pluginId: string, lineLabel: string): boolean {
  const baseId = pluginId.includes(":") ? pluginId.slice(0, pluginId.indexOf(":")) : pluginId
  const canonicalBase = canonicalProviderId(baseId)
  if (
    SHARED_RETIRED_METRIC_KEYS.has(`${pluginId}.${lineLabel}`) ||
    SHARED_RETIRED_METRIC_KEYS.has(`${canonicalBase}.${lineLabel}`)
  ) {
    return true
  }
  const normalized = lineLabel.trim().toLowerCase()
  return RETIRED_METRIC_LABELS_BY_PROVIDER.get(canonicalBase)?.has(normalized) ?? false
}

/**
 * Deterministic mirror of `quotabar_engine::customization::merge_preserved_ids`.
 * Keeps dormant IDs from `previous` at their relative positions while reordering active `ordered`
 * IDs cleanly.
 */
export function mergePreservedIds(ordered: readonly string[], previous: readonly string[]): string[] {
  const orderedSet = new Set(ordered)
  const result: string[] = []
  const emitted = new Set<string>()
  let orderedIndex = 0

  for (const id of previous) {
    if (orderedSet.has(id)) {
      if (emitted.has(id)) continue
      while (orderedIndex < ordered.length) {
        const next = ordered[orderedIndex++]!
        if (!emitted.has(next)) {
          emitted.add(next)
          result.push(next)
        }
        if (next === id) break
      }
    } else if (!emitted.has(id)) {
      emitted.add(id)
      result.push(id)
    }
  }

  while (orderedIndex < ordered.length) {
    const next = ordered[orderedIndex++]!
    if (!emitted.has(next)) {
      emitted.add(next)
      result.push(next)
    }
  }
  return result
}

/**
 * Deterministic mirror of `quotabar_engine::customization::reorder_subset_preserving_rest`.
 * Places `reorderedSubset` back into the exact indices previously occupied by that subset inside
 * `fullOrder`, so disabled or dormant providers stay at their exact original positions.
 */
export function reorderSubsetPreservingRest(
  fullOrder: readonly string[],
  reorderedSubset: readonly string[],
): string[] {
  const subset: string[] = []
  const subsetSet = new Set<string>()
  for (const id of reorderedSubset) {
    if (!subsetSet.has(id)) {
      subsetSet.add(id)
      subset.push(id)
    }
  }
  const result: string[] = []
  const emitted = new Set<string>()
  let subsetIndex = 0

  for (const id of fullOrder) {
    if (subsetSet.has(id)) {
      if (subsetIndex < subset.length) {
        const next = subset[subsetIndex++]!
        if (!emitted.has(next)) {
          emitted.add(next)
          result.push(next)
        }
      }
    } else if (!emitted.has(id)) {
      emitted.add(id)
      result.push(id)
    }
  }

  while (subsetIndex < subset.length) {
    const next = subset[subsetIndex++]!
    if (!emitted.has(next)) {
      emitted.add(next)
      result.push(next)
    }
  }
  return result
}

// MARK: - Tauri Native Rust Customization Engine RPCs

function canonicalJsonString(value: unknown): string {
  if (Array.isArray(value)) {
    return `[${value.map((item) => canonicalJsonString(item)).join(",")}]`
  }
  if (value !== null && typeof value === "object") {
    const entries = Object.entries(value as Record<string, unknown>)
      .filter(([, v]) => v !== undefined)
      .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))
    return `{${entries.map(([k, v]) => `${JSON.stringify(k)}:${canonicalJsonString(v)}`).join(",")}}`
  }
  return JSON.stringify(value)
}

async function sha256Hex(text: string): Promise<string> {
  const bytes = new TextEncoder().encode(text)
  const digest = await globalThis.crypto.subtle.digest("SHA-256", bytes)
  return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join("")
}

export async function fetchNativeCustomizationCatalog(): Promise<unknown> {
  if (!isTauri()) {
    return {
      catalog: SHARED_CUSTOMIZATION_CATALOG,
      catalogChecksum: await sha256Hex(canonicalJsonString(SHARED_CUSTOMIZATION_CATALOG)),
    }
  }
  return invoke("customization_catalog")
}

export async function reconcileNativeCustomization(request: unknown): Promise<unknown> {
  return invoke("customization_reconcile", { request })
}

export async function mergePreservedIdsNative(ordered: string[], previous: string[]): Promise<string[]> {
  if (!isTauri()) return mergePreservedIds(ordered, previous)
  return invoke<string[]>("customization_merge_preserved_ids", { ordered, previous })
}

export async function reorderSubsetNative(fullOrder: string[], reorderedSubset: string[]): Promise<string[]> {
  if (!isTauri()) return reorderSubsetPreservingRest(fullOrder, reorderedSubset)
  return invoke<string[]>("customization_reorder_subset", { fullOrder, reorderedSubset })
}

export async function migrateIdentitiesNative(request: unknown): Promise<unknown> {
  return invoke("customization_migrate_identities", { request })
}

export async function parsePortableProfileNative(raw: string): Promise<unknown> {
  return invoke("customization_portable_parse", { raw })
}

export async function previewPortableProfileNative(request: unknown): Promise<unknown> {
  return invoke("customization_portable_preview", { request })
}

export async function exportPortableProfileNative(request: unknown): Promise<unknown> {
  return invoke("customization_portable_export", { request })
}
