import { create } from "zustand"
import { loadAlwaysUpdate, saveAlwaysUpdate } from "@/lib/settings"

let loading: Promise<void> | undefined

/** The app and both settings layouts share a single authoritative choice. */
export const useAlwaysUpdateStore = create<{
  alwaysUpdate: boolean | null
  saving: boolean
  load: () => Promise<void>
  save: (value: boolean) => Promise<void>
}>((set, get) => ({
  alwaysUpdate: null,
  saving: false,
  load: async () => {
    if (get().alwaysUpdate !== null) return
    if (!loading) {
      loading = loadAlwaysUpdate().then((value) => {
        // A user action or a settings reset may have completed during the read.
        if (get().alwaysUpdate === null) set({ alwaysUpdate: value })
      }).catch((error) => {
        console.error("Load Always Update failed:", error)
        if (get().alwaysUpdate === null) set({ alwaysUpdate: false })
      }).finally(() => { loading = undefined })
    }
    await loading
  },
  save: async (value) => {
    if (get().saving) throw new Error("An update preference is already being saved")
    set({ saving: true })
    try {
      await saveAlwaysUpdate(value)
      set({ alwaysUpdate: value })
    } finally {
      set({ saving: false })
    }
  },
}))
