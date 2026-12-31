import { defaultVisibleLabelsForProvider } from "@/lib/customization-client"
import { DEFAULT_PINNED_METRIC_IDS } from "@/lib/modern-layout"
import { metricId, parseMetricId } from "@/lib/metric-id"
import type { MetricDescriptor } from "@/lib/metric-registry"
import type { PluginMeta } from "@/lib/plugin-types"
import {
  DEFAULT_ENABLED_PLUGINS,
  DEFAULT_PLUGIN_SETTINGS,
  getBaseProviderId,
  type PluginSettings,
} from "@/lib/settings"

export function customizeFamily(baseId: string): string | undefined {
  if (baseId === "claude") return "Claude"
  if (baseId === "codex") return "Codex"
}

export type CustomizeAccount = {
  id: string
  name: string
  enabled: boolean
}

export function groupCustomizeProviders<T extends CustomizeAccount & { family?: string }>(providers: T[]) {
  const groups = new Map<string, T[]>()
  for (const provider of providers) {
    const key = provider.family ?? provider.id
    const members = groups.get(key)
    if (members) members.push(provider)
    else groups.set(key, [provider])
  }
  return [...groups.values()].map((accounts) => {
    const first = accounts[0]
    return {
      ...first,
      name: accounts.length > 1 ? first.family ?? first.name : first.name,
      enabled: accounts.some((account) => account.enabled),
      accounts,
    }
  })
}

/**
 * Curated default `trayLines` value for one provider based on the shared customization catalog.
 * Returns `undefined` when every available manifest label is enabled by default (so `trayLines[id]`
 * can stay unset), or the exact curated subset when some optional rows default OFF (e.g. Claude
 * Sonnet, Cursor Requests/Credits).
 */
export function defaultTrayLinesForProvider(
  providerId: string,
  settings: PluginSettings,
  pluginsMeta: readonly PluginMeta[],
): string[] | undefined {
  const baseId = getBaseProviderId(providerId, settings)
  const meta = pluginsMeta.find((plugin) => plugin.id === baseId)
  const availableLabels = (meta?.lines ?? []).map((line) => line.label)
  if (availableLabels.length === 0) return undefined
  const curated = defaultVisibleLabelsForProvider(baseId, availableLabels)
  if (curated.length === availableLabels.length && availableLabels.every((label) => curated.includes(label))) {
    return undefined
  }
  return curated
}

export function defaultCustomizationSettings(
  settings: PluginSettings,
  pluginsOrIds: readonly (PluginMeta | string)[],
): PluginSettings {
  const pluginsMeta: PluginMeta[] = pluginsOrIds.filter(
    (entry): entry is PluginMeta => typeof entry !== "string",
  )
  const pluginIds = pluginsOrIds.map((entry) => (typeof entry === "string" ? entry : entry.id))
  const baseOrder = [...new Set([...DEFAULT_PLUGIN_SETTINGS.order, ...pluginIds])]
    .filter((id) => pluginIds.includes(id))
  const instances = settings.providerInstances ?? {}
  const order = baseOrder.flatMap((id) => [
    id,
    ...Object.keys(instances).sort().filter((instance) => instances[instance].baseProviderId === id),
  ])
  const trayLines: Record<string, string[]> = {}
  if (pluginsMeta.length > 0) {
    for (const id of order) {
      const curated = defaultTrayLinesForProvider(id, settings, pluginsMeta)
      if (curated) trayLines[id] = curated
    }
  }
  return {
    ...settings,
    order,
    disabled: order.filter((id) =>
      !DEFAULT_ENABLED_PLUGINS.has(id) && getBaseProviderId(id, settings) !== "codex",
    ),
    trayLines,
  }
}

export function defaultCustomizationPins(settings: PluginSettings, descriptors: MetricDescriptor[]): string[] {
  const known = new Set(descriptors.map((descriptor) => descriptor.id))
  const defaults = DEFAULT_PINNED_METRIC_IDS.map(parseMetricId)
  return settings.order.flatMap((id) => defaults.flatMap((pin) => {
    if (pin?.pluginId !== getBaseProviderId(id, settings)) return []
    const candidate = metricId(id, pin.lineLabel)
    return known.has(candidate) ? [candidate] : []
  }))
}

export function trayVisibleSettings(
  settings: PluginSettings,
  hiddenProviderIds: string[],
  suppressCodexTray: boolean,
): PluginSettings {
  if (hiddenProviderIds.length === 0 && !suppressCodexTray) return settings

  const disabled = new Set([...settings.disabled, ...hiddenProviderIds])
  if (suppressCodexTray) {
    for (const id of settings.order) {
      if (getBaseProviderId(id, settings) === "codex") disabled.add(id)
    }
  }
  return { ...settings, disabled: [...disabled] }
}
