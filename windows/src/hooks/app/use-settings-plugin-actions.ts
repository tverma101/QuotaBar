import { probeStartFailedIds } from "@/lib/probe-start-error"
import { runPluginSettingsOperation } from "@/lib/plugin-settings-operation"
import { useCallback } from "react"
import type { PluginMeta } from "@/lib/plugin-types"
import { getEffectiveTrayLines } from "@/lib/tray-line-selection"
import {
  applyDashboardMetricToggle,
  applyProviderDashboardMetrics,
} from "@/lib/modern-layout"
import { parseMetricId } from "@/lib/metric-id"
import { applyTrayReadoutLines } from "@/lib/tray-readout-pick"
import { getProviderInstanceMeta, savePluginSettings, type PluginSettings } from "@/lib/settings"
import { useModernLayoutStore } from "@/stores/modern-layout-store"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"
import { useAppPluginStore } from "@/stores/app-plugin-store"
import type { PluginCustomization } from "@/hooks/app/use-modern-customize"

const TRAY_SETTINGS_DEBOUNCE_MS = 2000

type ScheduleTrayIconUpdate = (reason: "probe" | "settings" | "init", delayMs?: number) => void

type UseSettingsPluginActionsArgs = {
  pluginSettings: PluginSettings | null
  pluginsMeta: PluginMeta[]
  setPluginSettings: (value: PluginSettings | null) => void
  setLoadingForPlugins: (ids: string[]) => void
  setErrorForPlugins: (ids: string[], error: string) => void
  startBatch: (pluginIds?: string[], refreshHistory?: true) => Promise<string[] | undefined>
  scheduleTrayIconUpdate: ScheduleTrayIconUpdate
}

