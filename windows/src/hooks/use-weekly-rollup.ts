import { useCallback, useEffect, useRef, useState } from "react"
import { invoke } from "@tauri-apps/api/core"
import { isTauri } from "@tauri-apps/api/core"
import type { UsageDailyRow } from "@/lib/usage-daily"
import {
  computeRollingRollup,
  rollingWindowDays,
  type WeeklyRollupResult,
} from "@/lib/weekly-rollup"

export function useWeeklyRollup(persistEnabled: boolean) {
  const [dailyRows, setDailyRows] = useState<UsageDailyRow[]>([])
  const [rollup, setRollup] = useState<WeeklyRollupResult | null>(null)
  const [rollup30, setRollup30] = useState<WeeklyRollupResult | null>(null)
  const debounceRef = useRef<number | null>(null)

  const reload = useCallback(async () => {
    if (!isTauri() || !persistEnabled) {
      setDailyRows([])
      setRollup(null)
      setRollup30(null)
      return
    }
    try {
      const now = new Date()
      const { current, prior } = rollingWindowDays(30, now)
      const rows = await invoke<UsageDailyRow[]>("list_usage_daily_window", {
        firstDay: prior.startDay,
        lastDay: current.endDay,
      })
      setDailyRows(rows)
      setRollup(computeRollingRollup(rows, 7, now))
      setRollup30(computeRollingRollup(rows, 30, now))
    } catch (e) {
      console.error("list_usage_daily_window:", e)
      setDailyRows([])
      setRollup(null)
      setRollup30(null)
    }
  }, [persistEnabled])

  const scheduleReload = useCallback(() => {
    if (debounceRef.current !== null) clearTimeout(debounceRef.current)
    debounceRef.current = window.setTimeout(() => {
      debounceRef.current = null
      void reload()
    }, 32_000)
  }, [reload])

  useEffect(() => {
    void reload()
    return () => {
      if (debounceRef.current !== null) clearTimeout(debounceRef.current)
    }
  }, [reload])

  return { dailyRows, rollup, rollup30, reload, scheduleReload }
}
