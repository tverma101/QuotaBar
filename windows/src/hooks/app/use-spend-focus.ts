import { saveTotalSpendMetric } from "@/lib/settings"
import { metricFromStored, metricToStored, otherMetric, type TotalSpendMetric } from "@/lib/total-spend"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"

/** The metric in focus, shared by the dashboard's spend card and Usage History, and how to swap it. */
export function useSpendFocus(): { focus: TotalSpendMetric; swapFocus: () => void } {
  const stored = useAppPreferencesStore((s) => s.totalSpendMetric)
  const setStored = useAppPreferencesStore((s) => s.setTotalSpendMetric)
  const focus = metricFromStored(stored)
  const swapFocus = () => {
    const next = metricToStored(otherMetric(focus))
    setStored(next)
    void saveTotalSpendMetric(next).catch((e) => console.error("saveTotalSpendMetric:", e))
  }
  return { focus, swapFocus }
}
