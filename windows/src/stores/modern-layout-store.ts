import { create } from "zustand"
import { metricId, metricIdPrefix, parseMetricId } from "@/lib/metric-id"
import {
  isRetiredWindowsMetricId,
  mergePreservedIds,
} from "@/lib/customization-client"
import {
  DEFAULT_PINNED_METRIC_IDS,
  EMPTY_MODERN_LAYOUT,
  MAX_PINS_PER_PROVIDER,
  canPinMetric,
  normalizePinnedMetricIds,
  placedIdsFromPluginSettings,
  providerOrderFromPluginSettings,
  type ModernLayoutState,
} from "@/lib/modern-layout"
import { loadModernLayout, saveModernLayout } from "@/lib/settings"
import type { MetricDescriptor } from "@/lib/metric-registry"
import type { PluginSettings } from "@/lib/settings"

type ModernLayoutStore = ModernLayoutState & {
  hydrated: boolean
  pinLimitNotice: string | null
  setFromPersisted: (state: ModernLayoutState) => void
  ensureInitialized: (
    descriptors: MetricDescriptor[],
    pluginSettings: PluginSettings,
    seedPinnedFromTray?: string[],
  ) => void
  setProviderOrder: (order: string[]) => void
  setMetricOrder: (pluginId: string, order: string[]) => void
  togglePin: (metricIdValue: string) => boolean
  setTrayFocusProvider: (pluginId: string | null) => void
  setTrayProviderVisible: (pluginId: string, visible: boolean) => void
  setSuppressCodexTray: (suppress: boolean) => void
  setProviderExpanded: (pluginId: string, expanded: boolean) => void
  toggleProviderExpanded: (pluginId: string) => void
  setMetricOnDemand: (metricIdValue: string, onDemand: boolean) => void
  /** Customize detail drag: new row order plus each row's Always Visible / On Demand section. */
  setProviderArrangement: (pluginId: string, order: string[], onDemandById: Record<string, boolean>) => void
  resetProviderLayout: (pluginId: string, defaultPins?: string[]) => void
  applyTrayReadout: (pluginId: string, lineLabel: string) => void
  setPinnedOrder: (order: string[]) => void
  syncDescriptors: (descriptors: MetricDescriptor[], disabledIds?: string[]) => void
  clearPinNotice: () => void
  persist: () => Promise<void>
}

function filterKnown(ids: string[], descriptors: MetricDescriptor[]): string[] {
  const known = new Set(descriptors.map((d) => d.id))
  return ids.filter((id) => known.has(id))
}

function sameIds(a: string[], b: string[]): boolean {
  return a.length === b.length && a.every((id, index) => id === b[index])
}

function defaultMetricOrderByProvider(descriptors: MetricDescriptor[]): Record<string, string[]> {
  const map: Record<string, string[]> = {}
  for (const d of descriptors) {
    if (!map[d.pluginId]) map[d.pluginId] = []
    map[d.pluginId].push(d.id)
  }
  return map
}

/** Layout edits update memory immediately; a failed disk write must be logged, not an unhandled rejection. */
function persistInBackground(get: () => ModernLayoutStore): void {
  void get().persist().catch((error) => console.error("Failed to save modern layout:", error))
}

