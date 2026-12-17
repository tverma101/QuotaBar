import { render, screen, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { describe, expect, it, vi } from "vitest"
import { WidgetGroupedList, groupCardRows } from "./widget-grouped-list"
import { resolveWidgetData, type WidgetData } from "@/lib/widget-data"
import type { MetricLine } from "@/lib/plugin-types"

const metric = (line: MetricLine, spendTile = false): WidgetData => ({
  ...resolveWidgetData({
    metricId: `devin::${line.label}`,
    displayName: "Devin",
    line,
    displayMode: "left",
    resetTimerDisplayMode: "relative",
  })!,
  spendTile,
})

const quota = (label: string, used: number) =>
  metric({ type: "progress", label, used, limit: 100, format: { kind: "percent" } })
const spend = (label: string, value: string) => metric({ type: "text", label, value }, true)

describe("WidgetGroupedList", () => {
  it("keeps the provider header clean and reveals On Demand rows from the bottom disclosure", async () => {
    const onFocusProvider = vi.fn()
    render(
      <WidgetGroupedList
        onFocusProvider={onFocusProvider}
        groups={[{
          pluginId: "devin",
          name: "Devin",
          plan: "Max",
          status: "ready",
          metrics: [quota("Daily quota", 42), quota("Weekly quota", 85)],
          onDemandMetrics: [
            spend("Today", "$4.12 · 1.2M tokens"),
            spend("Yesterday", "$9.87 · 3.4M tokens"),
            spend("Last 30 Days", "$142.50 · 48.6M tokens"),
          ],
        }]}
      />,
    )

    const user = userEvent.setup()
    const title = screen.getByRole("button", { name: "Devin" })
    const disclosure = screen.getByRole("button", { name: "Show more Devin metrics" })
    // Subscription quotas stay above the fold, named as on macOS.
    expect(screen.getByRole("meter", { name: "Daily" })).toHaveAttribute("aria-valuetext", "58% left")
    expect(screen.getByRole("meter", { name: "Weekly" })).toHaveAttribute("aria-valuetext", "15% left")
    // The disclosure sits at the bottom of the card, after the quota rows, not in the header.
    expect(title.closest("header")).not.toContainElement(disclosure)
    const meters = screen.getAllByRole("meter")
    expect(meters[meters.length - 1].compareDocumentPosition(disclosure) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
    expect(disclosure).toHaveTextContent("More")
    const body = document.getElementById(disclosure.getAttribute("aria-controls")!)!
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
    expect(disclosure).toHaveTextContent("Less")
    expect(disclosure).toHaveFocus()

    // Spend tiles open as one strip of stat cells: value over its token count.
    const strip = body.querySelector("[data-spend-strip]") as HTMLElement
    expect(strip).toBeVisible()
    expect(within(strip).getByText("Today")).toBeVisible()
    expect(within(strip).getByText("30 Days")).toBeVisible()
    expect(within(strip).getByText("$142.50")).toBeVisible()
    expect(within(strip).getByText("48.6M tokens")).toBeVisible()
    expect(strip.querySelectorAll("[data-metric-row='stat']")).toHaveLength(3)
    expect(onFocusProvider).toHaveBeenCalledTimes(1)
  })

  it("shows no disclosure when a provider has nothing On Demand", () => {
    render(
      <WidgetGroupedList
        groups={[{ pluginId: "devin", name: "Devin", status: "ready", metrics: [quota("Weekly quota", 85)], onDemandMetrics: [] }]}
      />,
    )
    expect(screen.queryByRole("button", { name: /Devin metrics/ })).toBeNull()
  })
})

describe("groupCardRows", () => {
  it("folds runs of two or more spend tiles into a strip and keeps a lone tile as a row", () => {
    const trend = metric({ type: "barChart", label: "Usage Trend", points: [{ label: "1/1", value: 4 }] })
    const today = spend("Today", "$1.00")
    const yesterday = spend("Yesterday", "$2.00")
    const lone = spend("Last 30 Days", "$3.00")

    const rows = groupCardRows([trend, today, yesterday], true)
    expect(rows.map((row) => row.kind)).toEqual(["metric", "spendStrip"])
    // Only a strip that directly follows the disclosure drops its top rule.
    expect(rows[1]).toMatchObject({ kind: "spendStrip", followsDisclosure: false })
    expect(groupCardRows([today, yesterday], true)[0]).toMatchObject({ kind: "spendStrip", followsDisclosure: true })

    const single = groupCardRows([quota("Weekly quota", 10), lone])
    expect(single.map((row) => row.kind)).toEqual(["metric", "metric"])
  })
})
