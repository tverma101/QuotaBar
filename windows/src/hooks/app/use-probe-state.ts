import { isHistoryPending } from "@/lib/probe-warnings"
import { useCallback, useEffect, useRef, useState } from "react"
import type { PluginOutput } from "@/lib/plugin-types"
import type { PluginState } from "@/hooks/app/types"

/** A warning means part of the refresh failed. Keep the rows it could not update. */
function keepLastKnownLines(output: PluginOutput, previous: PluginOutput | null | undefined): PluginOutput {
  if (!output.warning || !previous) return output
  const historyPending = isHistoryPending(output.warning)
  const hasLimits = output.lines.some((line) => line.type === "progress")
  const labels = new Set(output.lines.map((line) => line.label))
  const kept = previous.lines.filter((line) =>
    !labels.has(line.label) && (line.type === "progress" ? !hasLimits : historyPending && line.type !== "badge"),
  )
  if (kept.length === 0) return output
  const limits = kept.filter((line) => line.type === "progress")
  const history = kept.filter((line) => line.type !== "progress")
  return { ...output, plan: output.plan ?? previous.plan, lines: [...limits, ...output.lines, ...history] }
}

type UseProbeStateArgs = {
  onProbeResult?: (output: PluginOutput) => void
}

export function useProbeState({ onProbeResult }: UseProbeStateArgs) {
  const [pluginStates, setPluginStates] = useState<Record<string, PluginState>>({})

  const pluginStatesRef = useRef(pluginStates)
  useEffect(() => {
    pluginStatesRef.current = pluginStates
  }, [pluginStates])

  const manualRefreshIdsRef = useRef<Set<string>>(new Set())
  const nextLoadingRevision = useRef(0)
  const loadingRevisions = useRef(new Map<string, number>())
  const getLoadingRevision = useCallback((id: string) => loadingRevisions.current.get(id), [])

  const updatePluginStates = useCallback(
    (
      updater: (
        previousStates: Record<string, PluginState>
      ) => Record<string, PluginState>
    ) => {
      const nextStates = updater(pluginStatesRef.current)
      pluginStatesRef.current = nextStates
      setPluginStates(nextStates)
    },
    []
  )

  const getErrorMessage = useCallback((output: PluginOutput) => {
    const line = output.lines.find((line) => line.type === "badge" && line.label === "Error")
    if (line?.type === "badge") {
      return line.text || "Couldn't update data. Try again?"
    }
    return null
  }, [])

  const setLoadingForPlugins = useCallback((ids: string[]) => {
    // Every caller claims its loading state before requesting a probe. An
    // older automatic request may not mutate a provider claimed since then.
    for (const id of ids) loadingRevisions.current.set(id, ++nextLoadingRevision.current)
    updatePluginStates((prev) => {
      const next = { ...prev }
      for (const id of ids) {
        const existing = prev[id]
        next[id] = {
          data: existing?.data ?? null,
          loading: true,
          error: null,
          lastManualRefreshAt: existing?.lastManualRefreshAt ?? null,
          lastUpdatedAt: existing?.lastUpdatedAt ?? null,
        }
      }
      return next
    })
  }, [updatePluginStates])

  /** Drops usage that belongs to an account's previous credentials. */
  const forgetPlugin = useCallback((id: string) => {
    manualRefreshIdsRef.current.delete(id)
    loadingRevisions.current.set(id, ++nextLoadingRevision.current)
    updatePluginStates((prev) => {
      if (!prev[id]) return prev
      const next = { ...prev }
      delete next[id]
      return next
    })
  }, [updatePluginStates])

  const setErrorForPlugins = useCallback((ids: string[], error: string) => {
    updatePluginStates((prev) => {
      const next = { ...prev }
      for (const id of ids) {
        const existing = prev[id]
        next[id] = {
          data: existing?.data ?? null,
          loading: false,
          error,
          lastManualRefreshAt: existing?.lastManualRefreshAt ?? null,
          lastUpdatedAt: existing?.lastUpdatedAt ?? null,
        }
      }
      return next
    })
  }, [updatePluginStates])

  /** Clears loading for ids still loading after `probe:batch-complete` (e.g. missed events during listener churn). */
  const finalizeStaleProbeLoading = useCallback((ids: string[]) => {
    // A manual refresh finalized here will never deliver a result to clear
    // its marker; leaving it would block every later retry/refresh-all.
    // Go through updatePluginStates like the other mutators so the ref --
    // read by isPluginLoading and the next result in the same tick -- stays
    // in step, instead of losing this update behind a stale-ref overwrite.
    for (const id of ids) {
      if (pluginStatesRef.current[id]?.loading) {
        manualRefreshIdsRef.current.delete(id)
      }
    }
    updatePluginStates((prev) => {
      let changed = false
      const next = { ...prev }
      for (const id of ids) {
        const s = prev[id]
        if (!s?.loading) continue
        changed = true
        const hasData = Boolean(s.data)
        next[id] = {
          ...s,
          loading: false,
          error: s.error ?? (hasData ? null : "Probe did not return data"),
        }
      }
      return changed ? next : prev
    })
  }, [updatePluginStates])

  const clearSkippedAutomaticLoading = useCallback((ids: string[]) => {
    if (!ids.length) return
    updatePluginStates((prev) => {
      const next = { ...prev }
      for (const id of ids) {
        const s = prev[id]
        if (s?.loading && !manualRefreshIdsRef.current.has(id)) next[id] = { ...s, loading: false }
      }
      return next
    })
  }, [updatePluginStates])

  const handleProbeResult = useCallback(
    (output: PluginOutput) => {
      const errorMessage = getErrorMessage(output)
      const isManual = manualRefreshIdsRef.current.has(output.providerId)
      if (isManual) {
        manualRefreshIdsRef.current.delete(output.providerId)
      }

      const now = Date.now()
      updatePluginStates((prev) => {
        const existing = prev[output.providerId]
        return {
          ...prev,
          [output.providerId]: {
            data: errorMessage ? (existing?.data ?? null) : keepLastKnownLines(output, existing?.data),
            loading: false,
            error: errorMessage,
            lastManualRefreshAt: isManual
              ? now
              : existing?.lastManualRefreshAt ?? null,
            lastUpdatedAt: errorMessage ? (existing?.lastUpdatedAt ?? null) : now,
          },
        }
      })

      onProbeResult?.(output)
    },
    [getErrorMessage, onProbeResult, updatePluginStates]
  )

  return {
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
  }
}
