import { fireEvent, render, screen } from "@testing-library/react"
import { expect, it } from "vitest"
import { HistoryTokenTimeline } from "./history-token-timeline"
import type { UsageDailyRow } from "@/lib/usage-daily"

const row = (dayKey: string, totalTokens: number): UsageDailyRow => ({
  instanceId: "muse", displayName: "Muse Code", dayKey, totalTokens, costUsd: null,
  source: "fixture", ingestedAtMs: 0, inputTokens: null, outputTokens: null,
})

it("reports the selected bucket and steps between dates with the keyboard", () => {
  const rows = [row("2026-07-01", 1_000), row("2026-12-10", 200), row("2026-12-11", 100)]
  render(<HistoryTokenTimeline rows={rows} day={new Date(2026, 11, 11).getTime()} />)
  expect(screen.getByRole("slider", { name: "Weekly Tokens by Provider" })).toHaveAttribute("aria-valuetext", expect.stringContaining("300 tokens"))
  fireEvent.click(screen.getByRole("button", { name: "30 Days" }))
  const slider = screen.getByRole("slider", { name: "Daily Tokens by Provider" })
  expect(slider).toHaveAttribute("aria-valuetext", expect.stringContaining("100 tokens"))
  fireEvent.keyDown(slider, { key: "ArrowLeft" })
  expect(slider).toHaveAttribute("aria-valuetext", expect.stringContaining("200 tokens"))
})
