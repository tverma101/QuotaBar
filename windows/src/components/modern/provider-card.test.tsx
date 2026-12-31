import { render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { beforeEach, expect, it, vi } from "vitest"
import { ProviderCard } from "@/components/modern/provider-card"
import type { ProviderWidgetGroup } from "@/components/modern/widget-grouped-list"
import { EMPTY_MODERN_LAYOUT } from "@/lib/modern-layout"
import { saveCostFocusedCards, saveModernLayout } from "@/lib/settings"
import { useModernLayoutStore } from "@/stores/modern-layout-store"
import { useUsagePresentationStore } from "@/stores/usage-presentation-store"
import { placeholderWidgetData, type WidgetData } from "@/lib/widget-data"

vi.mock("@/lib/settings", async (original) => ({
  ...(await original<typeof import("@/lib/settings")>()),
  saveCostFocusedCards: vi.fn(async () => {}),
  saveModernLayout: vi.fn(async () => {}),
}))

const base = (label: string, bounded = false) =>
  placeholderWidgetData({ metricId: `p:${label}`, label, displayName: "Claude", bounded })
const text = (label: string, value: string): WidgetData => ({ ...base(label), loading: false, textValue: value })
const group = (over: Partial<ProviderWidgetGroup>): ProviderWidgetGroup =>
  ({ pluginId: "claude", name: "Claude", status: "ready", metrics: [], onDemandMetrics: [], ...over })

beforeEach(() => {
  useUsagePresentationStore.setState({ costFocusedCards: [] })
  useModernLayoutStore.setState({ ...EMPTY_MODERN_LAYOUT, hydrated: true, initialized: true, pinLimitNotice: null })
  vi.mocked(saveModernLayout).mockClear()
})

it("shows one token amount, flips it to API cost, and keeps other rows behind More", async () => {
  const user = userEvent.setup()
  const { container } = render(<ProviderCard group={group({
    metrics: [text("Session note", "fine")],
    onDemandMetrics: [text("Today", "$68.71 · 120.6M tokens"), text("Last 30 Days", "≥$3,512.40 · 6.5B tokens"),
      text("Credits", "12 credits"),
      { ...base("Usage Trend"), loading: false, kind: "barChart", barChartPoints: [{ label: "Dec 30", value: 5 }] }],
  })} />)
  const line = () => container.querySelector("[data-token-line]")?.textContent
  expect(line()).toBe("120.6MtodayUsage Trend")
  expect(screen.getByRole("button", { name: /^Usage Trend/ })).toHaveAccessibleName(/30 days 6\.5B tokens/)
  await user.click(screen.getByRole("button", { name: "Claude: 120.6M tokens today. Swap Focus to API Cost" }))
  expect(line()).toBe("$69todayUsage Trend")
  expect(screen.queryByText("12 credits")).not.toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "Show more Claude metrics" }))
  expect(screen.getByText("12 credits")).toBeInTheDocument()
})

it("flips only the card that was clicked and remembers it", async () => {
  const user = userEvent.setup()
  const metrics = [text("Today", "$1.10 · 2.2M tokens")]
  const { container } = render(<>
    <ProviderCard group={group({ metrics })} />
    <ProviderCard group={group({ pluginId: "codex", name: "Codex", metrics })} />
  </>)
  await user.click(screen.getByRole("button", { name: /^Codex: 2\.2M tokens/ }))
  expect([...container.querySelectorAll("[data-token-line]")].map((line) => line.textContent)).toEqual(["2.2Mtoday", "$1.10today"])
  expect(saveCostFocusedCards).toHaveBeenLastCalledWith(["codex"])
})

it("shows the 30-day amount beside today when there is no trend to hold it", () => {
  const { container } = render(<ProviderCard group={group({
    metrics: [text("Today", "$1.10 · 2.2M tokens"), text("Last 30 Days", "$20.00 · 44M tokens")],
  })} />)
  expect(container.querySelector("[data-token-line]")?.textContent).toBe("2.2Mtoday44M 30 days")
})

it("lets the error explain missing limits instead of listing empty ones", () => {
  render(<ProviderCard group={group({ status: "error", error: "Not logged in", metrics: [base("Session", true), base("Today")] })} />)
  expect(screen.getByRole("alert")).toHaveTextContent("Not logged in")
  expect(screen.queryByText("Session")).not.toBeInTheDocument()
})

it("keeps empty limits visible while a provider first loads", () => {
  render(<ProviderCard group={group({ status: "loading", metrics: [base("Session", true)] })} />)
  expect(screen.getByText("Session")).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Session: No data" })).toHaveTextContent("—")
})

it("persists expanded card disclosure across unmount and remount", async () => {
  const user = userEvent.setup()
  const providerGroup = group({
    metrics: [text("Session note", "fine")],
    onDemandMetrics: [text("Credits", "12 credits")],
  })
  const first = render(<ProviderCard group={providerGroup} />)
  expect(screen.queryByText("12 credits")).not.toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "Show more Claude metrics" }))
  expect(screen.getByText("12 credits")).toBeInTheDocument()
  expect(saveModernLayout).toHaveBeenCalledWith(expect.objectContaining({ expandedProviderIds: ["claude"] }))
  first.unmount()

  render(<ProviderCard group={providerGroup} />)
  expect(screen.getByText("12 credits")).toBeInTheDocument()
})

it("renders standalone Usage Trend when spend metrics have no text values", async () => {
  const user = userEvent.setup()
  render(<ProviderCard group={group({
    metrics: [text("Session note", "fine")],
    onDemandMetrics: [
      { ...base("Usage Trend"), loading: false, kind: "barChart", barChartPoints: [{ label: "Dec 30", value: 5 }] },
    ],
  })} />)
  expect(screen.queryByText("Usage Trend")).not.toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "Show more Claude metrics" }))
  expect(screen.getByText("Usage Trend")).toBeInTheDocument()
})
