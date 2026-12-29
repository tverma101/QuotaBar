import { create } from "zustand"
import {
  loadAlwaysShowPacing, loadShowTurnedOffUsage, loadTotalSpendPeriods, loadTraySnooze,
  saveAlwaysShowPacing, saveShowTurnedOffUsage, saveTotalSpendPeriods, saveTraySnooze,
  loadHiddenHistorySources, saveHiddenHistorySources,
} from "@/lib/settings"
import { DEFAULT_TRAY_SNOOZE, type TraySnoozePreferences } from "@/lib/tray-snooze-preferences"
import type { SpendPeriods } from "@/lib/spend-periods"

const defaults = {
  alwaysShowPacing: false, showTurnedOffUsage: true,
  spendPeriods: null as SpendPeriods | null, traySnooze: DEFAULT_TRAY_SNOOZE,
  hiddenHistorySources: [] as string[],
}

export const useUsagePresentationStore = create<{
  alwaysShowPacing: boolean
  showTurnedOffUsage: boolean
  spendPeriods: SpendPeriods | null
  traySnooze: TraySnoozePreferences
  hiddenHistorySources: string[]
  restore: () => Promise<void>
  reset: () => void
  setAlwaysShowPacing: (value: boolean) => Promise<void>
  setShowTurnedOffUsage: (value: boolean) => Promise<void>
  updateSpendPeriods: (update: (periods: SpendPeriods | null) => SpendPeriods | null) => Promise<void>
  updateTraySnooze: (edit: (current: TraySnoozePreferences) => TraySnoozePreferences) => Promise<void>
  setHistorySourceVisible: (id: string, visible: boolean) => Promise<void>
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
      const [alwaysShowPacing, showTurnedOffUsage, spendPeriods, traySnooze, hiddenHistorySources] = await Promise.all([
        loadAlwaysShowPacing(), loadShowTurnedOffUsage(), loadTotalSpendPeriods(), loadTraySnooze(), loadHiddenHistorySources(),
      ])
      if (revision === restoring) set({ alwaysShowPacing, showTurnedOffUsage, spendPeriods, traySnooze, hiddenHistorySources })
    },
    reset: () => {
      revision += 1
      resetGeneration += 1
      // Visibility of retained usage is a local privacy choice.
      set({ ...defaults, hiddenHistorySources: get().hiddenHistorySources })
    },
    setAlwaysShowPacing: (alwaysShowPacing) =>
      edit(() => saveAlwaysShowPacing(alwaysShowPacing), () => set({ alwaysShowPacing })),
    setShowTurnedOffUsage: (showTurnedOffUsage) =>
      edit(() => saveShowTurnedOffUsage(showTurnedOffUsage), () => set({ showTurnedOffUsage })),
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
    setHistorySourceVisible: (id, visible) => {
      let hiddenHistorySources: string[]
      return edit(() => {
        const hidden = new Set(get().hiddenHistorySources)
        if (visible) hidden.delete(id)
        else hidden.add(id)
        hiddenHistorySources = [...hidden]
        return saveHiddenHistorySources(hiddenHistorySources)
      }, () => set({ hiddenHistorySources }))
    },
  }
})
