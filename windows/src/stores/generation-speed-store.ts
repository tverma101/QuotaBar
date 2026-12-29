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
  scannedDays: number
  loading: boolean
  failed: boolean
  focus: SpeedFocus
  period: SpeedPeriod
  /** Reads local timing unless the kept result is fresh and covers the same sources. */
  load: (sources: SpeedSource[], force?: boolean, days?: number) => Promise<void>
  restoreView: () => Promise<void>
  setFocus: (focus: SpeedFocus) => void
  setPeriod: (period: SpeedPeriod) => void
}

let latestScan = 0
let pendingSourceKey: string | null = null
let pendingScan: { days: number; done: Promise<void> } | null = null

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
  const read = async (scan: number, sources: SpeedSource[], now: Date, key: string, days: number) => {
    try {
      const report = await invoke<SpeedReport>("scan_generation_speed", { window: speedScanWindow(now, days), sources })
      if (scan === latestScan) {
        pendingSourceKey = null
        pendingScan = null
        set({ report, scannedAt: now, scannedSources: key, scannedDays: days, loading: false, failed: false })
      }
    } catch (error) {
      if (scan === latestScan) {
        console.error("Read local timing:", error)
        pendingSourceKey = null
        pendingScan = null
        set({ loading: false, failed: true })
      }
    }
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
    load: async (sources, force = false, days = 30) => {
      const now = new Date()
      const key = [...sources].sort().join()
      const { scannedAt, scannedSources, scannedDays, failed } = get()
      const fresh =
        !failed && scannedAt != null && scannedSources === key && scannedDays >= days &&
        now.getTime() - scannedAt.getTime() < FRESH_MS && scannedAt.toDateString() === now.toDateString()
      if (fresh && !force) {
        // Reusing a cached result is also a new source selection. Invalidate a
        // pending scan for a different selection so it cannot replace this
        // report or mark it failed when it eventually finishes.
        if (pendingSourceKey !== null && pendingSourceKey !== key) {
          ++latestScan
          pendingSourceKey = null
          pendingScan = null
          set({ loading: false })
        }
        return
      }
      if (!force && pendingSourceKey === key && pendingScan && pendingScan.days >= days) return pendingScan.done
      const scan = ++latestScan
      pendingSourceKey = key
      set({ loading: true })
      const done = read(scan, sources, now, key, days)
      if (pendingSourceKey === key && scan === latestScan) pendingScan = { days, done }
      return done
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
