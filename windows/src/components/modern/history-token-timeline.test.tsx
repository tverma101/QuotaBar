import { fireEvent, render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { beforeEach, expect, it, vi } from "vitest"
import { HistoryTokenTimeline } from "./history-token-timeline"
import { shareBarShares } from "./share-bar"
import { saveTotalSpendMetric } from "@/lib/settings"
import type { UsageDailyRow } from "@/lib/usage-daily"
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

it("clears the pin when the metric switches", async () => {
  const user = userEvent.setup()
  const { container } = render(<HistoryTokenTimeline rows={rows} day={day} />)
  const dec10 = screen.getByRole("button", { name: "Dec 10: 300 tokens" })
  await user.click(dec10)
  await user.unhover(dec10)
  expect(figureText(container)).toBe("300")
  expect(dec10).toHaveAttribute("aria-pressed", "true")

  await user.click(swapButton())

  expect(figureText(container)).toBe("≥≈$3.50")
  expect(screen.getByText("Since Dec 2026")).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Dec 10: ≥$0.50 estimated" })).toHaveAttribute("aria-pressed", "false")
})

it("keeps the tokens on screen with a dash when no row recorded a cost", async () => {
  const user = userEvent.setup()
  const data = [row("muse", "2026-12-11", 100), row("codex", "2026-12-11", 50)]
  const { container } = render(<HistoryTokenTimeline rows={data} day={day} />)
  await user.click(swapButton())
  expect(figureText(container)).toBe("—")
  expect(companionText(container)).toBe("150")
})

it("clears pin and hover when rows change and keeps the tab stop on the pin", async () => {
  const user = userEvent.setup()
  const { container, rerender } = render(<HistoryTokenTimeline rows={rows} day={day} />)
  const dec10 = screen.getByRole("button", { name: "Dec 10: 300 tokens" })
  await user.click(dec10)
  await user.unhover(dec10)
  expect(figureText(container)).toBe("300")
  // The pinned column holds the roving tab stop once the mouse has left.
  expect(dec10).toHaveAttribute("tabindex", "0")

  const next = [row("muse", "2026-12-11", 50, { costUsd: 1 })]
  rerender(<HistoryTokenTimeline rows={next} day={day} />)
  expect(figureText(container)).toBe("50")
  expect(screen.getByText("Since Dec 2026")).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Dec 11: 50 tokens" })).toHaveAttribute("aria-pressed", "false")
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
