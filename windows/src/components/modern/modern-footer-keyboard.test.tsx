import { render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { expect, it, vi } from "vitest"
import { ModernFooter } from "./modern-footer"

it("keeps Options menu items out of Tab order and closes on Tab or Escape", async () => {
  render(<>
    <ModernFooter version="1.6.1" autoUpdateNextAt={null} updateStatus={{ status: "idle" }}
      onUpdateInstall={vi.fn()} onUpdateCheck={vi.fn()} refreshing={false} onRefreshAll={vi.fn()}
      showAbout={false} onShowAbout={vi.fn()} onCloseAbout={vi.fn()} showOptions
      onOpenCustomize={vi.fn()} onOpenHistory={vi.fn()} onOpenSettings={vi.fn()} onQuit={vi.fn()}
    />
    <button>After Footer</button>
  </>)
  const user = userEvent.setup()
  const options = screen.getByRole("button", { name: "Options" })
  await user.click(options)
  const first = screen.getByRole("menuitem", { name: "Customize" })
  expect(first).toHaveFocus()
  expect(first).toHaveAttribute("tabindex", "-1")
  await user.keyboard("{End}")
  expect(screen.getByRole("menuitem", { name: /Quit QuotaBar/ })).toHaveFocus()
  await user.tab()
  expect(screen.queryByRole("menu")).not.toBeInTheDocument()
  expect(screen.getByRole("button", { name: "After Footer" })).toHaveFocus()
  await user.click(options)
  await user.keyboard("{Escape}")
  expect(screen.queryByRole("menu")).not.toBeInTheDocument()
  expect(options).toHaveFocus()
})
