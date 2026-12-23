import { create } from "zustand"
import { loadAlwaysUpdate, saveAlwaysUpdate } from "@/lib/settings"

/** Whether ready updates install without asking. Null until the saved choice has loaded. */
export const useAlwaysUpdateStore = create<{
  alwaysUpdate: boolean | null
  load: () => Promise<void>
  save: (value: boolean) => Promise<void>
}>((set) => ({
  alwaysUpdate: null,
  load: async () => {
    try {
      set({ alwaysUpdate: await loadAlwaysUpdate() })
    } catch (error) {
      console.error("Load Always Update failed:", error)
      set({ alwaysUpdate: false })
    }
  },
  save: async (value) => {
    await saveAlwaysUpdate(value)
    set({ alwaysUpdate: value })
  },
}))
