import { fireEvent, render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { expect, it, vi } from "vitest"
import { HistoryTokenTimeline } from "./history-token-timeline"
import { shareBarShares } from "./share-bar"
import type { UsageDailyRow } from "@/lib/usage-daily"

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
  return container.querySelector("span[class*='text-[28px]']")?.textContent ?? ""
}

it("defaults to All Time tokens with the Since caption, ranked legend, share bar, and cost caption", () => {
  const { container } = render(<HistoryTokenTimeline rows={rows} day={day} />)
  expect(screen.queryByRole("heading", { name: "Token Activity" })).toBeNull()
  expect(screen.getByText("TOKENS")).toBeInTheDocument()
  expect(figureText(container)).toBe("700")
  expect(screen.getAllByText("All Time")).toHaveLength(1)
  expect(screen.getByText("Since Dec 2026")).toBeInTheDocument()
  expect(screen.getByText("≥$3.50 Est.")).toBeInTheDocument()
  const legend = screen.getAllByRole("listitem").map((item) => item.textContent)
  expect(legend).toEqual(["Codex40057%", "muse30043%"])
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
  expect(legend()).toEqual(["Codex40057%", "muse30043%"])
  expect(dec11.className).toContain("bg-foreground/[0.08]")
  expect(screen.getByText("Dec 11")).toBeInTheDocument()
  expect(screen.getByText("400 tokens · $3.00 Est.")).toBeInTheDocument()
  await user.unhover(dec11)
  expect(dec11.className).not.toContain("bg-foreground/[0.08]")
  expect(screen.getByText("Since Dec 2026")).toBeInTheDocument()

  await user.click(dec10)
  expect(dec10).toHaveAttribute("aria-pressed", "true")
  expect(figureText(container)).toBe("300")
  expect(legend()).toEqual(["muse20067%", "Codex10033%"])
  expect(screen.getByText("Dec 10")).toBeInTheDocument()
  expect(screen.getByText("≥$0.50 Est.")).toBeInTheDocument()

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
  expect(screen.getAllByRole("listitem").map((item) => item.textContent)).toEqual(["muse≥2.1B100%", "Codex100<1%"])
  expect(screen.getByText("≥$1.00 Est.")).toBeInTheDocument()
})

it("shows the empty message and no columns when the range has no token data", () => {
  render(<HistoryTokenTimeline rows={[]} day={day} />)
  expect(screen.getByText("No token data for this period")).toBeInTheDocument()
  expect(screen.queryByRole("group", { name: "Daily token activity" })).toBeNull()
  expect(screen.queryByRole("button", { name: /Dec/ })).toBeNull()
  expect(screen.getByRole("button", { name: "30 Days" })).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "All Time" })).toHaveAttribute("aria-pressed", "true")
})

it("switches to Cost from the metric menu and shows money everywhere", async () => {
  const user = userEvent.setup()
  const { container } = render(<HistoryTokenTimeline rows={rows} day={day} />)

  await user.click(screen.getByRole("button", { name: "Metric: Tokens" }))
  expect(screen.getByRole("button", { name: "Tokens" })).toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "Cost" }))

  expect(screen.getByText("COST")).toBeInTheDocument()
  expect(figureText(container)).toBe("≥$3.50")
  expect(screen.getByText("Since Dec 2026")).toBeInTheDocument()
  expect(screen.getByText("700 tokens")).toBeInTheDocument()
  expect(screen.getAllByRole("listitem").map((item) => item.textContent)).toEqual([
    "Codex≥$2.0057%",
    "muse$1.5043%",
  ])
  expect(screen.getByRole("group", { name: "Daily cost activity" })).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Dec 11: $3.00" })).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Dec 10: ≥$0.50" })).toBeInTheDocument()
})