export function useSettingsPluginActions({
  pluginSettings: renderedSettings,
  pluginsMeta,
  setPluginSettings,
  setLoadingForPlugins,
  setErrorForPlugins,
  startBatch,
  scheduleTrayIconUpdate,
}: UseSettingsPluginActionsArgs) {
  const handleReorder = useCallback((orderedIds: string[]) => runPluginSettingsOperation(async () => {
    const pluginSettings = useAppPluginStore.getState().pluginSettings ?? renderedSettings
      if (!pluginSettings) return
    // orderedIds may be a subset (e.g. nav-only, excluding disabled plugins).
    // Re-insert any missing IDs from the previous order at their original
    // relative positions so disabled plugins are not dropped.
    const savedOrder = pluginSettings.order
    const known = new Set(savedOrder)
    const currentOrderedIds = savedOrder ? orderedIds.filter((id) => known.has(id)) : orderedIds
    const orderedSet = new Set(currentOrderedIds)
    const missing = (savedOrder ?? []).filter((id) => !orderedSet.has(id))
    const merged = [...currentOrderedIds]
    for (const id of missing) {
      const prevIdx = (savedOrder ?? []).indexOf(id)
      // Insert after the last merged entry whose original index < prevIdx
      let insertAt = 0 // default: prepend if id originally preceded all visible entries
      for (let i = merged.length - 1; i >= 0; i--) {
        const mergedPrevIdx = (savedOrder ?? []).indexOf(merged[i])
        if (mergedPrevIdx < prevIdx) {
          insertAt = i + 1
          break
        }
      }
      merged.splice(insertAt, 0, id)
    }
    const nextSettings: PluginSettings = {
      ...pluginSettings,
      order: merged,
    }
    setPluginSettings(nextSettings)
    scheduleTrayIconUpdate("settings", TRAY_SETTINGS_DEBOUNCE_MS)
    await savePluginSettings(nextSettings).catch((error) => {
      console.error("Failed to save plugin order:", error)
    })
  }), [renderedSettings, scheduleTrayIconUpdate, setPluginSettings])

  const handleToggle = useCallback((id: string) => runPluginSettingsOperation(async () => {
    const pluginSettings = useAppPluginStore.getState().pluginSettings ?? renderedSettings
      if (!pluginSettings?.order.includes(id)) return
    const wasDisabled = pluginSettings.disabled.includes(id)
    const disabled = new Set(pluginSettings.disabled)

    if (wasDisabled) {
      disabled.delete(id)
    } else {
      disabled.add(id)
    }

    const nextSettings: PluginSettings = {
      ...pluginSettings,
      disabled: Array.from(disabled),
    }
    setPluginSettings(nextSettings)
    if (wasDisabled) {
      setLoadingForPlugins([id])
      startBatch([id], true).catch((error) => {
        console.error("Failed to start probe for enabled plugin:", error)
        setErrorForPlugins(probeStartFailedIds(error, [id]), "Failed to start probe")
      })
    }
    scheduleTrayIconUpdate("settings", TRAY_SETTINGS_DEBOUNCE_MS)
    await savePluginSettings(nextSettings).catch((error) => {
      console.error("Failed to save plugin toggle:", error)
    })
  }), [
    renderedSettings,
    scheduleTrayIconUpdate,
    setErrorForPlugins,
    setLoadingForPlugins,
    setPluginSettings,
    startBatch,
  ])

  const handleTrayLineToggle = useCallback((id: string, lineLabel: string, checked: boolean) => runPluginSettingsOperation(async () => {
    const pluginSettings = useAppPluginStore.getState().pluginSettings ?? renderedSettings
      if (!pluginSettings?.order.includes(id)) return
    const prevTrayLines = pluginSettings.trayLines || {}
    const primaryCandidates =
      getProviderInstanceMeta(id, pluginSettings, pluginsMeta)?.primaryCandidates ?? []
    // Baseline matches Settings UI + tray default when trayLines[id] is undefined.
    const currentLinesForPlugin = getEffectiveTrayLines(
      id,
      pluginSettings,
      primaryCandidates
    )

    let nextLinesForPlugin: string[]
    if (checked) {
      if (!currentLinesForPlugin.includes(lineLabel)) {
        nextLinesForPlugin = [...currentLinesForPlugin, lineLabel]
      } else {
        nextLinesForPlugin = currentLinesForPlugin
      }
    } else {
      nextLinesForPlugin = currentLinesForPlugin.filter(l => l !== lineLabel)
    }

    // Use sentinel ['__NONE__'] when empty to prevent store from stripping empty arrays
    const nextTrayLines = {
      ...prevTrayLines,
      [id]: nextLinesForPlugin.length === 0 ? ['__NONE__'] : nextLinesForPlugin,
    }

    const nextSettings: PluginSettings = {
      ...pluginSettings,
      trayLines: nextTrayLines,
    }

    setPluginSettings(nextSettings)
    scheduleTrayIconUpdate("settings", TRAY_SETTINGS_DEBOUNCE_MS)
    await savePluginSettings(nextSettings).catch((error) => {
      console.error("Failed to save tray line toggle:", error)
    })
  }), [
    renderedSettings,
    pluginsMeta,
    scheduleTrayIconUpdate,
    setPluginSettings,
  ])

  const handleSetTrayReadout = useCallback(
    (pluginId: string, lineLabel: string) => runPluginSettingsOperation(async () => {
      const pluginSettings = useAppPluginStore.getState().pluginSettings ?? renderedSettings
      if (!pluginSettings?.order.includes(pluginId)) return
      // Modern keeps the readout as a pin. Its trayLines choose which dashboard metrics show.
      if (useAppPreferencesStore.getState().uiLayout === "modern") {
        useModernLayoutStore.getState().applyTrayReadout(pluginId, lineLabel)
        return
      }
      const primaryCandidates =
        getProviderInstanceMeta(pluginId, pluginSettings, pluginsMeta)?.primaryCandidates ?? []
      const unsetFallback = getEffectiveTrayLines(pluginId, pluginSettings, primaryCandidates)
      const nextLines = applyTrayReadoutLines(
        pluginSettings.trayLines?.[pluginId],
        lineLabel,
        unsetFallback,
      )
      const prevLines = pluginSettings.trayLines?.[pluginId]
      const trayLinesChanged =
        nextLines !== undefined &&
        (prevLines == null ||
          prevLines.length !== nextLines.length ||
          prevLines.some((label, i) => label !== nextLines[i]))

      if (trayLinesChanged && nextLines) {
        const nextSettings: PluginSettings = {
          ...pluginSettings,
          trayLines: {
            ...pluginSettings.trayLines,
            [pluginId]: nextLines,
          },
        }
        setPluginSettings(nextSettings)
        scheduleTrayIconUpdate("settings", TRAY_SETTINGS_DEBOUNCE_MS)
        useModernLayoutStore.getState().applyTrayReadout(pluginId, lineLabel)
        await savePluginSettings(nextSettings).catch((error) => {
          console.error("Failed to save tray readout:", error)
        })
        return
      }
      useModernLayoutStore.getState().applyTrayReadout(pluginId, lineLabel)
    }),
    [renderedSettings, pluginsMeta, scheduleTrayIconUpdate, setPluginSettings],
  )

  const persistPluginSettings = useCallback(
    (nextSettings: PluginSettings) => {
      setPluginSettings(nextSettings)
      scheduleTrayIconUpdate("settings", TRAY_SETTINGS_DEBOUNCE_MS)
      const saved = savePluginSettings(nextSettings)
      void saved.catch(error => console.error("Failed to save plugin settings:", error))
      return saved
    },
    [scheduleTrayIconUpdate, setPluginSettings],
  )

  const handleDashboardMetricToggle = useCallback(
    (metricIdValue: string, checked: boolean, allLabels: string[]) => runPluginSettingsOperation(async () => {
      const pluginSettings = useAppPluginStore.getState().pluginSettings ?? renderedSettings
      if (!pluginSettings) return
      const parsed = parseMetricId(metricIdValue)
      if (!parsed || !pluginSettings.order.includes(parsed.pluginId)) return
      const nextSettings = applyDashboardMetricToggle(
        pluginSettings,
        parsed.pluginId,
        parsed.lineLabel,
        checked,
        allLabels,
      )
      return persistPluginSettings(nextSettings).catch(() => {})
    }),
    [persistPluginSettings, renderedSettings],
  )

  const handleProviderDashboardMetrics = useCallback(
    (pluginId: string, allLabels: string[], enabled: boolean) => runPluginSettingsOperation(async () => {
      const pluginSettings = useAppPluginStore.getState().pluginSettings ?? renderedSettings
      if (!pluginSettings?.order.includes(pluginId)) return
      const nextSettings = applyProviderDashboardMetrics(
        pluginSettings,
        pluginId,
        allLabels,
        enabled,
      )
      return persistPluginSettings(nextSettings).catch(() => {})
    }),
    [persistPluginSettings, renderedSettings],
  )

  const applyPluginCustomization = useCallback((changes: PluginCustomization) => {
    const before = useAppPluginStore.getState().pluginSettings
    return runPluginSettingsOperation(async () => {
      const current = useAppPluginStore.getState().pluginSettings
      if (!current || !before) return
      const known = new Set(current.order)
      const next = { ...current }
      if (changes.order) {
        next.order = [...new Set([...changes.order.filter((id) => known.has(id)), ...current.order])]
      }
      if (changes.disabled) {
        const desired = new Set(changes.disabled)
        const disabled = new Set(current.disabled)
        const previous = new Set(before.disabled)
        for (const id of new Set([...desired, ...previous])) {
          if (!known.has(id) || desired.has(id) === previous.has(id)) continue
          if (desired.has(id)) disabled.add(id)
          else disabled.delete(id)
        }
        next.disabled = [...disabled]
      }
      if (changes.trayLines) {
        next.trayLines = { ...current.trayLines }
        for (const id of new Set([...Object.keys(changes.trayLines), ...Object.keys(before.trayLines ?? {})])) {
          const desired = changes.trayLines[id]
          const previous = before.trayLines?.[id]
          if (!known.has(id) || JSON.stringify(desired) === JSON.stringify(previous)) continue
          if (desired) next.trayLines[id] = desired
          else delete next.trayLines[id]
        }
      }
      const saved = persistPluginSettings(next)
      if (changes.disabled === undefined) return saved
      const disabled = new Set(next.disabled)
      const order = new Set(next.order)
      const newlyEnabled = current.disabled.filter((id) => order.has(id) && !disabled.has(id))
      if (newlyEnabled.length === 0) return saved
      setLoadingForPlugins(newlyEnabled)
      void startBatch(newlyEnabled, true).catch((error) => {
        console.error("Failed to start probes for enabled providers:", error)
        setErrorForPlugins(probeStartFailedIds(error, newlyEnabled), "Failed to start probe")
      })
      return saved
    })
  }, [persistPluginSettings, setErrorForPlugins, setLoadingForPlugins, startBatch])

  return {
    handleReorder,
    handleToggle,
    handleTrayLineToggle,
    handleSetTrayReadout,
    handleDashboardMetricToggle,
    handleProviderDashboardMetrics,
    applyPluginCustomization,
  }
}
