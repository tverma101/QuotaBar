import { useEffect } from "react"
import { create } from "zustand"
import { loadLocalModelNames, saveLocalModelNames } from "@/lib/settings"

export type LocalModelName = { source: string; model: string; name: string }
type State = {
  entries: LocalModelName[]
  status: "idle" | "loading" | "ready" | "error"
  load: () => Promise<void>
  save: (source: string, model: string, name: string | null) => Promise<void>
}

export function validModelName(value: string) {
  const text = value.trim()
  return text.length > 0 && [...text].length <= 80 && !/\p{Cc}/u.test(text)
}

export const useModelNames = create<State>((set, get) => ({
  entries: [],
  status: "idle",
  async load() {
    if (get().status === "loading" || get().status === "ready") return
    set({ status: "loading" })
    try {
      const data = await loadLocalModelNames()
      if (!Array.isArray(data) || !data.every(entry => typeof entry?.source === "string" &&
        typeof entry?.model === "string" && typeof entry?.name === "string" && validModelName(entry.name))) {
        throw new Error("Unexpected local model names")
      }
      set({ status: "ready", entries: data })
    } catch (error) {
      console.error("Couldn’t load display names", error)
      set({ status: "error" })
    }
  },
  async save(source, model, name) {
    if (get().status !== "ready" || !source || !model || (name != null && !validModelName(name))) {
      throw new Error("Cannot save this name")
    }
    const entries = await saveLocalModelNames(source, model, name?.trim() ?? null)
    set({ entries })
  },
}))

/** One settings read across cards, reports, and subsequent openings. */
export function useModelLabels(source: string) {
  const entries = useModelNames(s => s.entries)
  const load = useModelNames(s => s.load)
  useEffect(() => { void load() }, [load])
  return (model: string, fallback: string) =>
    entries.find(entry => entry.source === source && entry.model === model)?.name ?? fallback
}
