import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { afterEach, expect, it, vi } from "vitest"
import { WidgetGroupedList } from "@/components/modern/widget-grouped-list"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"
import type { WidgetData } from "@/lib/widget-data"

const { copy } = vi.hoisted(() => ({ copy: vi.fn() }))
vi.mock("@/lib/usage-share-card", () => ({ copyUsageShareCard: copy }))

const reading: WidgetData = {
  label: "Session", metricId: "codex::Session", displayName: "Codex", kind: "progress",
  bounded: true, used: 24, limit: 100, resetsAt: null, periodDurationMs: null,
  textValue: "76% left", textSecondary: null, paceStatus: null, paceDetail: null, isLimitReached: false,
}

afterEach(() => useAppPreferencesStore.getState().resetState())

it("copies provider usage without a temporarily revealed account name or provider message", async () => {
  copy.mockResolvedValue(undefined)
  render(<WidgetGroupedList groups={[{
    pluginId: "codex", name: "Codex", instanceLabel: "Demo Work", status: "ready",
    metrics: [
      reading,
      { ...reading, label: "Message", metricId: "codex::Message", kind: "text", bounded: false, textValue: "Signed in as test@example.invalid" },
    ],
    onDemandMetrics: [],
  }]} />)
  fireEvent.click(screen.getByRole("button", { name: "Reveal Account Name" }))
  expect(screen.getByText("Demo Work")).toBeInTheDocument()
  fireEvent.click(screen.getByRole("button", { name: "Copy Codex Screenshot" }))
  await waitFor(() => expect(screen.getByRole("status")).toHaveTextContent("Image copied"))
  expect(copy).toHaveBeenCalledWith(expect.objectContaining({
    title: "Codex", subtitle: undefined, rows: [expect.objectContaining({ label: "Session", value: "76% left" })],
  }), false)
})
