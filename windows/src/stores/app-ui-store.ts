import { create } from "zustand"
import { useEffect } from "react"
import type { ActiveView } from "@/components/side-nav"

type AppUiStore = {
  activeView: ActiveView
  showAbout: boolean
  /** Open drafts and sign-ins that must survive a trip to another app. */
  viewHolds: number
  setActiveView: (view: ActiveView) => void
  setShowAbout: (value: boolean) => void
  resetState: () => void
}

const initialState = {
  activeView: "home" as ActiveView,
  showAbout: false,
  viewHolds: 0,
}

export const useAppUiStore = create<AppUiStore>((set) => ({
  ...initialState,
  setActiveView: (view) => set({ activeView: view }),
  setShowAbout: (value) => set({ showAbout: value }),
  resetState: () => set(initialState),
}))

/** Keeps the current screen when the panel hides, instead of returning to Home. */
export function useHoldViewOnHide(active: boolean) {
  useEffect(() => {
    if (!active) return
    useAppUiStore.setState((s) => ({ viewHolds: s.viewHolds + 1 }))
    return () => useAppUiStore.setState((s) => ({ viewHolds: Math.max(0, s.viewHolds - 1) }))
  }, [active])
}
