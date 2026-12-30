import { useCallback, useEffect } from "react"
import { invoke, isTauri } from "@tauri-apps/api/core"
import { sendNotificationAsync } from "@/lib/notification"
import { loadPersistUsageHistory } from "@/lib/settings"
import type { UsageDailyRow } from "@/lib/usage-daily"
import { computeRollingRollup, type WeeklyRollupResult } from "@/lib/weekly-rollup"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"

/** Local log scans finish shortly after a refresh. */
const SETTLE_MS = 32_000
const REPEAT_AFTER_MS = 7 * 24 * 60 * 60_000
const LAST_ALERT_KEY = "quotabar.spendSpike.lastAlertAt"

/** Checks weekly spend after refreshes, in both layouts. Alerts at most once a week. */
export function useSpendSpikeAlert(refreshStamp: string) {
  const enabled = useAppPreferencesStore((s) => s.usageSpikeAlertEnabled)
  const thresholdPct = useAppPreferencesStore((s) => s.usageSpikeAlertThresholdPct)
  const sound = useAppPreferencesStore((s) => s.usageAlertSound)

  const checkSpendSpike = useCallback(
    (rollup: WeeklyRollupResult | null) => {
      if (!enabled || !rollup || rollup.windowDays !== 7) return
      const pct = rollup.costDeltaPct
      const cost = rollup.current.costUsd
      if (pct == null || pct < thresholdPct || cost < 1) return

      const lastAlertAt = Number(localStorage.getItem(LAST_ALERT_KEY) ?? 0)
      if (Date.now() - lastAlertAt < REPEAT_AFTER_MS) return
      localStorage.setItem(LAST_ALERT_KEY, String(Date.now()))

      void sendNotificationAsync({
        title: "Usage Alert",
        body: `Estimated 7-day spend ~$${cost.toFixed(2)} is up ${pct}% vs the prior 7 days (local logs).`,
        sound,
      }).catch((error) => {
        console.error("Failed to send spend spike alert:", error)
      })
    },
    [enabled, sound, thresholdPct],
  )

  useEffect(() => {
    if (!enabled || !refreshStamp || !isTauri()) return
    const timer = setTimeout(() => {
      void (async () => {
        if (!(await loadPersistUsageHistory())) return
        const rows = await invoke<UsageDailyRow[]>("list_usage_daily", { days: 60 })
        checkSpendSpike(computeRollingRollup(rows, 7))
      })().catch((error) => console.error("Failed to check weekly spend:", error))
    }, SETTLE_MS)
    return () => clearTimeout(timer)
  }, [checkSpendSpike, enabled, refreshStamp])

  return { checkSpendSpike }
}