it("clears the pin when the metric switches", async () => {
  const user = userEvent.setup()
  const { container } = render(<HistoryTokenTimeline rows={rows} day={day} />)
  const dec10 = screen.getByRole("button", { name: "Dec 10: 300 tokens" })
  await user.click(dec10)
  await user.unhover(dec10)
  expect(figureText(container)).toBe("300")
  expect(dec10).toHaveAttribute("aria-pressed", "true")

  await user.click(screen.getByRole("button", { name: "Metric: Tokens" }))
  await user.click(screen.getByRole("button", { name: "Cost" }))

  expect(figureText(container)).toBe("≥$3.50")
  expect(screen.getByText("Since Dec 2026")).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Dec 10: ≥$0.50" })).toHaveAttribute("aria-pressed", "false")
})

it("shows the cost empty message when no row recorded a cost", async () => {
  const user = userEvent.setup()
  const data = [row("muse", "2026-12-11", 100), row("codex", "2026-12-11", 50)]
  render(<HistoryTokenTimeline rows={data} day={day} />)
  await user.click(screen.getByRole("button", { name: "Metric: Tokens" }))
  await user.click(screen.getByRole("button", { name: "Cost" }))
  expect(screen.getByText("No cost data for this period")).toBeInTheDocument()
  expect(screen.queryByRole("group", { name: "Daily cost activity" })).toBeNull()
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


it("shows recorded zero cost without an empty state or estimate marker", () => {
  const { container } = render(<HistoryTokenTimeline rows={[
    row("cursor", "2026-12-11", 0, { costUsd: 0, source: "cursor_billing" }),
  ]} day={day} />)
  fireEvent.click(screen.getByRole("button", { name: "Metric: Tokens" }))
  fireEvent.click(screen.getByRole("button", { name: "Cost" }))
  expect(figureText(container)).toBe("$0.00")
  expect(screen.queryByText("No cost data for this period")).toBeNull()
  expect(screen.queryByText(/Est\./)).toBeNull()
  expect(screen.getByRole("button", { name: "Dec 11: $0.00" })).toBeInTheDocument()
})

it("scales a positive sub-dollar cost peak to the full plot height", () => {
  render(<HistoryTokenTimeline rows={[
    row("cursor", "2026-12-11", 100, { costUsd: 0.2, source: "cursor_billing" }),
  ]} day={day} />)
  fireEvent.click(screen.getByRole("button", { name: "Metric: Tokens" }))
  fireEvent.click(screen.getByRole("button", { name: "Cost" }))
  expect(screen.getByRole("button", { name: "Dec 11: $0.20" }).firstElementChild).toHaveStyle({ height: "100%" })
})

it("keeps long All Time histories scrollable with non-zero column widths", () => {
  render(<HistoryTokenTimeline rows={[
    row("cursor", "2023-12-11", 100),
    row("cursor", "2026-12-11", 100),
  ]} day={day} />)
  const chart = screen.getByRole("group", { name: "Weekly token activity" })
  expect(chart).toHaveClass("overflow-x-auto")
  expect(chart).toHaveAccessibleDescription("Scroll horizontally to see older periods.")
  const columns = chart.querySelectorAll("button")
  expect(columns.length).toBeGreaterThan(150)
  expect(columns[0]).toHaveClass("min-w-[4px]")
  expect(columns[columns.length - 1]).toHaveAttribute("tabindex", "0")
})


it("scrolls a long cost-only history to the latest date when the chart first mounts", () => {
  const scrollWidth = vi.spyOn(HTMLElement.prototype, "scrollWidth", "get").mockReturnValue(1000)
  try {
    render(<HistoryTokenTimeline rows={[
      row("cursor", "2023-12-11", 0, { costUsd: 1, source: "cursor_billing" }),
      row("cursor", "2026-12-11", 0, { costUsd: 2, source: "cursor_billing" }),
    ]} day={day} />)
    expect(screen.getByText("No token data for this period")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Metric: Tokens" }))
    fireEvent.click(screen.getByRole("button", { name: "Cost" }))
    expect(screen.getByRole("group", { name: "Weekly cost activity" }).scrollLeft).toBe(1000)
  } finally {
    scrollWidth.mockRestore()
  }
})
