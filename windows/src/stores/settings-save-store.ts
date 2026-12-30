import { create } from "zustand"

/** Whether the latest settings write failed. Every settings save reports here. */
export const useSettingsSaveStore = create<{
  failed: boolean
  setFailed: (failed: boolean) => void
}>((set, get) => ({
  failed: false,
  setFailed: (failed) => {
    if (get().failed !== failed) set({ failed })
  },
}))
