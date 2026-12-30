import { invoke } from "@tauri-apps/api/core"
import { create } from "zustand"
import {
  speedScanWindow,
  type SpeedFocus,
  type SpeedPeriod,
  type SpeedReport,
  type SpeedSource,
  type SpeedScanWindow,
} from "@/lib/generation-speed"
import {
  loadTokenSpeedModelLimit,
  loadTokenSpeedView,
  saveTokenSpeedModelLimit,
  saveTokenSpeedView,
  type TokenSpeedModelLimit,
  type TokenSpeedView,
} from "@/lib/settings"

/** A result younger than this is shown without a new scan when the screen reopens. */
const FRESH_MS = 20_000

type GenerationSpeedState = {
  report: SpeedReport | null
  /** When the kept report was read; every period ends here. */
  scannedAt: Date | null
  scannedSources: string
  scannedDays: number
  loading: boolean
  failed: boolean
  focus: SpeedFocus
  period: SpeedPeriod
  modelLimit: TokenSpeedModelLimit | null
  /** Reads local timing unless the kept result is fresh and covers the same sources. */
  load: (sources: SpeedSource[], force?: boolean, days?: number) => Promise<void>
  restoreView: () => Promise<void>
  setFocus: (focus: SpeedFocus) => void
  setPeriod: (period: SpeedPeriod) => void
  setModelLimit: (limit: TokenSpeedModelLimit) => Promise<void>
}

type Scan = { key: string; sources: SpeedSource[]; now: Date; days: number; window: SpeedScanWindow }

/** Keeps the latest Token Speed report across visits, so reopening the screen shows it at once. */
export const useGenerationSpeedStore = create<GenerationSpeedState>((set, get) => {
  let requested: Scan | undefined
  let scanning: Promise<void> | undefined
  let restoring: Promise<void> | undefined
  let viewRevision = 0
  let modelLimitEdits = 0

  const runScans = async () => {
    while (requested) {
      const scan = requested
      let result: SpeedReport | undefined
      let failure: unknown
      try {
        result = await invoke<SpeedReport>("scan_generation_speed", { window: scan.window, sources: scan.sources })
      } catch (error) {
        failure = error
      }
      // Providers can change while the native reader is busy. Keep only the latest request.
      if (requested !== scan) continue

      requested = undefined
      scanning = undefined
      if (result) {
        set({ report: result, scannedAt: scan.now, scannedSources: scan.key, scannedDays: scan.days, loading: false, failed: false })
      } else {
        console.error("Read local timing:", failure)
        set({ loading: false, failed: true })
      }
      return
    }
    scanning = undefined
  }

  const editView = (changes: Partial<TokenSpeedView>) => {
    const revision = ++viewRevision
    // Enqueue the partial edit immediately, in the same settings queue as
    // Reset All. Merge on disk instead of persisting an unhydrated default.
    const saved = saveTokenSpeedView(changes)
    set(changes)
    void saved.then((view) => {
      if (revision === viewRevision) set(view)
    }).catch((error) => console.error("saveTokenSpeedView:", error))
  }

  return {
    report: null,
    scannedAt: null,
    scannedSources: "",
    scannedDays: 0,
    loading: false,
    failed: false,
    focus: "speed",
    period: "7 Days",
    modelLimit: null,
    load: async (sources, force = false, days = 30) => {
      const now = new Date()
      const distinct = [...new Set(sources)]
      const key = [...distinct].sort().join()
      const window = speedScanWindow(now, days)
      if (requested?.key === key && requested.days >= days && requested.window.todayMs === window.todayMs) return scanning

      const { scannedAt, scannedSources, scannedDays, failed } = get()
      const fresh =
        !failed && scannedAt != null && scannedSources === key && scannedDays >= days &&
        now.getTime() - scannedAt.getTime() < FRESH_MS && scannedAt.toDateString() === now.toDateString()
      if (fresh && !force) {
        // Reusing a cached result is also a new source selection. Drop a pending
        // scan for another selection so it cannot replace this report or mark it failed.
        if (requested) {
          requested = undefined
          set({ loading: false })
        }
        return
      }

      requested = { key, sources: distinct, now, days, window }
      set({ loading: true })
      scanning ??= Promise.resolve().then(runScans)
      return scanning
    },
    restoreView: () => {
      if (restoring) return restoring
      const revision = ++viewRevision
      const limitRevision = modelLimitEdits
      restoring = Promise.all([
        loadTokenSpeedView().catch((error) => console.error("loadTokenSpeedView:", error)),
        loadTokenSpeedModelLimit().catch((error) => console.error("loadTokenSpeedModelLimit:", error)),
      ]).then(([view, modelLimit]) => {
        restoring = undefined
        set({
          ...(revision === viewRevision ? view : {}),
          ...(modelLimit !== undefined && limitRevision === modelLimitEdits ? { modelLimit } : {}),
        })
      })
      return restoring
    },
    setModelLimit: async (modelLimit) => {
      await saveTokenSpeedModelLimit(modelLimit)
      modelLimitEdits++
      set({ modelLimit })
    },
    setFocus: (focus) => editView({ focus }),
    setPeriod: (period) => editView({ period }),
  }
})
