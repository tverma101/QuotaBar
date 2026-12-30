import { act, fireEvent, render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { beforeEach, expect, it, vi } from "vitest"
import { HistoryTokenTimeline } from "./history-token-timeline"
import { shareBarShares } from "./share-bar"
import { saveTotalSpendMetric } from "@/lib/settings"
import type { UsageDailyRow } from "@/lib/usage-daily"
import { setLocaleFormatContext } from "@/lib/locale-format"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"

vi.mock("@/lib/settings", async (original) => ({
  ...(await original<typeof import("@/lib/settings")>()),
  saveTotalSpendMetric: vi.fn(async () => {}),
}))

beforeEach(() => useAppPreferencesStore.setState({ totalSpendMetric: "tokens" }))

const day = new Date(2026, 11, 11).getTime()
const row = (
  instanceId: string,
  dayKey: string,
  totalTokens: number,
  extra: Partial<UsageDailyRow> = {},
): UsageDailyRow => ({
  instanceId, displayName: instanceId, dayKey, totalTokens, costUsd: null,
  source: "fixture", ingestedAtMs: 0, inputTokens: null, outputTokens: null,
  ...extra,
})

const rows = [
  row("muse", "2026-12-11", 100, { costUsd: 1 }),
  row("codex", "2026-12-11", 300, { costUsd: 2 }),
  row("muse", "2026-12-10", 200, { costUsd: 0.5 }),
  row("codex", "2026-12-10", 100),
]

function figureText(container: HTMLElement): string {
  return container.querySelector("[data-figure='focused'] > span")?.textContent ?? ""
}

function companionText(container: HTMLElement): string {
  return container.querySelector("[data-figure='companion'] > span")?.textContent ?? ""
}

const swapButton = () => screen.getByRole("button", { name: /Swap Focus/ })

it("defaults to All Time tokens with the Since caption, ranked legend, share bar, and cost beside them", () => {
  const { container } = render(<HistoryTokenTimeline rows={rows} day={day} />)
  expect(screen.queryByRole("heading", { name: "Token Activity" })).toBeNull()
  expect(screen.getByRole("heading", { name: "Tokens" })).toBeInTheDocument()
  expect(figureText(container)).toBe("700")
  expect(screen.getAllByText("All Time")).toHaveLength(1)
  expect(screen.getByText("Since Dec 2026")).toBeInTheDocument()
  expect(companionText(container)).toBe("≥≈$3.50")
  const legend = screen.getAllByRole("listitem").map((item) => item.textContent)
  expect(legend).toEqual(["Codex400≥≈$2.00", "muse300≈$1.50"])
  const segments = container.querySelectorAll('[aria-hidden="true"] > div')
  expect(segments).toHaveLength(2)
  expect(screen.getByRole("group", { name: "Daily token activity" })).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Dec 11: 400 tokens" })).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Dec 10: 300 tokens" })).toBeInTheDocument()
})

it("hover only highlights a column and reads it out in the caption; click pins it", async () => {
  const user = userEvent.setup()
  const { container } = render(<HistoryTokenTimeline rows={rows} day={day} />)
  const dec10 = screen.getByRole("button", { name: "Dec 10: 300 tokens" })
  const dec11 = screen.getByRole("button", { name: "Dec 11: 400 tokens" })
  const legend = () => screen.getAllByRole("listitem").map((item) => item.textContent)

  await user.hover(dec11)
  // Pointing never moves the figure, share bar, or legend.
  expect(figureText(container)).toBe("700")
  expect(legend()).toEqual(["Codex400≥≈$2.00", "muse300≈$1.50"])
  expect(dec11.className).toContain("bg-foreground/[0.08]")
  expect(screen.getByText("Dec 11")).toBeInTheDocument()
  expect(screen.getByText("400 tokens · $3.00 Est.")).toBeInTheDocument()
  await user.unhover(dec11)
  expect(dec11.className).not.toContain("bg-foreground/[0.08]")
  expect(screen.getByText("Since Dec 2026")).toBeInTheDocument()

  await user.click(dec10)
  expect(dec10).toHaveAttribute("aria-pressed", "true")
  expect(figureText(container)).toBe("300")
  expect(legend()).toEqual(["muse200≈$0.50", "Codex100—"])
  expect(screen.getByText("Dec 10")).toBeInTheDocument()
  expect(companionText(container)).toBe("≥≈$0.50")

  // Pointing at another column while pinned leaves the pinned figure alone.
  await user.hover(dec11)
  expect(figureText(container)).toBe("300")
  expect(screen.getByText("400 tokens · $3.00 Est.")).toBeInTheDocument()
  await user.unhover(dec11)
  expect(screen.getByText("Dec 10")).toBeInTheDocument()

  await user.click(dec10)
  expect(dec10).toHaveAttribute("aria-pressed", "false")
  expect(figureText(container)).toBe("700")
})

