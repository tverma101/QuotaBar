import { windowsProviderId } from "@/lib/customization-client"
import { isMetricOnDemand } from "@/lib/metric-display"
import { metricId, parseMetricId } from "@/lib/metric-id"
import type { MetricDescriptor } from "@/lib/metric-registry"
import { applyDashboardMetricToggle, MAX_PINS_PER_PROVIDER, type ModernLayoutState } from "@/lib/modern-layout"
import { PORTABLE_PROVIDERS, type ProfileProvider } from "@/lib/portable-profile"
import type { PluginSettings } from "@/lib/settings"

function localProviders(plugins: PluginSettings): Map<string, string> {
  const result = new Map<string, string>()
  for (const base of Object.keys(PORTABLE_PROVIDERS)) {
    const localId = windowsProviderId(base)
    if (plugins.order.includes(base)) {
      result.set(base, base)
    } else if (localId !== base && plugins.order.includes(localId)) {
      result.set(base, localId)
    } else if (base === "claude" || base === "codex") {
      const accounts = plugins.order.filter(id => plugins.providerInstances?.[id]?.baseProviderId === base)
      if (accounts.length === 1) result.set(base, accounts[0])
    }
  }
  return result
}

export function exportProfileLayout(
  plugins: PluginSettings, layout: ModernLayoutState, descriptors: MetricDescriptor[],
): ProfileProvider[] {
  const byLocal = new Map(Array.from(localProviders(plugins), ([base, local]) => [local, base]))
  const providers: ProfileProvider[] = []
  for (const local of plugins.order) {
    const base = byLocal.get(local)
    if (!base) continue
    const labels = plugins.trayLines?.[local]
    const manifest = descriptors.filter(item => item.pluginId === local)
    const supported = new Map(Object.entries(PORTABLE_PROVIDERS[base]).map(([suffix, label]) => [label, suffix]))
    const metricOrder = new Set([...(layout.metricOrderByProvider[local] ?? []), ...manifest.map(item => item.id)])
    const metrics = []
    for (const id of metricOrder) {
      const parsed = parseMetricId(id)
      if (parsed?.pluginId !== local) continue
      const label = parsed.lineLabel
      const suffix = supported.get(label)
      if (!suffix || !manifest.some(item => item.id === id)) continue
      metrics.push({
        id: `${base}.${suffix}`,
        visible: !labels?.length || labels.includes(label),
        pinned: layout.pinnedMetricIds.includes(id),
        onDemand: isMetricOnDemand(id, base, label, layout.onDemandOverrides),
      })
    }
    providers.push({ id: base, enabled: !plugins.disabled.includes(local), menuBarVisible: !layout.hiddenTrayProviderIds?.includes(local), metrics })
  }
  return providers
}

export function previewProfileLayout(
  providers: ProfileProvider[], current: PluginSettings, layout: ModernLayoutState, descriptors: MetricDescriptor[],
) {
  const local = localProviders(current)
  const disabled = new Set(current.disabled)
  const hidden = new Set(layout.hiddenTrayProviderIds)
  const pinned = new Set(layout.pinnedMetricIds)
  const metricOrderByProvider = { ...layout.metricOrderByProvider }
  const onDemandOverrides = { ...layout.onDemandOverrides }
  const bindings: string[][] = []
  let plugins = current
  let metrics = 0
  let skipped = 0

  for (const provider of providers) {
    const id = local.get(provider.id)
    if (!id) {
      skipped += 1 + provider.metrics.length
      continue
    }
    if (provider.enabled) disabled.delete(id)
    else disabled.add(id)
    if (provider.menuBarVisible) hidden.delete(id)
    else hidden.add(id)
    const manifest = descriptors.filter(item => item.pluginId === id)
    const byLabel = new Map(manifest.map(item => [item.lineLabel, item]))
    const allLabels = [...new Set([
      ...byLabel.keys(),
      ...(plugins.trayLines?.[id] ?? []).filter(label => label !== "__NONE__"),
    ])]
    const arranged: string[] = []
    const requestedPins: string[] = []
    const prefix = provider.id + "."
    for (const metric of provider.metrics) {
      const suffix = metric.id.slice(prefix.length)
      const labels = PORTABLE_PROVIDERS[provider.id]
      const label = metric.id.startsWith(prefix) && Object.prototype.hasOwnProperty.call(labels, suffix) ? labels[suffix] : null
      const descriptor = label ? byLabel.get(label) : undefined
      if (!descriptor) {
        skipped++
        continue
      }
      const metricID = metricId(id, descriptor.lineLabel)
      arranged.push(metricID)
      onDemandOverrides[metricID] = metric.onDemand
      plugins = applyDashboardMetricToggle(plugins, id, descriptor.lineLabel, metric.visible, allLabels)
      if (!metric.pinned) pinned.delete(metricID)
      else if (descriptor.bounded) requestedPins.push(metricID)
      else skipped++
      if (metric.onDemandOnEnable !== undefined) skipped++
      if (metric.explicitlyEnabled !== undefined) skipped++
    }
    for (const pin of requestedPins) pinned.add(pin)
    if (Array.from(pinned).filter(pin => parseMetricId(pin)?.pluginId === id).length > MAX_PINS_PER_PROVIDER) {
      throw new Error("The profile would add more than two tray pins for a provider. Unpin a local metric and try again.")
    }
    if (arranged.length) {
      const listed = new Set(arranged)
      const previousOrder = metricOrderByProvider[id] ?? manifest.map(item => item.id)
      metricOrderByProvider[id] = [...arranged, ...previousOrder.filter(item => !listed.has(item))]
    }
    metrics += arranged.length
    bindings.push([id, ...arranged])
  }

  const listed = bindings.map(([provider]) => provider)
  const listedSet = new Set(listed)
  const order = [...listed, ...current.order.filter((id) => !listedSet.has(id))]
  const pinnedMetricIds = [...pinned]
  return {
    bindings, metrics, skipped,
    plugins: { ...plugins, order, disabled: [...disabled] },
    layout: {
      initialized: layout.initialized,
      placedMetricIds: layout.placedMetricIds,
      providerOrder: order,
      metricOrderByProvider,
      pinnedMetricIds,
      onDemandOverrides,
      expandedProviderIds: layout.expandedProviderIds ?? [],
      hiddenTrayProviderIds: [...hidden],
      trayFocusProviderId: layout.trayFocusProviderId,
      suppressCodexTray: layout.suppressCodexTray,
    } satisfies ModernLayoutState,
  }
}
