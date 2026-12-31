import { render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { beforeEach, expect, it, vi } from "vitest"
import { CustomizeProviderDetail, CustomizeProviderList, type CustomizeMetric } from "@/components/modern/customize-view"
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

it("explains auto-promotion when every enabled metric sits in On Demand", () => {
  const onlyOnDemand: CustomizeMetric[] = [
    { id: metricId("claude", "Session"), lineLabel: "Session", pinnable: true, placed: false, onDemand: false },
    { id: metricId("claude", "Today"), lineLabel: "Today", pinnable: false, placed: true, onDemand: true },
  ]
  render(<CustomizeProviderDetail metrics={onlyOnDemand} onTogglePlaced={vi.fn()} onArrange={vi.fn()} />)
  expect(screen.getByText(/At least one metric stays visible on the dashboard card/i)).toBeInTheDocument()
})

it("summarizes multi-account enablement in the Customize provider list", () => {
  render(
    <CustomizeProviderList
      providers={[
        {
          id: "codex",
          name: "Codex",
          family: "Codex",
          enabled: true,
          metricCount: 2,
          accounts: [
            { id: "codex", label: "Personal", enabled: true },
            { id: "codex:work", label: "Work", enabled: false },
          ],
        },
        {
          id: "claude",
          name: "Claude",
          family: "Claude",
          enabled: true,
          metricCount: 3,
          accounts: [
            { id: "claude", label: "Personal", enabled: true },
            { id: "claude:work", label: "Work", enabled: true },
          ],
        },
      ]}
      onToggleProvider={vi.fn()}
      onReorder={vi.fn()}
      onOpenProvider={vi.fn()}
      onOpenSettings={vi.fn()}
    />,
  )
  expect(screen.getByText("1 of 2 accounts enabled")).toBeInTheDocument()
  expect(screen.getByText("2 of 2 sources enabled")).toBeInTheDocument()
})
