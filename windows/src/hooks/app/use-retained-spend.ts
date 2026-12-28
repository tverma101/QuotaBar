import { useEffect, useState } from "react"
import { invoke, isTauri } from "@tauri-apps/api/core"
import { listen } from "@tauri-apps/api/event"
import { loadPersistUsageHistory } from "@/lib/settings"
import type { UsageDailyRow } from "@/lib/usage-daily"

export function useRetainedSpend(active: boolean, liveRevision: unknown) {
  const [rows, setRows] = useState<UsageDailyRow[] | null>(null)
  const [failed, setFailed] = useState(false)
  const [savedRevision, setSavedRevision] = useState(0)
  useEffect(() => {
    if (!active || !isTauri()) return
    const listener = listen("usage-daily:updated", () => setSavedRevision((revision) => revision + 1))
    void listener.catch((error) => console.error("Watch retained spend:", error))
    return () => { void listener.then((unlisten) => unlisten(), () => {}) }
  }, [active])
  useEffect(() => {
    if (!active || !isTauri()) return
    let cancelled = false
    const timer = window.setTimeout(() => {
      void (async () => {
        try {
          const enabled = await loadPersistUsageHistory()
          if (cancelled) return
          const data = enabled ? await invoke<UsageDailyRow[]>("list_usage_daily", { days: 30 }) : null
          if (!cancelled) {
            setRows(data)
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
  }, [active, liveRevision, savedRevision])
  return { rows, failed }
}
