import { probeStartFailedIds } from "@/lib/probe-start-error"
import { useCallback, useEffect, useRef, useState } from "react"
import { listen, type UnlistenFn } from "@tauri-apps/api/event"
import {
  getEnabledPluginIds,
  type AutoUpdateIntervalMinutes,
  type PluginSettings,
} from "@/lib/settings"

type UseProbeAutoUpdateArgs = {
  pluginSettings: PluginSettings | null
  autoUpdateInterval: AutoUpdateIntervalMinutes
  setLoadingForPlugins: (ids: string[]) => void
  setErrorForPlugins: (ids: string[], error: string) => void
  isPluginLoading: (id: string) => boolean
  startBatch: (pluginIds?: string[]) => Promise<string[] | undefined>
}

function nextLocalMidnight(now: number) {
  const next = new Date(now)
  next.setHours(24, 0, 0, 0)
  return next.getTime()
}

export function useProbeAutoUpdate({
  pluginSettings,
  autoUpdateInterval,
  setLoadingForPlugins,
  setErrorForPlugins,
  isPluginLoading,
  startBatch,
}: UseProbeAutoUpdateArgs) {
  const [autoUpdateNextAt, setAutoUpdateNextAt] = useState<number | null>(null)
  const [autoUpdateResetToken, setAutoUpdateResetToken] = useState(0)

  // Key the timer effect on the enabled set (order-insensitive), the interval,
  // and the manual-reset token only. A new pluginSettings object with the same
  // enabled set (e.g. a tray-line edit) must not re-base the quota deadline.
  const enabledIds = pluginSettings ? getEnabledPluginIds(pluginSettings) : []
  const enabledKey = JSON.stringify([...enabledIds].sort())

  const enabledIdsRef = useRef(enabledIds)
  enabledIdsRef.current = enabledIds
  const callbacksRef = useRef({
    setLoadingForPlugins,
    setErrorForPlugins,
    isPluginLoading,
    startBatch,
  })
  callbacksRef.current = {
    setLoadingForPlugins,
    setErrorForPlugins,
    isPluginLoading,
    startBatch,
  }

  useEffect(() => {
    if (enabledIdsRef.current.length === 0) {
      setAutoUpdateNextAt(null)
      return
    }

    const intervalMs = autoUpdateInterval * 60_000
    let nextQuota = Date.now() + intervalMs
    let midnight = nextLocalMidnight(Date.now())
    let timer: ReturnType<typeof setTimeout>
    setAutoUpdateNextAt(nextQuota)

    const schedule = () => {
      clearTimeout(timer)
      timer = setTimeout(checkDeadlines, Math.max(0, Math.min(nextQuota, midnight) - Date.now()))
    }

    function checkDeadlines() {
      const now = Date.now()
      const quotaDue = now >= nextQuota
      const midnightDue = now >= midnight
      midnight = nextLocalMidnight(now)
      if (quotaDue) {
        nextQuota = now + intervalMs
        setAutoUpdateNextAt(nextQuota)
      }
      schedule()
      if (!quotaDue && !midnightDue) return

      const {
        isPluginLoading: isLoading,
        setLoadingForPlugins: markLoading,
        setErrorForPlugins: markError,
        startBatch: runBatch,
      } = callbacksRef.current
      const idleIds = enabledIdsRef.current.filter((id) => !isLoading(id))
      if (idleIds.length === 0) return

      markLoading(idleIds)
      runBatch(idleIds).catch((error) => {
        console.error("Failed to start auto-update batch:", error)
        markError(probeStartFailedIds(error, idleIds), "Failed to start probe")
      })
    }

    schedule()
    window.addEventListener("focus", checkDeadlines)
    document.addEventListener("visibilitychange", checkDeadlines)
    let cancelled = false
    let unlistenResume: UnlistenFn | undefined
    void listen("refresh:power-resume", () => {
      if (!cancelled) checkDeadlines()
    })
      .then((unlisten) => {
        if (cancelled) unlisten()
        else unlistenResume = unlisten
      })
      .catch((error) => console.error("Failed to listen for Windows power resume:", error))
    return () => {
      cancelled = true
      unlistenResume?.()
      clearTimeout(timer)
      window.removeEventListener("focus", checkDeadlines)
      document.removeEventListener("visibilitychange", checkDeadlines)
    }
  }, [autoUpdateInterval, autoUpdateResetToken, enabledKey])

  const resetAutoUpdateSchedule = useCallback(() => {
    if (!pluginSettings) return
    const currentEnabledIds = getEnabledPluginIds(pluginSettings)
    /* v8 ignore start */
    if (currentEnabledIds.length === 0) {
      setAutoUpdateNextAt(null)
      return
    }
    /* v8 ignore stop */

    setAutoUpdateNextAt(Date.now() + autoUpdateInterval * 60_000)
    setAutoUpdateResetToken((value) => value + 1)
  }, [autoUpdateInterval, pluginSettings])

  return {
    autoUpdateNextAt,
    setAutoUpdateNextAt,
    resetAutoUpdateSchedule,
  }
}
