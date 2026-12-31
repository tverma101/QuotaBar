import { create } from "zustand"

/** Tracks settings load and write failures separately so notices report accurate recovery guidance. */
export const useSettingsSaveStore = create<{
  failed: boolean
  loadFailed: boolean
  setFailed: (failed: boolean) => void
  setLoadFailed: (loadFailed: boolean) => void
}>((set, get) => ({
  failed: false,
  loadFailed: false,
  setFailed: (failed) => {
    if (get().failed !== failed) set({ failed })
  },
  setLoadFailed: (loadFailed) => {
    if (get().loadFailed !== loadFailed) set({ loadFailed })
  },
}))
