import { isHistoryPending } from "@/lib/probe-warnings"
import { probeStartFailedIds } from "@/lib/probe-start-error"
import { useCallback, useEffect, useRef, useState } from "react"
import { listen, type UnlistenFn } from "@tauri-apps/api/event"
import {
  getEnabledPluginIds,
  type AutoUpdateIntervalMinutes,
  type PluginSettings,
} from "@/lib/settings"
import { useAppPluginStore } from "@/stores/app-plugin-store"

/** Waits between retries after the app starts or wakes before the network is ready. */
const CONNECTION_RETRY_DELAYS_MS = [30_000, 90_000, 240_000]
/** Lets DNS and VPN routes settle after Windows reports that the network is back. */
const ONLINE_SETTLE_MS = 2_000

const isConnectionError = (error: string | null) =>
  error !== null && (isHistoryPending(error) || /check your connection|unable to connect|unreachable|timed out/i.test(error))

type UseProbeAutoUpdateArgs = {
  pluginSettings: PluginSettings | null
  autoUpdateInterval: AutoUpdateIntervalMinutes
  setLoadingForPlugins: (ids: string[]) => void
  setErrorForPlugins: (ids: string[], error: string) => void
  isPluginLoading: (id: string) => boolean
  getPluginError: (id: string) => string | null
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
  getPluginError,
  startBatch,
}: UseProbeAutoUpdateArgs) {
  const [autoUpdateNextAt, setAutoUpdateNextAt] = useState<number | null>(null)
  const [autoUpdateResetToken, setAutoUpdateResetToken] = useState(0)

  const pluginsMeta = useAppPluginStore((state) => state.pluginsMeta)
  // Key the timer effect on the enabled set (order-insensitive), the interval,
  // and the manual-reset token only. A new pluginSettings object with the same
  // enabled set (e.g. a tray-line edit) must not re-base the quota deadline.
  const enabledIds = pluginSettings ? getEnabledPluginIds(pluginSettings, pluginsMeta) : []
  const enabledKey = JSON.stringify([...enabledIds].sort())

  const enabledIdsRef = useRef(enabledIds)
  enabledIdsRef.current = enabledIds
  const callbacksRef = useRef({
    setLoadingForPlugins,
    setErrorForPlugins,
    isPluginLoading,
    getPluginError,
    startBatch,
  })
  callbacksRef.current = {
    setLoadingForPlugins,
    setErrorForPlugins,
    isPluginLoading,
    getPluginError,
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

      refresh(enabledIdsRef.current)
    }

    function refresh(ids: string[]) {
      const {
        isPluginLoading: isLoading,
        setLoadingForPlugins: markLoading,
        setErrorForPlugins: markError,
        startBatch: runBatch,
      } = callbacksRef.current
      const idleIds = ids.filter((id) => !isLoading(id))
      if (idleIds.length === 0) return

      markLoading(idleIds)
      runBatch(idleIds).catch((error) => {
        console.error("Failed to start auto-update batch:", error)
        markError(probeStartFailedIds(error, idleIds), "Failed to start probe")
      })
    }

    let retryTimer: ReturnType<typeof setTimeout> | undefined
    const retryFailedConnections = () => {
      const { getPluginError: errorFor } = callbacksRef.current
      const failed = enabledIdsRef.current.filter((id) => isConnectionError(errorFor(id)))
      if (failed.length > 0) refresh(failed)
    }
    const scheduleConnectionRetries = (attempt = 0) => {
      clearTimeout(retryTimer)
      if (attempt >= CONNECTION_RETRY_DELAYS_MS.length) return
      retryTimer = setTimeout(() => {
        retryFailedConnections()
        scheduleConnectionRetries(attempt + 1)
      }, CONNECTION_RETRY_DELAYS_MS[attempt])
    }
    let onlineTimer: ReturnType<typeof setTimeout> | undefined
    const onOnline = () => {
      clearTimeout(onlineTimer)
      onlineTimer = setTimeout(() => {
        checkDeadlines()
        retryFailedConnections()
      }, ONLINE_SETTLE_MS)
      scheduleConnectionRetries()
    }

    schedule()
    scheduleConnectionRetries()
    window.addEventListener("online", onOnline)
    window.addEventListener("focus", checkDeadlines)
    document.addEventListener("visibilitychange", checkDeadlines)
    let cancelled = false
    let unlistenResume: UnlistenFn | undefined
    void listen("refresh:power-resume", () => {
      if (cancelled) return
      checkDeadlines()
      scheduleConnectionRetries()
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
      clearTimeout(retryTimer)
      clearTimeout(onlineTimer)
      window.removeEventListener("online", onOnline)
      window.removeEventListener("focus", checkDeadlines)
      document.removeEventListener("visibilitychange", checkDeadlines)
    }
  }, [autoUpdateInterval, autoUpdateResetToken, enabledKey])

  const resetAutoUpdateSchedule = useCallback(() => {
    if (!pluginSettings) return
    const currentEnabledIds = getEnabledPluginIds(
      pluginSettings,
      useAppPluginStore.getState().pluginsMeta,
    )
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
