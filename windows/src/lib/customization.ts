import { DEFAULT_PINNED_METRIC_IDS } from "@/lib/modern-layout"
import { metricId, parseMetricId } from "@/lib/metric-id"
import type { MetricDescriptor } from "@/lib/metric-registry"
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

export function defaultCustomizationSettings(settings: PluginSettings, pluginIds: string[]): PluginSettings {
  const baseOrder = [...new Set([...DEFAULT_PLUGIN_SETTINGS.order, ...pluginIds])]
    .filter((id) => pluginIds.includes(id))
  const instances = settings.providerInstances ?? {}
  const order = baseOrder.flatMap((id) => [
    id,
    ...Object.keys(instances).sort().filter((instance) => instances[instance].baseProviderId === id),
  ])
  return {
    ...settings,
    order,
    disabled: order.filter((id) =>
      !DEFAULT_ENABLED_PLUGINS.has(id) && getBaseProviderId(id, settings) !== "codex",
    ),
    trayLines: {},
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
