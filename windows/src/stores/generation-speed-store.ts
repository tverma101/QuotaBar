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
  loading: boolean
  failed: boolean
  focus: SpeedFocus
  period: SpeedPeriod
  modelLimit: TokenSpeedModelLimit | null
  /** Reads local timing unless the kept result is fresh and covers the same sources. */
  load: (sources: SpeedSource[], force?: boolean) => Promise<void>
  restoreView: () => Promise<void>
  setFocus: (focus: SpeedFocus) => void
  setPeriod: (period: SpeedPeriod) => void
  setModelLimit: (limit: TokenSpeedModelLimit) => Promise<void>
}

type Scan = { key: string; sources: SpeedSource[]; now: Date; window: SpeedScanWindow }

/** Keeps the latest Token Speed report across visits, so reopening the screen shows it at once. */
export const useGenerationSpeedStore = create<GenerationSpeedState>((set, get) => {
  let requested: Scan | undefined
  let scanning: Promise<void> | undefined
  let restoring: Promise<void> | undefined
  let viewEdits: Partial<TokenSpeedView> = {}
  let modelLimitEdits = 0

  const runScans = async () => {
    while (requested) {
      const scan = requested
      let result: SpeedReport | undefined
      try {
        result = await invoke<SpeedReport>("scan_generation_speed", { window: scan.window, sources: scan.sources })
      } catch (error) {
        console.error("Read local timing:", error)
      }
      // Providers can change while the native reader is busy. Keep only the latest request.
      if (requested !== scan) continue

      requested = undefined
      scanning = undefined
      if (result) {
        set({ report: result, scannedAt: scan.now, scannedSources: scan.key, loading: false, failed: false })
      } else {
        set({ loading: false, failed: true })
      }
      return
    }
  }

  const saveView = () => {
    const { focus, period } = get()
    void saveTokenSpeedView({ focus, period }).catch((e) => console.error("saveTokenSpeedView:", e))
  }

  const editView = (changes: Partial<TokenSpeedView>) => {
    if (restoring) viewEdits = { ...viewEdits, ...changes }
    set(changes)
    if (!restoring) saveView()
  }

  return {
    report: null,
    scannedAt: null,
    scannedSources: "",
    loading: false,
    failed: false,
    focus: "speed",
    period: "7 Days",
    modelLimit: null,
    load: async (sources, force = false) => {
      const now = new Date()
      const distinct = [...new Set(sources)]
      const key = [...distinct].sort().join()
      const window = speedScanWindow(now)
      if (requested?.key === key && requested.window.todayMs === window.todayMs) return scanning

      const { scannedAt, scannedSources, failed } = get()
      const fresh =
        !failed && scannedAt != null && scannedSources === key &&
        now.getTime() - scannedAt.getTime() < FRESH_MS && scannedAt.toDateString() === now.toDateString()
      if (fresh && !force && !scanning) return

      requested = { key, sources: distinct, now, window }
      if (!scanning) {
        scanning = Promise.resolve().then(runScans)
        set({ loading: true })
      }
      return scanning
    },
    restoreView: () => {
      if (restoring) return restoring
      const limitRevision = modelLimitEdits
      restoring = Promise.all([
        loadTokenSpeedView().catch((error) => console.error("loadTokenSpeedView:", error)),
        loadTokenSpeedModelLimit().catch((error) => console.error("loadTokenSpeedModelLimit:", error)),
      ]).then(([view, modelLimit]) => {
        const edits = viewEdits
        viewEdits = {}
        restoring = undefined
        set({
          ...view,
          ...edits,
          ...(modelLimit !== undefined && limitRevision === modelLimitEdits ? { modelLimit } : {}),
        })
        if (Object.keys(edits).length > 0) saveView()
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
