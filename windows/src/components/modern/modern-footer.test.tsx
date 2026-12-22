import { fireEvent, render, screen } from "@testing-library/react"
import { expect, it, vi } from "vitest"
import { ModernFooter } from "@/components/modern/modern-footer"

it("opens Token Speed from Options", () => {
  const onOpenSpeed = vi.fn()
  const noop = () => {}
  render(
    <ModernFooter version="1.0.0" autoUpdateNextAt={null} refreshing={false} updateStatus={{ status: "idle" }}
      onUpdateInstall={noop} onUpdateCheck={noop} onRefreshAll={noop} showAbout={false} onShowAbout={noop}
      onCloseAbout={noop} showOptions onOpenCustomize={noop} onOpenHistory={noop} onOpenSpeed={onOpenSpeed}
      onOpenSettings={noop} onQuit={noop} />,
  )
  fireEvent.click(screen.getByRole("button", { name: /Options/ }))
  fireEvent.click(screen.getByRole("menuitem", { name: "Token Speed" }))
  expect(onOpenSpeed).toHaveBeenCalledTimes(1)
})