it("steps buckets with arrow keys, pins with Enter, and clears the pin on range change", async () => {
  const user = userEvent.setup()
  const { container } = render(<HistoryTokenTimeline rows={rows} day={day} />)
  const dec11 = screen.getByRole("button", { name: "Dec 11: 400 tokens" })
  const dec10 = screen.getByRole("button", { name: "Dec 10: 300 tokens" })
  // Tab past the metric and period buttons to the chart tab stop (the last column).
  for (let i = 0; i < 8 && document.activeElement !== dec11; i += 1) {
    await user.tab()
  }
  expect(document.activeElement).toBe(dec11)
  // Focus reads the column out in the caption, like hover; only Enter pins it.
  expect(figureText(container)).toBe("700")
  expect(screen.getByText("400 tokens · $3.00 Est.")).toBeInTheDocument()

  await user.keyboard("{ArrowLeft}")
  expect(document.activeElement).toBe(dec10)
  expect(figureText(container)).toBe("700")
  expect(screen.getByText("300 tokens · ≥$0.50 Est.")).toBeInTheDocument()

  await user.keyboard("{Enter}")
  expect(dec10).toHaveAttribute("aria-pressed", "true")
  expect(figureText(container)).toBe("300")

  await user.keyboard("{ArrowRight}")
  expect(document.activeElement).toBe(dec11)
  expect(figureText(container)).toBe("300")
  expect(screen.getByText("400 tokens · $3.00 Est.")).toBeInTheDocument()

  fireEvent.blur(dec11)
  expect(figureText(container)).toBe("300")
  expect(screen.getByText("Dec 10")).toBeInTheDocument()

  await user.click(screen.getByRole("button", { name: "30 Days" }))
  expect(figureText(container)).toBe("700")
  expect(screen.getByText("Last 30 Days")).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Dec 10: 300 tokens" })).toHaveAttribute("aria-pressed", "false")
})

it("marks lower-bound figures, legend values, and column labels with ≥", () => {
  const data = [
    row("muse", "2026-12-11", 2_147_483_647, { tokenCountSaturated: true }),
    row("codex", "2026-12-11", 100, { costUsd: 1 }),
  ]
  const { container } = render(<HistoryTokenTimeline rows={data} day={day} />)
  expect(figureText(container)).toBe("≥2.1B")
  expect(screen.getByRole("button", { name: "Dec 11: ≥2.1B tokens" })).toBeInTheDocument()
  expect(screen.getAllByRole("listitem").map((item) => item.textContent)).toEqual(["muse≥2.1B—", "Codex100≈$1.00"])
  expect(companionText(container)).toBe("≥≈$1.00")
})

it("keeps the token lower bound when a cost-focused day omits an unpriced provider", async () => {
  useAppPreferencesStore.setState({ totalSpendMetric: "cost" })
  const user = userEvent.setup()
  const { container } = render(<HistoryTokenTimeline rows={[
    row("cursor", "2026-12-11", 5, { costUsd: 0.25 }),
    row("codex", "2026-12-11", 25, { tokenCountSaturated: true }),
  ]} day={day} />)
  expect(companionText(container)).toBe("≥30")
  await user.click(screen.getByRole("button", { name: /Dec 11:.*0.25/ }))
  expect(companionText(container)).toBe("≥30")
})

