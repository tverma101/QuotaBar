import { render, screen } from "@testing-library/react"
import { describe, expect, it } from "vitest"
import { WidgetRow } from "@/components/modern/widget-row"
import type { WidgetData } from "@/lib/widget-data"

function meter(over: Partial<WidgetData> = {}): WidgetData {
  return {
    metricId: "p:session",
    label: "Session",
    displayName: "Test",
    kind: "progress",
    bounded: true,
    used: 90,
    limit: 100,
    resetsAt: null,
    periodDurationMs: null,
    textValue: "90% used",
    textSecondary: null,
    paceStatus: "behind",
    paceDetail: null,
    isLimitReached: false,
    ...over,
  }
}

describe("WidgetRow", () => {
  it("announces a named meter with the same remaining quota shown visually", () => {
    render(<WidgetRow compact data={meter({ textValue: "10% left" })} displayMode="left" />)
    expect(screen.getByRole("meter", { name: "Session" })).toHaveAttribute("aria-valuenow", "10")
    expect(screen.getByRole("meter", { name: "Session" })).toHaveAttribute("aria-valuetext", "10% left")
    expect(screen.getByText("10% left")).toBeVisible()
  })

  it("shows no data instead of keeping an empty chart row when every trend point is invalid", () => {
    render(<WidgetRow compact data={meter({
      label: "Usage Trend",
      kind: "barChart",
      bounded: false,
      barChartPoints: [{ label: "Today", value: Number.NaN }, { label: "Yesterday", value: -4 }],
    })} />)
    expect(screen.getByText("Usage Trend")).toBeVisible()
    expect(screen.getByText("No data")).toBeVisible()
    expect(screen.queryByRole("button", { name: /usage trend/i })).toBeNull()
  })

  it("keeps Modern meters static (no bar sheen or sparks)", () => {
    const { container } = render(<WidgetRow data={meter()} />)
    expect(container.querySelector(".motion-bar-fill")).toBeNull()
    expect(container.querySelector(".motion-sparks")).toBeNull()
    expect(container.querySelector(".motion-bar-hot")).toBeNull()
  })
})
