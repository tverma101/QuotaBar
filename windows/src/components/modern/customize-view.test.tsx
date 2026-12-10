import { render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { beforeEach, expect, it, vi } from "vitest"
import { CustomizeProviderDetail, type CustomizeMetric } from "@/components/modern/customize-view"
import { metricId } from "@/lib/metric-id"
import { EMPTY_MODERN_LAYOUT } from "@/lib/modern-layout"
import { saveModernLayout } from "@/lib/settings"
import { useModernLayoutStore } from "@/stores/modern-layout-store"

vi.mock("@/lib/settings", () => ({ saveModernLayout: vi.fn(async () => {}) }))

const metrics: CustomizeMetric[] = [
  { id: metricId("claude", "Session"), lineLabel: "Session", pinnable: true, placed: true, onDemand: false },
  { id: metricId("claude", "Weekly"), lineLabel: "Weekly", pinnable: true, placed: true, onDemand: false },
  { id: metricId("claude", "Sonnet"), lineLabel: "Sonnet", pinnable: true, placed: false, onDemand: true },
  { id: metricId("claude", "Today"), lineLabel: "Today", pinnable: false, placed: true, onDemand: true },
]

beforeEach(() => {
  useModernLayoutStore.setState({ ...EMPTY_MODERN_LAYOUT, hydrated: true, initialized: true, pinLimitNotice: null })
})

it("adds and removes tray pins without changing which rows appear on the dashboard", async () => {
  const user = userEvent.setup()
  const onTogglePlaced = vi.fn()
  render(<CustomizeProviderDetail metrics={metrics} onTogglePlaced={onTogglePlaced} onArrange={vi.fn()} />)

  const pin = screen.getByRole("button", { name: "Pin Sonnet to tray", pressed: false })
  await user.click(pin)
  expect(pin).toHaveAttribute("aria-pressed", "true")
  expect(screen.getByRole("switch", { name: "Show Sonnet" })).not.toBeChecked()
  expect(saveModernLayout).toHaveBeenLastCalledWith(expect.objectContaining({ pinnedMetricIds: [metrics[2].id] }))

  await user.click(pin)
  expect(pin).toHaveAttribute("aria-pressed", "false")
  expect(saveModernLayout).toHaveBeenLastCalledWith(expect.objectContaining({ pinnedMetricIds: [] }))
  expect(onTogglePlaced).not.toHaveBeenCalled()
  expect(screen.queryByRole("button", { name: "Pin Today to tray" })).not.toBeInTheDocument()
})

it("shows feedback when a third pin would exceed the provider limit", async () => {
  const user = userEvent.setup()
  useModernLayoutStore.setState({ pinnedMetricIds: metrics.slice(0, 2).map((metric) => metric.id) })
  render(<CustomizeProviderDetail metrics={metrics} onTogglePlaced={vi.fn()} onArrange={vi.fn()} />)

  const thirdPin = screen.getByRole("button", { name: "Pin Sonnet to tray", pressed: false })
  await user.click(thirdPin)
  expect(screen.getByText("Up to 2 pins per provider")).toHaveAttribute("role", "status")
  expect(thirdPin).toHaveAttribute("aria-pressed", "false")

  await user.click(screen.getByRole("button", { name: "Pin Weekly to tray", pressed: true }))
  await user.click(thirdPin)
  expect(thirdPin).toHaveAttribute("aria-pressed", "true")
  expect(screen.queryByText("Up to 2 pins per provider")).not.toBeInTheDocument()
})