it("shows the empty message and no columns when the range has no token data", () => {
  render(<HistoryTokenTimeline rows={[]} day={day} />)
  expect(screen.getByText("No usage data for this period")).toBeInTheDocument()
  expect(screen.queryByRole("group", { name: "Daily token activity" })).toBeNull()
  expect(screen.queryByRole("button", { name: /Dec/ })).toBeNull()
  expect(screen.getByRole("button", { name: "30 Days" })).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "All Time" })).toHaveAttribute("aria-pressed", "true")
})

it("swaps focus to cost from the figures, everywhere, and remembers it", async () => {
  const user = userEvent.setup()
  const { container } = render(<HistoryTokenTimeline rows={rows} day={day} />)

  await user.click(swapButton())

  expect(saveTotalSpendMetric).toHaveBeenCalledWith("apiSpend")
  expect(screen.getByRole("heading", { name: "API Cost" })).toBeInTheDocument()
  expect(figureText(container)).toBe("≥≈$3.50")
  expect(companionText(container)).toBe("700")
  expect(screen.getByText("Since Dec 2026")).toBeInTheDocument()
  expect(screen.getAllByRole("listitem").map((item) => item.textContent)).toEqual([
    "Codex≥≈$2.00400",
    "muse≈$1.50300",
  ])
  expect(screen.getByRole("group", { name: "Daily cost activity" })).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Dec 11: $3.00 estimated" })).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Dec 10: ≥$0.50 estimated" })).toBeInTheDocument()
})

it("compares the same pinned period when the metric switches", async () => {
  const user = userEvent.setup()
  const { container } = render(<HistoryTokenTimeline rows={rows} day={day} />)
  const dec10 = screen.getByRole("button", { name: "Dec 10: 300 tokens" })
  await user.click(dec10)
  await user.unhover(dec10)
  expect(figureText(container)).toBe("300")
  expect(dec10).toHaveAttribute("aria-pressed", "true")

  await user.click(swapButton())

  expect(figureText(container)).toBe("≥≈$0.50")
  expect(screen.getByRole("button", { name: "Dec 10: ≥$0.50 estimated" })).toHaveAttribute("aria-pressed", "true")
  await user.click(screen.getByRole("button", { name: "Back to All Time" }))
  expect(figureText(container)).toBe("≥≈$3.50")
  expect(screen.getByText("Since Dec 2026")).toBeInTheDocument()
})

it("keeps the tokens on screen with a dash when no row recorded a cost", async () => {
  const user = userEvent.setup()
  const data = [row("muse", "2026-12-11", 100), row("codex", "2026-12-11", 50)]
  const { container } = render(<HistoryTokenTimeline rows={data} day={day} />)
  await user.click(swapButton())
  expect(figureText(container)).toBe("—")
  expect(companionText(container)).toBe("150")
})

it("updates a pinned date in place and clears it when the date disappears", async () => {
  const user = userEvent.setup()
  const { container, rerender } = render(<HistoryTokenTimeline rows={rows} day={day} />)
  const dec10 = screen.getByRole("button", { name: "Dec 10: 300 tokens" })
  await user.click(dec10)
  await user.unhover(dec10)
  expect(figureText(container)).toBe("300")
  // The pinned column holds the roving tab stop once the mouse has left.
  expect(dec10).toHaveAttribute("tabindex", "0")

  rerender(<HistoryTokenTimeline rows={[...rows, row("grok", "2026-12-10", 40)]} day={day} />)
  expect(figureText(container)).toBe("340")
  expect(screen.getByRole("button", { name: "Dec 10: 340 tokens" })).toHaveAttribute("aria-pressed", "true")
  const next = [row("muse", "2026-12-11", 50, { costUsd: 1 })]
  rerender(<HistoryTokenTimeline rows={next} day={day} />)
  expect(figureText(container)).toBe("50")
  expect(screen.getByText("Since Dec 2026")).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Dec 11: 50 tokens" })).toHaveAttribute("aria-pressed", "false")
})

