import { act, renderHook } from "@testing-library/react"
import { beforeEach, expect, it, vi } from "vitest"

const { listeners } = vi.hoisted(() => ({ listeners: [] as (() => void)[] }))
vi.mock("@tauri-apps/api/core", () => ({ isTauri: () => true }))
vi.mock("@tauri-apps/api/event", () => ({
  listen: async (_name: string, handler: () => void) => {
    listeners.push(handler)
    return () => {}
  },
}))

import { usePanelHideReset } from "@/hooks/app/use-panel-hide-reset"
import { useAppUiStore, useHoldViewOnHide } from "@/stores/app-ui-store"

beforeEach(() => {
  listeners.length = 0
  useAppUiStore.getState().resetState()
})

it("keeps Settings open while an account draft is open, then returns Home", () => {
  renderHook(() => usePanelHideReset())
  const draft = renderHook(({ open }) => useHoldViewOnHide(open), { initialProps: { open: true } })
  act(() => useAppUiStore.getState().setActiveView("settings"))

  act(() => listeners.forEach((hide) => hide()))
  expect(useAppUiStore.getState().activeView).toBe("settings")

  draft.rerender({ open: false })
  act(() => listeners.forEach((hide) => hide()))
  expect(useAppUiStore.getState().activeView).toBe("home")
})
