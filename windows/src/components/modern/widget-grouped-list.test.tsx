import { fireEvent, render, screen, within } from "@testing-library/react"
import { expect, it, vi } from "vitest"
import { WidgetGroupedList, type ProviderWidgetGroup } from "./widget-grouped-list"
import { resolveWidgetData } from "@/lib/widget-data"

function account(pluginId: string, instanceLabel: string, used: number): ProviderWidgetGroup {
  const result = resolveWidgetData({
    metricId: `${pluginId}:Session`,
    displayName: "Codex",
    line: { type: "progress", label: "Session", used, limit: 100, format: { kind: "percent" } },
    displayMode: "left",
    resetTimerDisplayMode: "relative",
  })
  if (!result) throw new Error("Expected a session reading")
  return {
    pluginId, instanceLabel, name: "Codex", family: "codex", status: "ready",
    metrics: [result], onDemandMetrics: [],
  }
}

it("combines account cards without losing either quota and respects identity visibility", () => {
  const groups = [account("codex", "Work", 20), account("codex:home", "Home", 60)]
  const onToggleDisplayMode = vi.fn()
  const { rerender } = render(<WidgetGroupedList groups={groups} showAccountIdentity={false} onToggleDisplayMode={onToggleDisplayMode} />)
  const combined = screen.getByRole("region", { name: "Codex" })
  const disclosure = within(combined).getByRole("button", { name: "Accounts (2)" })
  expect(disclosure).toHaveAttribute("aria-expanded", "false")
  fireEvent.click(disclosure)

  expect(within(combined).getByRole("region", { name: "Codex 1" })).toBeVisible()
  expect(within(combined).getByRole("region", { name: "Codex 2" })).toBeVisible()
  expect(screen.queryByText("Work")).toBeNull()
  expect(screen.queryByText("Home")).toBeNull()
  fireEvent.click(within(combined).getByRole("button", { name: /Session: 80% left/ }))
  expect(onToggleDisplayMode).toHaveBeenCalledOnce()
  expect(within(combined).getByRole("button", { name: /Session: 40% left/ })).toBeVisible()

  rerender(<WidgetGroupedList groups={groups} combineAccounts={{ codex: false }} />)
  expect(screen.queryByRole("button", { name: "Accounts (2)" })).toBeNull()
  expect(screen.getAllByRole("region", { name: "Codex" })).toHaveLength(2)
})
