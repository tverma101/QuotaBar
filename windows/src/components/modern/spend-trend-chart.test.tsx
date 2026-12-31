import { fireEvent, render, screen } from "@testing-library/react"
import { expect, it, vi } from "vitest"
import { SpendTrendChart } from "./spend-trend-chart"
import { spendTrendBars } from "@/lib/spend-trend"
import type { UsageDailyRow } from "@/lib/usage-daily"

it("reads the pointed day in place and returns to the date range", () => {
  const rows = [
    { instanceId: "claude", dayKey: "2026-12-26", totalTokens: 3_000_000, costUsd: 5 },
    { instanceId: "claude", dayKey: "2026-12-27", totalTokens: 2_000_000, costUsd: null },
  ] as UsageDailyRow[]
  const bars = (metric: "tokens" | "cost") => spendTrendBars(rows, metric, "7 Days", new Date(2026, 11, 30, 9))
  render(<SpendTrendChart trend={{ tokens: bars("tokens"), cost: bars("cost") }} focus="tokens" />)
  const chart = screen.getByRole("img")
  vi.spyOn(chart, "getBoundingClientRect").mockReturnValue({ left: 100, width: 140 } as DOMRect)
  expect(chart).toHaveTextContent("Dec 24Today")

  fireEvent.pointerMove(chart, { clientX: 150 })
  expect(chart).toHaveTextContent(/^Dec 263M · \$5(\.00)?$/)
  fireEvent.pointerMove(chart, { clientX: 170 })
  expect(chart).toHaveTextContent(/^Dec 272M$/)
  fireEvent.pointerMove(chart, { clientX: 240 })
  expect(chart).toHaveTextContent("Dec 30No usage")

  fireEvent.pointerLeave(chart)
  expect(chart).toHaveTextContent("Dec 24Today")
  expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
})
