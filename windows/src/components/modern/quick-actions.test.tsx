import { fireEvent, render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { expect, it, vi } from "vitest"
import { QuickActions } from "./quick-actions"
import { findActions, quickActions } from "@/lib/quick-actions"

const providers = [
  { id: "codex", name: "Codex", enabled: true },
  { id: "codex:person@example.test", name: "Codex", enabled: false },
  { id: "muse", name: "Músé", enabled: true },
]

it("ranks aliases and visible labels, keeping masked account IDs out of search", () => {
  const list = quickActions(providers, page => page)
  expect(findActions(list, "TPS")[0]?.target).toEqual({ id: "speed" })
  expect(findActions(list, "profile")[0]?.target).toEqual({ id: "settings", page: "tools" })
  expect(findActions(list, "muse")[0]?.title).toBe("Músé")
  expect(findActions(list, "example.test")).toEqual([])
  expect(findActions(list, "2 codex")[0]?.target).toEqual({ id: "provider", pluginId: providers[1].id })
  expect(findActions(list, "metrics codex").map(a => a.title)).toEqual(["Codex Account 1", "Codex Account 2"])
})

it("supports arrow wraparound, an accessible selection, keyboard commands and a safe empty state", async () => {
  const user = userEvent.setup()
  const onSelect = vi.fn()
  const onClose = vi.fn()
  const { container } = render(<QuickActions providers={providers} onSelect={onSelect} onClose={onClose} />)
  const input = screen.getByRole("combobox", { name: "Search Actions" })
  expect(input).toHaveFocus()
  await user.type(input, "codex metrics")
  expect(container.innerHTML).not.toContain("person@example.test")
  await user.keyboard("{ArrowUp}")
  const selected = screen.getByRole("option", { selected: true })
  expect(selected).toHaveTextContent("Codex Account 2")
  expect(input).toHaveAttribute("aria-activedescendant", selected.id)
  await user.keyboard("{Enter}")
  expect(onSelect).toHaveBeenCalledWith({ id: "provider", pluginId: providers[1].id })
  await user.clear(input)
  await user.type(input, "missing-command{Enter}")
  expect(screen.getByRole("status")).toHaveTextContent("No Matching Actions")
  expect(input).not.toHaveAttribute("aria-activedescendant")
  expect(onSelect).toHaveBeenCalledTimes(1)
  await user.tab()
  expect(screen.getByRole("button", { name: "Close Quick Actions" })).toHaveFocus()
  await user.tab()
  expect(input).toHaveFocus()
  fireEvent.keyDown(input, { key: "Escape", isComposing: true })
  expect(onClose).not.toHaveBeenCalled()
  await user.keyboard("{Escape}")
  expect(onClose).toHaveBeenCalledOnce()
})

it("opens the saved layout review page without applying anything", async () => {
  const user = userEvent.setup()
  const onSelect = vi.fn()
  render(<QuickActions providers={[]} onSelect={onSelect} onClose={vi.fn()} />)
  await user.keyboard("saved{Enter}")
  expect(onSelect).toHaveBeenCalledExactlyOnceWith({ id: "settings", page: "tools" })
})
