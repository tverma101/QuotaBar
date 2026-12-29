import { invoke } from "@tauri-apps/api/core"
import { create } from "zustand"
import {
  speedScanWindow,
  type SpeedFocus,
  type SpeedPeriod,
  type SpeedReport,
  type SpeedSource,
} from "@/lib/generation-speed"
import { loadTokenSpeedView, saveTokenSpeedView, type TokenSpeedView } from "@/lib/settings"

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
  /** Reads local timing unless the kept result is fresh and covers the same sources. */
  load: (sources: SpeedSource[], force?: boolean) => Promise<void>
  restoreView: () => Promise<void>
  setFocus: (focus: SpeedFocus) => void
  setPeriod: (period: SpeedPeriod) => void
}

let latestScan = 0
let pendingSourceKey: string | null = null

/** Keeps the latest Token Speed report across visits, so reopening the screen shows it at once. */
export const useGenerationSpeedStore = create<GenerationSpeedState>((set, get) => {
  let viewRevision = 0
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
    loading: false,
    failed: false,
    focus: "speed",
    period: "7 Days",
    load: async (sources, force = false) => {
      const now = new Date()
      const key = [...sources].sort().join()
      const { scannedAt, scannedSources, failed } = get()
      const fresh =
        !failed && scannedAt != null && scannedSources === key &&
        now.getTime() - scannedAt.getTime() < FRESH_MS && scannedAt.toDateString() === now.toDateString()
      if (fresh && !force) {
        // Reusing a cached result is also a new source selection. Invalidate a
        // pending scan for a different selection so it cannot replace this
        // report or mark it failed when it eventually finishes.
        if (pendingSourceKey !== null && pendingSourceKey !== key) {
          ++latestScan
          pendingSourceKey = null
          set({ loading: false })
        }
        return
      }
      const scan = ++latestScan
      pendingSourceKey = key
      set({ loading: true })
      try {
        const report = await invoke<SpeedReport>("scan_generation_speed", { window: speedScanWindow(now), sources })
        if (scan === latestScan) {
          pendingSourceKey = null
          set({ report, scannedAt: now, scannedSources: key, loading: false, failed: false })
        }
      } catch (error) {
        if (scan === latestScan) {
          console.error("Read local timing:", error)
          pendingSourceKey = null
          set({ loading: false, failed: true })
        }
      }
    },
    restoreView: async () => {
      const revision = ++viewRevision
      try {
        const view = await loadTokenSpeedView()
        if (revision === viewRevision) set(view)
      } catch (error) {
        console.error("loadTokenSpeedView:", error)
      }
    },
    setFocus: (focus) => editView({ focus }),
    setPeriod: (period) => editView({ period }),
  }
})
