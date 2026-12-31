import { useCallback, useRef } from "react"
import { useProbeEvents } from "@/hooks/use-probe-events"
import type { PluginOutput } from "@/lib/plugin-types"
import {
  getProbeTargets,
  getEnabledPluginIds,
  type AutoUpdateIntervalMinutes,
  type PluginSettings,
} from "@/lib/settings"
import { useAppPluginStore } from "@/stores/app-plugin-store"
import { useProbeAutoUpdate } from "@/hooks/app/use-probe-auto-update"
import { useProbeRefreshActions } from "@/hooks/app/use-probe-refresh-actions"
import { useProbeState } from "@/hooks/app/use-probe-state"

type UseProbeArgs = {
  pluginSettings: PluginSettings | null
  autoUpdateInterval: AutoUpdateIntervalMinutes
  onProbeResult?: (output: PluginOutput) => void
}

export function useProbe({
  pluginSettings,
  autoUpdateInterval,
  onProbeResult,
}: UseProbeArgs) {
  const pluginSettingsRef = useRef(pluginSettings)
  pluginSettingsRef.current = pluginSettings

  const {
    pluginStates,
    pluginStatesRef,
    manualRefreshIdsRef,
    setLoadingForPlugins,
    getLoadingRevision,
    setErrorForPlugins,
    forgetPlugin,
    finalizeStaleProbeLoading,
    clearSkippedAutomaticLoading,
    handleProbeResult,
  } = useProbeState({ onProbeResult })

  const handleBatchComplete = useCallback(
    (pluginIds: string[] | null, pending?: ReadonlySet<string>) => {
      // Unknown (backend-initiated) batch: clear loading on everything still
      // waiting, since the events that would have resolved it were dropped.
      const ids =
        pluginIds ??
        Object.keys(pluginStatesRef.current).filter(
          (id) => pluginStatesRef.current[id]?.loading && !pending?.has(id)
        )
      finalizeStaleProbeLoading(ids)
    },
    [finalizeStaleProbeLoading, pluginStatesRef]
  )
  const activeEnabledIds = useCallback((settings: PluginSettings | null): string[] => {
    if (!settings) return []
    return getEnabledPluginIds(settings, useAppPluginStore.getState().pluginsMeta)
  }, [])

  const resolveProbeTargets = useCallback((pluginIds?: string[], enabledOnly?: true, ownsLoading?: (id: string) => boolean) => {
    const settings =
      useAppPluginStore.getState().pluginSettings ?? pluginSettingsRef.current
    if (!enabledOnly) return getProbeTargets(pluginIds, settings)
    const enabled = new Set(activeEnabledIds(settings))
    const selected = pluginIds ?? [...enabled]
    const admitted = selected.filter((id) => enabled.has(id) && ownsLoading?.(id))
    clearSkippedAutomaticLoading(selected.filter((id) => !enabled.has(id) && ownsLoading?.(id)))
    return getProbeTargets(admitted, settings) ?? []
  }, [activeEnabledIds, clearSkippedAutomaticLoading])

  const { startBatch } = useProbeEvents({
    onResult: handleProbeResult,
    onBatchComplete: handleBatchComplete,
    getProbeTargets: resolveProbeTargets,
  })

  const startAutomaticBatch = useCallback((ids?: string[], refreshHistory?: true) => {
    const settings = useAppPluginStore.getState().pluginSettings ?? pluginSettingsRef.current
    const selected = ids ?? activeEnabledIds(settings)
    const revisions = new Map(selected.map((id) => [id, getLoadingRevision(id)]))
    const ownsLoading = (id: string) => revisions.has(id) && revisions.get(id) === getLoadingRevision(id)
    return startBatch(selected, refreshHistory, true, ownsLoading)
  }, [activeEnabledIds, getLoadingRevision, startBatch])

  const isPluginLoading = useCallback(
    (id: string) => Boolean(pluginStatesRef.current[id]?.loading),
    [pluginStatesRef]
  )

  const getPluginError = useCallback(
    (id: string) => pluginStatesRef.current[id]?.error ?? pluginStatesRef.current[id]?.data?.warning ?? null,
    [pluginStatesRef]
  )

  const {
    autoUpdateNextAt,
    setAutoUpdateNextAt,
    resetAutoUpdateSchedule,
  } = useProbeAutoUpdate({
    pluginSettings,
    autoUpdateInterval,
    setLoadingForPlugins,
    setErrorForPlugins,
    isPluginLoading,
    getPluginError,
    startBatch: startAutomaticBatch,
  })

  const { handleRetryPlugin, handleRefreshAll } = useProbeRefreshActions({
    pluginSettings,
    pluginStatesRef,
    manualRefreshIdsRef,
    resetAutoUpdateSchedule,
    setLoadingForPlugins,
    setErrorForPlugins,
    startBatch,
  })

  return {
    pluginStates,
    setLoadingForPlugins,
    setErrorForPlugins,
    forgetPlugin,
    startBatch,
    startAutomaticBatch,
    autoUpdateNextAt,
    setAutoUpdateNextAt,
    handleRetryPlugin,
    handleRefreshAll,
  }
}
