import { fireEvent, render, screen } from "@testing-library/react"
import { expect, it, vi } from "vitest"
import { ModernTabBar } from "@/components/modern/modern-tab-bar"

it("switches views, marks the current one, and opens Customize and Settings", () => {
  const onSelect = vi.fn()
  const onOpenCustomize = vi.fn()
  const onOpenSettings = vi.fn()
  render(<ModernTabBar active="history" onSelect={onSelect} onOpenCustomize={onOpenCustomize} onOpenSettings={onOpenSettings} />)
  const current = screen.getByRole("button", { name: "History" })
  expect(current).toHaveAttribute("aria-current", "page")
  fireEvent.click(current)
  expect(onSelect).not.toHaveBeenCalled()
  fireEvent.click(screen.getByRole("button", { name: "Speed" }))
  expect(onSelect).toHaveBeenCalledExactlyOnceWith("speed")
  fireEvent.click(screen.getByRole("button", { name: "Customize" }))
  fireEvent.click(screen.getByRole("button", { name: "Settings" }))
  expect(onOpenCustomize).toHaveBeenCalledTimes(1)
  expect(onOpenSettings).toHaveBeenCalledTimes(1)
})
