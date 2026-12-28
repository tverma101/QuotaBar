import { fireEvent, render, screen } from "@testing-library/react"
import { describe, expect, it, vi } from "vitest"
import { WidgetRow } from "@/components/modern/widget-row"
import type { WidgetData } from "@/lib/widget-data"
import { useUsagePresentationStore } from "@/stores/usage-presentation-store"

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
  it("keeps Modern meters static (no bar sheen or sparks)", () => {
    const { container } = render(<WidgetRow data={meter()} />)
    expect(container.querySelector(".motion-bar-fill")).toBeNull()
    expect(container.querySelector(".motion-sparks")).toBeNull()
    expect(container.querySelector(".motion-bar-hot")).toBeNull()
  })

  it("shows healthy pacing only when switched on and makes the reset format actionable", () => {
    const now = new Date("2026-12-28T12:00:00Z").getTime()
    const data = meter({
      used: 30, format: "percent", resetsAt: "2026-12-28T13:00:00Z", periodDurationMs: 7_200_000,
      textSecondary: "Resets in 1h",
    })
    const onToggleResetTime = vi.fn()
    useUsagePresentationStore.setState({ alwaysShowPacing: true })
    try {
      render(<WidgetRow data={data} nowMs={now} onToggleResetTime={onToggleResetTime} />)
      expect(screen.getByText("~40% left at reset")).toBeInTheDocument()
      fireEvent.click(screen.getByRole("button", { name: /switch reset time format/i }))
      expect(onToggleResetTime).toHaveBeenCalledOnce()
    } finally {
      useUsagePresentationStore.getState().reset()
    }
  })
})
