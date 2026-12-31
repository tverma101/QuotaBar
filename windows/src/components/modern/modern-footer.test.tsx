import { fireEvent, render, screen } from "@testing-library/react"
import { expect, it, vi } from "vitest"
import { ModernFooter } from "@/components/modern/modern-footer"

it("opens Quick Actions from Options", () => {
  const onQuickActions = vi.fn()
  const noop = () => {}
  render(
    <ModernFooter version="1.0.0" autoUpdateNextAt={null} refreshing={false} updateStatus={{ status: "idle" }}
      onUpdateInstall={noop} onUpdateCheck={noop} onRefreshAll={noop} showAbout={false} onShowAbout={noop}
      onCloseAbout={noop} showOptions onQuickActions={onQuickActions} onQuit={noop} />,
  )
  fireEvent.click(screen.getByRole("button", { name: /Options/ }))
  fireEvent.click(screen.getByRole("menuitem", { name: /Quick Actions/ }))
  expect(onQuickActions).toHaveBeenCalledTimes(1)
})
