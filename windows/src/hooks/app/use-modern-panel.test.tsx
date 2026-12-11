import { fireEvent, render, renderHook, screen } from "@testing-library/react"
import { createRef } from "react"
import { expect, it, vi } from "vitest"
import { useModernPanel } from "@/hooks/app/use-modern-panel"

vi.mock("@tauri-apps/api/core", () => ({ isTauri: () => false, invoke: vi.fn() }))

it("provides Customize and undo shortcuts without overriding input or dialog controls", () => {
  const onUndo = vi.fn()
  const onCustomizeShortcut = vi.fn()
  const onBack = vi.fn()
  renderHook(() => useModernPanel({
    panelRef: createRef(), contentRef: createRef(), screenKey: "customize",
    canGoBack: true, showAbout: false, onBack, onHome: vi.fn(), onOpenSettings: vi.fn(),
    onShowAbout: vi.fn(), onUndo, onCustomizeShortcut,
  }))
  render(<><input aria-label="Account Label" /><button type="button">Open Provider</button>
    <div role="alertdialog"><button type="button">Cancel</button></div></>)

  fireEvent.keyDown(document.body, { key: "Enter" })
  fireEvent.keyDown(document.body, { key: "z", ctrlKey: true })
  expect(onCustomizeShortcut).toHaveBeenCalledTimes(1)
  expect(onUndo).toHaveBeenCalledTimes(1)

  fireEvent.keyDown(screen.getByRole("textbox"), { key: "z", ctrlKey: true })
  fireEvent.keyDown(screen.getByRole("button", { name: "Open Provider" }), { key: "Enter" })
  fireEvent.keyDown(screen.getByRole("button", { name: "Cancel" }), { key: "Escape" })
  expect(onUndo).toHaveBeenCalledTimes(1)
  expect(onCustomizeShortcut).toHaveBeenCalledTimes(1)
  expect(onBack).not.toHaveBeenCalled()

  fireEvent.keyDown(document.body, { key: "Escape" })
  expect(onBack).toHaveBeenCalledTimes(1)
})
