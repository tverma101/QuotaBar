import { useEffect, useState } from "react"
import { invoke, isTauri } from "@tauri-apps/api/core"
import { listen } from "@tauri-apps/api/event"
import { loadPersistUsageHistory, watchPersistUsageHistory } from "@/lib/settings"
import type { UsageDailyRow } from "@/lib/usage-daily"

export function useRetainedSpend(active: boolean, days: number) {
  const [loaded, setLoaded] = useState<{ days: number; rows: UsageDailyRow[] } | null>(null)
  const [failed, setFailed] = useState(false)
  const [savedRevision, setSavedRevision] = useState(0)
  useEffect(() => {
    if (!active || !isTauri()) return
    const refresh = () => setSavedRevision((revision) => revision + 1)
    const listeners = [
      listen<string | null>("usage-daily:updated", (event) => {
        if (event?.payload === "cleared") setLoaded(null)
        refresh()
      }),
      watchPersistUsageHistory(() => {
        setLoaded(null)
        refresh()
      }),
    ]
    for (const listener of listeners) {
      void listener.catch((error) => console.error("Watch retained spend:", error))
    }
    return () => {
      for (const listener of listeners) void listener.then((unlisten) => unlisten(), () => {})
    }
  }, [active])
  useEffect(() => {
    if (!active || !isTauri()) return
    let cancelled = false
    const timer = window.setTimeout(() => {
      void (async () => {
        try {
          const enabled = await loadPersistUsageHistory()
          if (cancelled) return
          const data = enabled ? await invoke<UsageDailyRow[]>("list_usage_daily", { days }) : null
          if (!cancelled) {
            setLoaded(data ? { days, rows: data } : null)
            setFailed(false)
          }
        } catch (error) {
          console.error("Read retained spend:", error)
          if (!cancelled) setFailed(true)
        }
      })()
    }, 200)
    return () => {
      cancelled = true
      window.clearTimeout(timer)
    }
  }, [active, days, savedRevision])
  return { rows: loaded && loaded.days >= days ? loaded.rows : null, failed }
}
