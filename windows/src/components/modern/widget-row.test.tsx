import { render, screen } from "@testing-library/react"
import { describe, expect, it } from "vitest"
import { StatCell, WidgetRow, statParts } from "@/components/modern/widget-row"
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
    // The reading and its mode word read as one headline, the word set quieter (macOS).
    expect(screen.getByText("10%")).toBeVisible()
    expect(screen.getByText("left")).toBeVisible()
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

  it("draws the macOS line meter: a knob at the reading and the reading beside the label", () => {
    const { container } = render(<WidgetRow data={meter({ label: "Weekly quota", used: 85, textValue: "15% left" })} displayMode="left" />)
    expect(screen.getByText("Weekly")).toBeVisible()
    expect(screen.getByText("15%")).toBeVisible()
    expect(screen.getByText("left")).toBeVisible()
    const knob = container.querySelector("[data-meter-knob]") as HTMLElement
    expect(knob.style.left).toContain("0.15")
    expect(screen.getByRole("meter", { name: "Weekly" })).toHaveAttribute("data-severity", "warning")
  })

  it("keeps Modern meters static (no bar sheen or sparks)", () => {
    const { container } = render(<WidgetRow data={meter()} />)
    expect(container.querySelector(".motion-bar-fill")).toBeNull()
    expect(container.querySelector(".motion-sparks")).toBeNull()
    expect(container.querySelector(".motion-bar-hot")).toBeNull()
  })

  it("splits a spend value into the strip's figure and its quieter token count", () => {
    expect(statParts({ textValue: "$4.12 · 1.2M tokens", textSecondary: null })).toEqual({ primary: "$4.12", secondary: "1.2M tokens" })
    expect(statParts({ textValue: "1,204 tokens", textSecondary: null })).toEqual({ primary: "1,204 tokens", secondary: null })
    render(<StatCell data={meter({ label: "Last 30 Days", kind: "text", bounded: false, textValue: "$142.50 · 48.6M tokens" })} />)
    expect(screen.getByText("30 Days")).toBeVisible()
    expect(screen.getByText("$142.50")).toBeVisible()
    expect(screen.getByText("48.6M tokens")).toBeVisible()
  })
})