it("formats date labels in the app language", () => {
  setLocaleFormatContext({ appLocale: "de", displayCurrency: "auto" })
  try {
    render(<HistoryTokenTimeline rows={rows} day={day} />)
    const deDay = new Intl.DateTimeFormat("de", { month: "short", day: "numeric" })
    const deMonth = new Intl.DateTimeFormat("de", { month: "short", year: "numeric" })
    expect(screen.getByRole("button", { name: `${deDay.format(new Date(2026, 11, 11))}: 400 tokens` })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: `${deDay.format(new Date(2026, 11, 10))}: 300 tokens` })).toBeInTheDocument()
    expect(screen.getByText(`Since ${deMonth.format(new Date(2026, 11, 10))}`)).toBeInTheDocument()
  } finally {
    setLocaleFormatContext({ appLocale: "auto", displayCurrency: "auto" })
  }
})

it("floors share bar slivers and renormalizes shares to sum to one", () => {
  expect(shareBarShares([3, 1])).toEqual([0.75, 0.25])
  expect(shareBarShares([0, 0])).toEqual([0, 0])
  expect(shareBarShares([5])).toEqual([1])
  const shares = shareBarShares([10_000, 1])
  expect(shares.reduce((a, b) => a + b, 0)).toBeCloseTo(1)
  expect(shares[1]).toBeGreaterThan(0.019)
  expect(shares[1]).toBeLessThan(0.02)
})

it("says there is no data when no tokens or costs are known", () => {
  render(<HistoryTokenTimeline rows={[row("codex", "2026-12-11", 0, { costUsd: null })]} day={day} />)
  expect(screen.getByText("No usage data for this period")).toBeInTheDocument()
})

// jsdom does not lay out CSS. Model uniformly sized chart buttons using the mocked
// viewport/scroll dimensions and actual column order, including the current scroll offset.
function mockChartGeometry() {
  const original = HTMLElement.prototype.getBoundingClientRect
  vi.spyOn(HTMLElement.prototype, "getBoundingClientRect").mockImplementation(function(this: HTMLElement) {
    if (this.getAttribute("role") === "group" && this.getAttribute("aria-label")?.endsWith("activity")) {
      return new DOMRect(0, 0, this.clientWidth, 96)
    }
    const content = this.parentElement
    const chart = content?.parentElement
    if (this.dataset.bucketKey && content && chart) {
      const count = content.children.length
      const width = (chart.scrollWidth - (count - 1) * 2) / count
      const index = Array.from(content.children).indexOf(this)
      return new DOMRect(index * (width + 2) - chart.scrollLeft, 0, width, 96)
    }
    return original.call(this)
  })
}

function visibleChartBucket(chart: HTMLElement) {
  const bucket = [...chart.querySelectorAll<HTMLButtonElement>("button")].find(
    (button) => button.getBoundingClientRect().right > 0,
  )!
  return { key: bucket.dataset.bucketKey, offset: -bucket.getBoundingClientRect().left }
}

it("keeps every long-history column wide enough to reach and starts at the latest period", async () => {
  // jsdom has no layout; simulate actual scroll viewport dimensions while asserting the
  // rendered content's explicit sizing contract and the chronological keyboard stops.
  vi.spyOn(HTMLElement.prototype, "clientWidth", "get").mockReturnValue(240)
  vi.spyOn(HTMLElement.prototype, "scrollWidth", "get").mockReturnValue(1400)
  mockChartGeometry()
  const user = userEvent.setup()
  render(<HistoryTokenTimeline rows={[
    row("muse", "2023-12-11", 100),
    row("muse", "2026-12-11", 200),
  ]} day={day} />)
  const chart = screen.getByRole("group", { name: "Weekly token activity" })
  const columns = chart.querySelectorAll<HTMLButtonElement>("button")
  expect(columns.length).toBeGreaterThan(150)
  expect(chart).toHaveClass("overflow-x-auto", "max-w-full")
  expect(chart).toHaveAccessibleDescription("Scroll horizontally to see older periods.")
  expect(chart.firstElementChild).toHaveStyle({
    minWidth: `max(100%, ${columns.length * 6 + (columns.length - 1) * 2}px)`,
  })
  expect(chart.scrollLeft).toBe(1160)
  expect(columns[columns.length - 1]).toHaveAttribute("tabindex", "0")
  columns[columns.length - 1].focus()
  await user.keyboard("{Home}")
  expect(columns[0]).toHaveFocus()
  await user.keyboard("{End}")
  expect(columns[columns.length - 1]).toHaveFocus()
})

