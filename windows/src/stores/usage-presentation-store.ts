import { create } from "zustand"
import {
  loadAlwaysShowPacing, loadCostFocusedCards, loadShowProviderBreakdown, loadShowTurnedOffUsage, loadTotalSpendPeriods, loadTraySnooze,
  saveAlwaysShowPacing, saveCostFocusedCards, saveShowProviderBreakdown, saveShowTurnedOffUsage, saveTotalSpendPeriods, saveTraySnooze,
} from "@/lib/settings"
import { DEFAULT_TRAY_SNOOZE, type TraySnoozePreferences } from "@/lib/tray-snooze-preferences"
import type { SpendPeriods } from "@/lib/spend-periods"

const defaults = {
  alwaysShowPacing: false, showTurnedOffUsage: true, showProviderBreakdown: false,
  /** Provider cards switched to API cost; the rest lead with tokens. */
  costFocusedCards: [] as string[],
  spendPeriods: null as SpendPeriods | null, traySnooze: DEFAULT_TRAY_SNOOZE,
}

export const useUsagePresentationStore = create<{
  alwaysShowPacing: boolean
  showTurnedOffUsage: boolean
  showProviderBreakdown: boolean
  costFocusedCards: string[]
  spendPeriods: SpendPeriods | null
  traySnooze: TraySnoozePreferences
  restore: () => Promise<void>
  reset: () => void
  setAlwaysShowPacing: (value: boolean) => Promise<void>
  setShowTurnedOffUsage: (value: boolean) => Promise<void>
  setShowProviderBreakdown: (value: boolean) => Promise<void>
  swapCardFocus: (providerId: string) => Promise<void>
  updateSpendPeriods: (update: (periods: SpendPeriods | null) => SpendPeriods | null) => Promise<void>
  updateTraySnooze: (edit: (current: TraySnoozePreferences) => TraySnoozePreferences) => Promise<void>
}>((set, get) => {
  let revision = 0
  let resetGeneration = 0
  let pending = Promise.resolve()
  const edit = (save: () => Promise<void>, apply: () => void) => {
    revision += 1
    const generation = resetGeneration
    const revisionAtStart = pending.then(async () => {
      if (generation !== resetGeneration) return
      await save()
      if (generation === resetGeneration) apply()
    })
    pending = revisionAtStart.catch(() => {})
    return revisionAtStart
  }
  return {
    ...defaults,
    restore: async () => {
      const restoring = revision
      const [alwaysShowPacing, showTurnedOffUsage, showProviderBreakdown, costFocusedCards, spendPeriods, traySnooze] = await Promise.all([
        loadAlwaysShowPacing(), loadShowTurnedOffUsage(), loadShowProviderBreakdown(), loadCostFocusedCards(),
        loadTotalSpendPeriods(), loadTraySnooze(),
      ])
      if (revision === restoring) {
        set({ alwaysShowPacing, showTurnedOffUsage, showProviderBreakdown, costFocusedCards, spendPeriods, traySnooze })
      }
    },
    reset: () => {
      revision += 1
      resetGeneration += 1
      set({ ...defaults })
    },
    setAlwaysShowPacing: (alwaysShowPacing) =>
      edit(() => saveAlwaysShowPacing(alwaysShowPacing), () => set({ alwaysShowPacing })),
    setShowTurnedOffUsage: (showTurnedOffUsage) =>
      edit(() => saveShowTurnedOffUsage(showTurnedOffUsage), () => set({ showTurnedOffUsage })),
    setShowProviderBreakdown: (showProviderBreakdown) =>
      edit(() => saveShowProviderBreakdown(showProviderBreakdown), () => set({ showProviderBreakdown })),
    swapCardFocus: (providerId) => {
      let costFocusedCards: string[]
      return edit(() => {
        const current = get().costFocusedCards
        costFocusedCards = current.includes(providerId)
          ? current.filter((id) => id !== providerId) : [...current, providerId]
        return saveCostFocusedCards(costFocusedCards)
      }, () => set({ costFocusedCards }))
    },
    updateSpendPeriods: (update) => {
      let spendPeriods: SpendPeriods | null
      return edit(() => {
        spendPeriods = update(get().spendPeriods)
        return saveTotalSpendPeriods(spendPeriods)
      }, () => set({ spendPeriods }))
    },
    updateTraySnooze: (update) => {
      let next: TraySnoozePreferences
      return edit(() => {
        next = update(get().traySnooze)
        return saveTraySnooze(next)
      }, () => set({ traySnooze: next }))
    },
  }
})