export const useModernLayoutStore = create<ModernLayoutStore>((set, get) => ({
  ...EMPTY_MODERN_LAYOUT,
  hydrated: false,
  pinLimitNotice: null,

  setFromPersisted: (state) => {
    const merged: ModernLayoutState = { ...EMPTY_MODERN_LAYOUT, ...state }
    merged.pinnedMetricIds = normalizePinnedMetricIds(merged.pinnedMetricIds, {
      metricOrderByProvider: merged.metricOrderByProvider,
      onDemandOverrides: merged.onDemandOverrides,
    })
    merged.expandedProviderIds = [...new Set(merged.expandedProviderIds ?? [])]
    set({ ...merged, hydrated: true, pinLimitNotice: null })
  },

  ensureInitialized: (descriptors, pluginSettings, seedPinnedFromTray = []) => {
    const current = get()
    if (current.initialized) return

    const placed = placedIdsFromPluginSettings(pluginSettings, descriptors)
    let pinned = filterKnown(
      seedPinnedFromTray.length > 0 ? seedPinnedFromTray : DEFAULT_PINNED_METRIC_IDS,
      descriptors,
    )
    if (pinned.length === 0 && placed.length > 0) {
      pinned = filterKnown(placed, descriptors).slice(0, 4)
    }
    if (pinned.length === 0) {
      pinned = filterKnown(DEFAULT_PINNED_METRIC_IDS, descriptors)
    }
    const metricOrderByProvider = defaultMetricOrderByProvider(descriptors)
    pinned = normalizePinnedMetricIds(pinned, {
      metricOrderByProvider,
      onDemandOverrides: current.onDemandOverrides,
    })

    const next: ModernLayoutState = {
      // Dashboard placement now comes from pluginSettings.trayLines. Keeping a
      // seeded legacy placed list would make the one-time trayLines migration
      // fire after the first probe and pin every current metric as explicit.
      placedMetricIds: [],
      providerOrder: providerOrderFromPluginSettings(pluginSettings, descriptors),
      metricOrderByProvider,
      pinnedMetricIds: pinned,
      trayFocusProviderId: pinned.length > 0 ? (parseMetricId(pinned[0])?.pluginId ?? null) : null,
      onDemandOverrides: current.onDemandOverrides,
      expandedProviderIds: current.expandedProviderIds ?? [],
      hiddenTrayProviderIds: current.hiddenTrayProviderIds,
      suppressCodexTray: current.suppressCodexTray,
      initialized: true,
    }
    set({ ...next, hydrated: true })
    void saveModernLayout(next).catch((e) => console.error("saveModernLayout:", e))
  },

  setProviderOrder: (order) => {
    set({ providerOrder: order })
    persistInBackground(get)
  },

  setMetricOrder: (pluginId, order) => {
    set((s) => ({
      metricOrderByProvider: { ...s.metricOrderByProvider, [pluginId]: order },
    }))
    persistInBackground(get)
  },

  setTrayFocusProvider: (pluginId) => {
    // Clicking the card that already drives the tray changes nothing; skip the write.
    if (get().trayFocusProviderId === pluginId) return
    set({ trayFocusProviderId: pluginId })
    persistInBackground(get)
  },

  setTrayProviderVisible: (pluginId, visible) => {
    const hidden = new Set(get().hiddenTrayProviderIds)
    if (hidden.has(pluginId) === !visible) return
    if (visible) hidden.delete(pluginId)
    else hidden.add(pluginId)
    set({ hiddenTrayProviderIds: [...hidden] })
    persistInBackground(get)
  },

  setSuppressCodexTray: (suppress) => {
    if (Boolean(get().suppressCodexTray) === suppress) return
    set({ suppressCodexTray: suppress })
    persistInBackground(get)
  },

  setProviderExpanded: (pluginId, expanded) => {
    const setIds = new Set(get().expandedProviderIds ?? [])
    if (setIds.has(pluginId) === expanded) return
    if (expanded) setIds.add(pluginId)
    else setIds.delete(pluginId)
    set({ expandedProviderIds: [...setIds] })
    persistInBackground(get)
  },

  toggleProviderExpanded: (pluginId) => {
    const expanded = (get().expandedProviderIds ?? []).includes(pluginId)
    get().setProviderExpanded(pluginId, !expanded)
  },

  setMetricOnDemand: (metricIdValue, onDemand) => {
    set((s) => ({ onDemandOverrides: { ...s.onDemandOverrides, [metricIdValue]: onDemand } }))
    persistInBackground(get)
  },

  setProviderArrangement: (pluginId, order, onDemandById) => {
    set((s) => ({
      metricOrderByProvider: { ...s.metricOrderByProvider, [pluginId]: order },
      onDemandOverrides: { ...s.onDemandOverrides, ...onDemandById },
    }))
    persistInBackground(get)
  },

  resetProviderLayout: (pluginId, defaultPins) => {
    const prefix = metricIdPrefix(pluginId)
    set((s) => {
      const onDemandOverrides = Object.fromEntries(
        Object.entries(s.onDemandOverrides).filter(([id]) => !id.startsWith(prefix)),
      )
      const metricOrderByProvider = { ...s.metricOrderByProvider }
      delete metricOrderByProvider[pluginId]
      const pinnedMetricIds = defaultPins === undefined ? s.pinnedMetricIds : normalizePinnedMetricIds([
        ...s.pinnedMetricIds.filter((id) => !id.startsWith(prefix)), ...defaultPins,
      ], { metricOrderByProvider, onDemandOverrides })
      return { onDemandOverrides, metricOrderByProvider, pinnedMetricIds, pinLimitNotice: null }
    })
    persistInBackground(get)
  },

  applyTrayReadout: (pluginId, lineLabel) => {
    const id = metricId(pluginId, lineLabel)
    const pinned = [...get().pinnedMetricIds]
    const existingIdx = pinned.indexOf(id)
    const providerIdxs: number[] = []
    for (let i = 0; i < pinned.length; i++) {
      if (parseMetricId(pinned[i])?.pluginId === pluginId) providerIdxs.push(i)
    }

    if (existingIdx >= 0) {
      pinned.splice(existingIdx, 1)
      const insertAt = pinned.findIndex((p) => parseMetricId(p)?.pluginId === pluginId)
      if (insertAt >= 0) pinned.splice(insertAt, 0, id)
      else pinned.splice(existingIdx, 0, id)
    } else if (providerIdxs.length >= MAX_PINS_PER_PROVIDER) {
      pinned[providerIdxs[0]] = id
    } else {
      const insertAt = pinned.findIndex((p) => parseMetricId(p)?.pluginId === pluginId)
      if (insertAt >= 0) pinned.splice(insertAt, 0, id)
      else pinned.unshift(id)
    }

    set({ pinnedMetricIds: pinned, trayFocusProviderId: pluginId, pinLimitNotice: null })
    persistInBackground(get)
  },

  setPinnedOrder: (order) => {
    const s = get()
    const normalized = normalizePinnedMetricIds(order, {
      metricOrderByProvider: s.metricOrderByProvider,
      onDemandOverrides: s.onDemandOverrides,
    })
    set({ pinnedMetricIds: normalized, pinLimitNotice: null })
    persistInBackground(get)
  },

  syncDescriptors: (descriptors, _disabledIds = []) => {
    const current = get()
    if (!current.initialized) return

    const notRetired = (id: string) => {
      const parsed = parseMetricId(id)
      return parsed !== null && !isRetiredWindowsMetricId(parsed.pluginId, parsed.lineLabel)
    }

    const defaultOrder = defaultMetricOrderByProvider(descriptors)
    const metricOrderByProvider: Record<string, string[]> = { ...current.metricOrderByProvider }
    let orderChanged = false
    for (const [pluginId, ids] of Object.entries(defaultOrder)) {
      const previous = (metricOrderByProvider[pluginId] ?? []).filter(notRetired)
      // Preserve dormant metrics in their saved relative slots while appending any newly
      // discovered active metrics (matching macOS `mergePreservedIDs`).
      const activeSet = new Set(ids)
      const orderedActive = [
        ...previous.filter((id) => activeSet.has(id)),
        ...ids.filter((id) => !previous.includes(id)),
      ]
      const merged = mergePreservedIds(orderedActive, previous)
      if (!metricOrderByProvider[pluginId] || !sameIds(metricOrderByProvider[pluginId], merged)) {
        metricOrderByProvider[pluginId] = merged
        orderChanged = true
      }
    }

    // Never destructively drop pins for dormant/absent providers or transient missing metrics;
    // only prune explicitly retired IDs and enforce the per-provider pin cap.
    const pinned = normalizePinnedMetricIds(
      current.pinnedMetricIds.filter(notRetired),
      {
        metricOrderByProvider,
        onDemandOverrides: current.onDemandOverrides,
      },
    )

    // Runs after every provider result. When nothing about the layout changed, skip the state
    // update and the disk write: they would re-render the panel and rewrite the settings file
    // on every refresh for no visible effect.
    if (!orderChanged && sameIds(pinned, current.pinnedMetricIds)) return

    set({ pinnedMetricIds: pinned, metricOrderByProvider })
    persistInBackground(get)
  },

  togglePin: (metricIdValue) => {
    const parsed = parseMetricId(metricIdValue)
    const s = get()
    const pinned = [...s.pinnedMetricIds]
    const idx = pinned.indexOf(metricIdValue)
    if (idx >= 0) {
      pinned.splice(idx, 1)
      const nextFocus =
        s.trayFocusProviderId === parsed?.pluginId && pinned.length > 0 &&
        !pinned.some((id) => parseMetricId(id)?.pluginId === parsed?.pluginId)
          ? (parseMetricId(pinned[0])?.pluginId ?? null)
          : s.trayFocusProviderId
      set({ pinnedMetricIds: pinned, pinLimitNotice: null, trayFocusProviderId: nextFocus })
      persistInBackground(get)
      return true
    }
    if (!canPinMetric(pinned, metricIdValue)) {
      set({ pinLimitNotice: `Up to ${MAX_PINS_PER_PROVIDER} pins per provider` })
      return false
    }
    pinned.push(metricIdValue)
    set({
      pinnedMetricIds: pinned,
      pinLimitNotice: null,
      trayFocusProviderId: parsed?.pluginId ?? s.trayFocusProviderId,
    })
    persistInBackground(get)
    return true
  },

  clearPinNotice: () => {
    if (get().pinLimitNotice !== null) set({ pinLimitNotice: null })
  },

  persist: async () => {
    const {
      placedMetricIds,
      providerOrder,
      metricOrderByProvider,
      pinnedMetricIds,
      trayFocusProviderId,
      onDemandOverrides,
      expandedProviderIds,
      hiddenTrayProviderIds,
      suppressCodexTray,
      initialized,
    } = get()
    await saveModernLayout({
      placedMetricIds,
      providerOrder,
      metricOrderByProvider,
      pinnedMetricIds,
      trayFocusProviderId,
      onDemandOverrides,
      expandedProviderIds,
      hiddenTrayProviderIds,
      suppressCodexTray,
      initialized,
    })
  },
}))

export async function hydrateModernLayoutStore(): Promise<void> {
  const stored = await loadModernLayout()
  useModernLayoutStore.getState().setFromPersisted(stored)
}