it("does not jump back to the latest period while browsing older buckets after a refresh", () => {
  vi.spyOn(HTMLElement.prototype, "clientWidth", "get").mockReturnValue(240)
  const scrollWidth = vi.spyOn(HTMLElement.prototype, "scrollWidth", "get").mockReturnValue(1400)
  mockChartGeometry()
  const data = [row("muse", "2023-12-11", 100), row("muse", "2026-12-11", 200)]
  const { rerender } = render(<HistoryTokenTimeline rows={data} day={day} />)
  const chart = screen.getByRole("group", { name: "Weekly token activity" })
  chart.scrollLeft = 120
  fireEvent.scroll(chart)
  const anchor = visibleChartBucket(chart)
  scrollWidth.mockReturnValue(1500)
  rerender(<HistoryTokenTimeline rows={[row("muse", "2023-11-11", 100), ...data]} day={day} />)
  const after = visibleChartBucket(chart)
  expect(after.key).toBe(anchor.key)
  expect(after.offset).toBeCloseTo(anchor.offset)
  expect(chart.scrollLeft).not.toBe(120)

  // Selecting another period deliberately resets to that period's newest bucket.
  fireEvent.click(screen.getByRole("button", { name: "90 Days" }))
  expect(screen.getByRole("group", { name: "Daily token activity" }).scrollLeft).toBe(1260)
})

it("follows newly added history while at the latest period but hides the hint when the chart fits", () => {
  vi.spyOn(HTMLElement.prototype, "clientWidth", "get").mockReturnValue(240)
  const scrollWidth = vi.spyOn(HTMLElement.prototype, "scrollWidth", "get").mockReturnValue(1400)
  mockChartGeometry()
  const data = [row("muse", "2023-12-11", 100), row("muse", "2026-12-11", 200)]
  const { rerender } = render(<HistoryTokenTimeline rows={data} day={day} />)
  const chart = screen.getByRole("group", { name: "Weekly token activity" })
  expect(chart.scrollLeft).toBe(1160)
  fireEvent.scroll(chart)
  scrollWidth.mockReturnValue(1500)
  rerender(<HistoryTokenTimeline rows={[row("muse", "2023-11-11", 100), ...data]} day={day} />)
  expect(chart.scrollLeft).toBe(1260)
  scrollWidth.mockReturnValue(240)
  fireEvent.click(screen.getByRole("button", { name: "30 Days" }))
  expect(screen.getByRole("group", { name: "Daily token activity" })).not.toHaveAccessibleDescription()
  expect(screen.queryByText("Scroll horizontally to see older periods.")).toBeNull()
})

it("updates overflow on panel resize without moving an older scroll position", () => {
  const clientWidth = vi.spyOn(HTMLElement.prototype, "clientWidth", "get").mockReturnValue(240)
  const scrollWidth = vi.spyOn(HTMLElement.prototype, "scrollWidth", "get").mockReturnValue(1400)
  mockChartGeometry()
  let resize = () => {}
  const disconnect = vi.fn()
  const observe = vi.fn()
  class ResizeObserverFixture {
    constructor(callback: () => void) { resize = callback }
    observe = observe
    disconnect = disconnect
  }
  vi.stubGlobal("ResizeObserver", ResizeObserverFixture)
  try {
    const { unmount } = render(<HistoryTokenTimeline rows={[
      row("muse", "2023-12-11", 100),
      row("muse", "2026-12-11", 200),
    ]} day={day} />)
    const chart = screen.getByRole("group", { name: "Weekly token activity" })
    expect(observe).toHaveBeenCalledWith(chart)
    expect(observe).toHaveBeenCalledWith(chart.firstElementChild)
    chart.scrollLeft = 120
    fireEvent.scroll(chart)
    const anchor = visibleChartBucket(chart)
    clientWidth.mockReturnValue(400)
    scrollWidth.mockReturnValue(1500)
    // Scroll clamping events can arrive before the observer; retain the old geometry.
    fireEvent.scroll(chart)
    act(() => resize())
    const after = visibleChartBucket(chart)
    expect(after.key).toBe(anchor.key)
    expect(after.offset).toBeCloseTo(anchor.offset)
    expect(chart.scrollLeft).not.toBe(120)
    chart.scrollLeft = 1100
    fireEvent.scroll(chart)
    clientWidth.mockReturnValue(450)
    act(() => resize())
    expect(chart.scrollLeft).toBe(1050)
    clientWidth.mockReturnValue(1500)
    act(() => resize())
    expect(chart.scrollLeft).toBe(0)
    expect(chart).not.toHaveAccessibleDescription()
    unmount()
    expect(disconnect).toHaveBeenCalled()
  } finally {
    vi.unstubAllGlobals()
  }
})

