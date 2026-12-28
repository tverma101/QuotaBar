import { create } from "zustand"
import {
  loadAlwaysShowPacing, loadShowTurnedOffUsage, loadTraySnooze,
  saveAlwaysShowPacing, saveShowTurnedOffUsage, saveTraySnooze,
} from "@/lib/settings"
import { DEFAULT_TRAY_SNOOZE, type TraySnoozePreferences } from "@/lib/tray-snooze-preferences"

const defaults = { alwaysShowPacing: false, showTurnedOffUsage: true, traySnooze: DEFAULT_TRAY_SNOOZE }

export const useUsagePresentationStore = create<{
  alwaysShowPacing: boolean
  showTurnedOffUsage: boolean
  traySnooze: TraySnoozePreferences
  restore: () => Promise<void>
  reset: () => void
  setAlwaysShowPacing: (value: boolean) => Promise<void>
  setShowTurnedOffUsage: (value: boolean) => Promise<void>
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
      const [alwaysShowPacing, showTurnedOffUsage, traySnooze] = await Promise.all([
        loadAlwaysShowPacing(), loadShowTurnedOffUsage(), loadTraySnooze(),
      ])
      if (revision === restoring) set({ alwaysShowPacing, showTurnedOffUsage, traySnooze })
    },
    reset: () => {
      revision += 1
      resetGeneration += 1
      set(defaults)
    },
    setAlwaysShowPacing: (alwaysShowPacing) =>
      edit(() => saveAlwaysShowPacing(alwaysShowPacing), () => set({ alwaysShowPacing })),
    setShowTurnedOffUsage: (showTurnedOffUsage) =>
      edit(() => saveShowTurnedOffUsage(showTurnedOffUsage), () => set({ showTurnedOffUsage })),
    updateTraySnooze: (update) => {
      let next: TraySnoozePreferences
      return edit(() => {
        next = update(get().traySnooze)
        return saveTraySnooze(next)
      }, () => set({ traySnooze: next }))
    },
  }
})
