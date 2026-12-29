import { runPluginSettingsOperation } from "@/lib/plugin-settings-operation"
import { useEffect, useMemo } from "react"
import { useShallow } from "zustand/react/shallow"
import type { DisplayPluginState } from "@/hooks/app/use-app-plugin-views"
import { buildProviderWidgetGroups } from "@/components/modern/widget-grouped-list"
import { buildMetricDescriptors, findMetricLine } from "@/lib/metric-registry"
import {
  migrateModernPlacedToTrayLines,
  pinnedIdsFromTrayLines,
  placedIdsFromPluginSettings,
  providerOrderFromPluginSettings,
} from "@/lib/modern-layout"
import { isMetricOnDemand } from "@/lib/metric-display"
import type { PluginOutput } from "@/lib/plugin-types"
import { getProviderInstanceMeta, savePluginSettings } from "@/lib/settings"
import { resolveWidgetData, type WidgetData } from "@/lib/widget-data"
import { useAppPluginStore } from "@/stores/app-plugin-store"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"
import { useModernLayoutStore } from "@/stores/modern-layout-store"

/**
 * Everything the Modern dashboard and Customize derive from plugin settings,
 * probe results and the Modern layout store: metric descriptors, placement,
 * provider order and the grouped provider sections.
 * A null clock leaves descriptors and placement available to Customize while
 * the dashboard's display values wait until its screen is active.
 */
export function useModernDashboard(displayPlugins: DisplayPluginState[], nowMs: number | null) {
  const dashboardActive = nowMs !== null
  const { displayMode, resetTimerDisplayMode, timeFormatMode, displayCurrency, exchangeRatesRevision } = useAppPreferencesStore(
    useShallow((s) => ({
      displayMode: s.displayMode,
      resetTimerDisplayMode: s.resetTimerDisplayMode,
      timeFormatMode: s.timeFormatMode,
      displayCurrency: s.displayCurrency,
      exchangeRatesRevision: s.exchangeRatesRevision,
    })),
  )
  const { pluginsMeta, pluginSettings } = useAppPluginStore(
    useShallow((s) => ({ pluginsMeta: s.pluginsMeta, pluginSettings: s.pluginSettings })),
  )
  const layout = useModernLayoutStore(
    useShallow((s) => ({
      metricOrderByProvider: s.metricOrderByProvider,
      onDemandOverrides: s.onDemandOverrides,
      hydrated: s.hydrated,
    })),
  )

  const displayPluginById = useMemo(
    () => new Map(displayPlugins.map((plugin) => [plugin.meta.id, plugin])),
    [displayPlugins],
  )

  const descriptors = useMemo(() => {
    const pluginStates = Object.fromEntries(displayPlugins.map((p) => [p.meta.id, { data: p.data }]))
    return buildMetricDescriptors(pluginsMeta, pluginSettings, pluginStates)
  }, [pluginsMeta, pluginSettings, displayPlugins])

  useEffect(() => {
    if (!pluginSettings || !layout.hydrated) return
    const state = useModernLayoutStore.getState()

    let settings = pluginSettings
    if (state.initialized && state.placedMetricIds.length > 0) {
      const legacyPlacedIds = state.placedMetricIds
      const migrated = migrateModernPlacedToTrayLines(pluginSettings, legacyPlacedIds)
      // Clear the consumed legacy list so a later empty trayLines cannot restore it.
      const clearLegacyPlaced = () => {
        useModernLayoutStore.setState({ placedMetricIds: [] })
        void useModernLayoutStore.getState().persist().catch((error) => console.error("Failed to save modern layout:", error))
      }
      if (migrated !== pluginSettings) {
        settings = migrated
        void runPluginSettingsOperation(async () => {
          const current = useAppPluginStore.getState().pluginSettings
          if (!current) return
          const next = migrateModernPlacedToTrayLines(current, legacyPlacedIds)
          if (next === current) {
            clearLegacyPlaced()
            return
          }
          // Save first: if the write fails, keep the legacy list so the next
          // mount retries instead of losing the user's layout.
          await savePluginSettings(next)
          useAppPluginStore.getState().setPluginSettings(next)
          clearLegacyPlaced()
        }).catch((e) => console.error("migrateModernPlacedToTrayLines:", e))
      } else {
        // trayLines already supersede the legacy list; nothing to save.
        clearLegacyPlaced()
      }
    }

    if (!state.initialized) {
      state.ensureInitialized(descriptors, settings, pinnedIdsFromTrayLines(settings.trayLines))
      return
    }
    state.syncDescriptors(descriptors, settings.disabled)
  }, [pluginSettings, layout.hydrated, descriptors])

  const placedMetricIds = useMemo(
    () => (pluginSettings ? placedIdsFromPluginSettings(pluginSettings, descriptors) : []),
    [pluginSettings, descriptors],
  )

  const providerOrder = useMemo(
    () => (pluginSettings ? providerOrderFromPluginSettings(pluginSettings, descriptors) : []),
    [pluginSettings, descriptors],
  )

  const widgetDataById = useMemo(() => {
    const map = new Map<string, WidgetData>()
    if (!pluginSettings || nowMs === null) return map
    for (const d of descriptors) {
      const state = displayPluginById.get(d.pluginId)
      const line = findMetricLine(state?.data?.lines, d.lineLabel)
      const data = resolveWidgetData({
        metricId: d.id,
        displayName: d.displayName,
        line,
        displayMode,
        resetTimerDisplayMode,
        timeFormatMode,
        nowMs,
      })
      if (data) {
        data.pluginId = d.pluginId
        map.set(d.id, data)
      }
    }
    return map
    // displayCurrency / exchangeRatesRevision change the formatted money values.
  }, [descriptors, displayPluginById, displayMode, resetTimerDisplayMode, timeFormatMode, nowMs, pluginSettings, displayCurrency, exchangeRatesRevision])

  const groups = useMemo(() => {
    if (!dashboardActive) return []
    const bounded = new Map(descriptors.map((d) => [d.id, d.bounded]))
    const lineLabel = new Map(descriptors.map((d) => [d.id, d.lineLabel]))
    return buildProviderWidgetGroups({
      placedMetricIds,
      providerOrder,
      metricOrderByProvider: layout.metricOrderByProvider,
      widgetDataById,
      getMeta: (id) => getProviderInstanceMeta(id, pluginSettings, pluginsMeta) ?? undefined,
      getState: (id) => displayPluginById.get(id),
      isBounded: (id) => bounded.get(id) ?? false,
      isOnDemand: (id, baseProviderId, label) =>
        isMetricOnDemand(id, baseProviderId, lineLabel.get(id) ?? label, layout.onDemandOverrides),
    })
  }, [
    dashboardActive,
    descriptors,
    placedMetricIds,
    providerOrder,
    layout.metricOrderByProvider,
    layout.onDemandOverrides,
    widgetDataById,
    pluginSettings,
    pluginsMeta,
    displayPluginById,
  ])

  const spendProviders = useMemo(
    () => dashboardActive
      ? displayPlugins.map((p) => ({ id: p.meta.id, displayName: p.meta.name, brandColor: p.meta.brandColor }))
      : [],
    [dashboardActive, displayPlugins],
  )

  const spendOutputs = useMemo(() => {
    const map = new Map<string, PluginOutput | null>()
    if (dashboardActive) {
      for (const p of displayPlugins) map.set(p.meta.id, p.data)
    }
    return map
  }, [dashboardActive, displayPlugins])

  return {
    descriptors,
    placedMetricIds,
    providerOrder,
    groups,
    spendProviders,
    spendOutputs,
    displayMode,
    pluginSettings,
    pluginsMeta,
  }
}
