import { useCallback, useEffect, useRef } from "react"
import { listen, type UnlistenFn } from "@tauri-apps/api/event"
import { invoke } from "@tauri-apps/api/core"
import type { PluginOutput, ProbeTarget } from "@/lib/plugin-types"

type ProbeResult = {
  batchId: string
  output: PluginOutput
}

type ProbeBatchComplete = {
  batchId: string
}

type ProbeBatchStarted = {
  batchId: string
  pluginIds: string[]
}

type UseProbeEventsOptions = {
  onResult: (output: PluginOutput) => void
  // `null` = the batch finished by the backend but unknown to this hook
  // (e.g. the startup refresh, or a batch started before listeners attached);
  // the caller should finalize every still-loading plugin.
  onBatchComplete: (pluginIds: string[] | null) => void
  getProbeTargets?: (pluginIds?: string[]) => ProbeTarget[] | undefined
}

export function useProbeEvents({ onResult, onBatchComplete, getProbeTargets }: UseProbeEventsOptions) {
  const activeBatchIds = useRef<Set<string>>(new Set())
  const completedBatchIds = useRef<Set<string>>(new Set())
  const batchPluginIdsRef = useRef<Map<string, string[]>>(new Map())
  const unlisteners = useRef<UnlistenFn[]>([])
  const listenersReadyRef = useRef<Promise<void> | null>(null)
  const listenersReadyResolveRef = useRef<(() => void) | null>(null)
  // Callbacks change identity on ordinary settings edits. Route events
  // through refs so listeners register once instead of being torn down and
  // re-registered (async) mid-batch, which would drop events emitted in
  // the gap and leave providers loading indefinitely.
  const onResultRef = useRef(onResult)
  onResultRef.current = onResult
  const onBatchCompleteRef = useRef(onBatchComplete)
  onBatchCompleteRef.current = onBatchComplete

  useEffect(() => {
    let cancelled = false

    // Create the promise that will resolve when listeners are ready
    listenersReadyRef.current = new Promise<void>((resolve) => {
      listenersReadyResolveRef.current = resolve
    })

    const setup = async () => {
      let resultUnlisten: UnlistenFn | undefined
      try {
        resultUnlisten = await listen<ProbeResult>("probe:result", (event) => {
          // Backend-initiated batches (e.g. the startup refresh) are never in
          // activeBatchIds; their results are still authoritative, so apply them
          // instead of leaving the provider stuck on its loading skeleton.
          // Results arriving after a batch already completed stay dropped.
          if (completedBatchIds.current.has(event.payload.batchId)) return
          onResultRef.current(event.payload.output)
        })

        if (cancelled) {
          resultUnlisten()
          return
        }

        const completeUnlisten = await listen<ProbeBatchComplete>(
          "probe:batch-complete",
          (event) => {
            if (activeBatchIds.current.delete(event.payload.batchId)) {
              if (completedBatchIds.current.size > 200) completedBatchIds.current.clear()
              completedBatchIds.current.add(event.payload.batchId)
              const ids = batchPluginIdsRef.current.get(event.payload.batchId) ?? []
              batchPluginIdsRef.current.delete(event.payload.batchId)
              onBatchCompleteRef.current(ids)
            } else {
              // Unknown batch (backend-initiated or started before listeners
              // attached): any plugin still showing loading is stale.
              onBatchCompleteRef.current(null)
            }
          }
        )

        if (cancelled) {
          resultUnlisten()
          completeUnlisten()
          return
        }

        unlisteners.current.push(resultUnlisten, completeUnlisten)
        resultUnlisten = undefined
      } catch (error) {
        try {
          resultUnlisten?.()
        } catch (cleanupError) {
          console.error("Failed to clean up probe listener:", cleanupError)
        }
        console.error("Failed to register probe listeners:", error)
      } finally {
        // Never leave startBatch waiting on a listener registration that
        // failed or was torn down: probes can still run, only events may drop.
        if (!cancelled) listenersReadyResolveRef.current?.()
      }
    }

    void setup()

    return () => {
      cancelled = true
      listenersReadyResolveRef.current?.()
      listenersReadyResolveRef.current = null
      listenersReadyRef.current = null
      unlisteners.current.forEach((unlisten) => unlisten())
      unlisteners.current = []
    }
  }, [])

  const startBatch = useCallback(async (pluginIds?: string[], refreshHistory?: true) => {
    // Wait for listeners to be ready before starting the batch
    if (listenersReadyRef.current) {
      await listenersReadyRef.current
    }

    const batchId =
      typeof crypto !== "undefined" && "randomUUID" in crypto
        ? crypto.randomUUID()
        : `batch-${Date.now()}-${Math.random().toString(16).slice(2)}`

    activeBatchIds.current.add(batchId)
    const probeTargets = getProbeTargets?.(pluginIds)
    // Record the requested providers before invoking: the backend can emit
    // batch-complete before the start call returns (e.g. when every
    // requested plugin was filtered out), and completion must still
    // finalize loading for those providers.
    const intendedPluginIds = probeTargets
      ? probeTargets.map((target) => target.instanceId)
      : pluginIds ?? []
    batchPluginIdsRef.current.set(batchId, intendedPluginIds)
    const args = probeTargets
      ? { batchId, pluginIds, probeTargets }
      : pluginIds
        ? { batchId, pluginIds }
        : { batchId }
    try {
      const result = await invoke<ProbeBatchStarted>("start_probe_batch", refreshHistory
        ? { ...args, refreshHistory }
        : args)
      if (!activeBatchIds.current.has(batchId)) {
        // Batch already completed (and was finalized above); do not
        // resurrect its plugin ids.
        batchPluginIdsRef.current.delete(batchId)
      } else if (intendedPluginIds.length === 0) {
        batchPluginIdsRef.current.set(batchId, result.pluginIds)
      }
      return result.pluginIds
    } catch (error) {
      activeBatchIds.current.delete(batchId)
      batchPluginIdsRef.current.delete(batchId)
      throw error
    }
  }, [getProbeTargets])

  return { startBatch }
}
