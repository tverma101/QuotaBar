import { invoke } from "@tauri-apps/api/core"
import { create } from "zustand"
import {
  speedScanWindow,
  type SpeedFocus,
  type SpeedPeriod,
  type SpeedReport,
  type SpeedSource,
} from "@/lib/generation-speed"
import { loadTokenSpeedView, saveTokenSpeedView } from "@/lib/settings"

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

/** Keeps the latest Token Speed report across visits, so reopening the screen shows it at once. */
export const useGenerationSpeedStore = create<GenerationSpeedState>((set, get) => {
  const saveView = () => {
    const { focus, period } = get()
    void saveTokenSpeedView({ focus, period }).catch((e) => console.error("saveTokenSpeedView:", e))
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
      if (fresh && !force) return
      const scan = ++latestScan
      set({ loading: true })
      try {
        const report = await invoke<SpeedReport>("scan_generation_speed", { window: speedScanWindow(now), sources })
        if (scan === latestScan) set({ report, scannedAt: now, scannedSources: key, loading: false, failed: false })
      } catch (error) {
        console.error("Read local timing:", error)
        if (scan === latestScan) set({ loading: false, failed: true })
      }
    },
    restoreView: async () => {
      try {
        set(await loadTokenSpeedView())
      } catch (error) {
        console.error("loadTokenSpeedView:", error)
      }
    },
    setFocus: (focus) => {
      set({ focus })
      saveView()
    },
    setPeriod: (period) => {
      set({ period })
      saveView()
    },
  }
})