it.each([1_050_000, 1_099_999])("shows conservative overlap bounds and uncertain cost in the visible hero, legend and bucket (%s)", (tokens) => {
  const { container } = render(<HistoryTokenTimeline rows={[
    row("antigravity", "2026-12-11", tokens, { costUsd:0.12, source:"antigravity_legacy_overlap" }),
  ]} day={day} />)
  expect(figureText(container)).toBe("≥1M")
  expect(companionText(container)).toBe("~$0.12")
  expect(screen.getAllByRole("listitem")[0]).toHaveTextContent("≥1M~$0.12")
  expect(screen.getByRole("button", {name:"Dec 11: ≥1M tokens"})).toBeInTheDocument()
})

it("keeps a confirmed billing day distinct from event and legacy estimates", async () => {
  const user = userEvent.setup()
  const { container } = render(<HistoryTokenTimeline rows={[
    row("cursor", "2026-12-11", 100, { costUsd: 1.50, source: "cursor_billing_csv", tokenCountSaturated: true }),
    row("cursor", "2026-12-10", 200, { costUsd: 2, source: "cursor_events" }),
    row("cursor", "2026-12-09", 300, { costUsd: 3, source: "cursor_billing" }),
  ]} day={day} />)
  expect(companionText(container)).toBe("≈$6.50")
  const billed = screen.getByRole("button", { name: "Dec 11: ≥100 tokens" })
  await user.hover(billed)
  expect(screen.getByText("≥100 tokens · $1.50")).toBeInTheDocument()
  await user.click(billed)
  expect(companionText(container)).toBe("$1.50")
  await user.click(screen.getByRole("button", { name: "Dec 10: 200 tokens" }))
  expect(companionText(container)).toBe("≈$2.00")
  await user.click(screen.getByRole("button", { name: "Dec 9: 300 tokens" }))
  expect(companionText(container)).toBe("≈$3.00")
})

it("keeps a recorded zero cost visible without inventing usage tokens", () => {
  useAppPreferencesStore.setState({ totalSpendMetric: "cost" })
  const { container } = render(<HistoryTokenTimeline rows={[
    row("cursor", "2026-12-11", 0, { costUsd: 0, source: "cursor_billing_csv" }),
  ]} day={day} />)
  expect(figureText(container)).toBe("$0.00")
  expect(screen.queryByText("No usage data for this period")).toBeNull()
  expect(screen.getByRole("listitem")).toHaveTextContent("cursor")
  expect(screen.getByRole("listitem")).toHaveTextContent("$0.00")
  expect(screen.getByRole("button", { name: "Dec 11: $0.00" })).toBeInTheDocument()
})

it("scales the peak sub-dollar bar to full height and the other proportionally", () => {
  useAppPreferencesStore.setState({ totalSpendMetric: "cost" })
  render(<HistoryTokenTimeline rows={[
    row("cursor", "2026-12-11", 0, { costUsd: 0.20, source: "cursor_billing_csv" }),
    row("cursor", "2026-12-10", 0, { costUsd: 0.10, source: "cursor_billing_csv" }),
  ]} day={day} />)
  expect(screen.getByRole("button", { name: "Dec 11: $0.20" }).firstElementChild).toHaveStyle({ height: "100%" })
  expect(screen.getByRole("button", { name: "Dec 10: $0.10" }).firstElementChild).toHaveStyle({ height: "50%" })
})
