import { render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { describe, expect, it, vi } from "vitest"
import { WidgetGroupedList } from "./widget-grouped-list"
import { resolveWidgetData } from "@/lib/widget-data"

describe("WidgetGroupedList", () => {
  it("fits the disclosure and keyboard-accessible provider navigation into the existing header", async () => {
    const onFocusProvider = vi.fn()
    const metric = (label: string, value: string) => resolveWidgetData({
      metricId: `devin:${label}`,
      displayName: "Devin",
      line: { type: "text", label, value },
      displayMode: "left",
      resetTimerDisplayMode: "relative",
    })!
    render(
      <WidgetGroupedList
        compact
        onFocusProvider={onFocusProvider}
        groups={[{
          pluginId: "devin",
          name: "Devin",
          status: "ready",
          metrics: [metric("Primary", "Always shown")],
          onDemandMetrics: [metric("Optional", "Shown on demand")],
        }]}
      />,
    )

    const user = userEvent.setup()
    const title = screen.getByRole("button", { name: "Devin" })
    const disclosure = screen.getByRole("button", { name: "Show more Devin metrics" })
    expect(title.closest("header")).toContainElement(disclosure)
    const body = document.getElementById(disclosure.getAttribute("aria-controls")!)
    expect(body).not.toBeVisible()
    await user.tab()
    expect(title).toHaveFocus()
    await user.keyboard("{Enter}")
    expect(onFocusProvider).toHaveBeenCalledExactlyOnceWith("devin")

    await user.tab()
    expect(disclosure).toHaveFocus()
    await user.keyboard("{Enter}")
    expect(disclosure).toHaveAttribute("aria-expanded", "true")
    expect(disclosure).toHaveAccessibleName("Show fewer Devin metrics")
    expect(disclosure).toHaveFocus()
    expect(screen.getByText("Shown on demand")).toBeVisible()
    expect(onFocusProvider).toHaveBeenCalledTimes(1)
  })
})
