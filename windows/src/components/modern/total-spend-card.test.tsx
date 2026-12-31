import { useUsagePresentationStore } from "@/stores/usage-presentation-store"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"
import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { expect, it, vi } from "vitest"
import { TotalSpendCard } from "./total-spend-card"
import type { PluginOutput } from "@/lib/plugin-types"
import { saveShowProviderBreakdown, saveTotalSpendMetric, saveTotalSpendPeriods } from "@/lib/settings"

vi.mock("@/lib/settings", async (original) => ({
  ...(await original<typeof import("@/lib/settings")>()),
  saveTotalSpendMetric: vi.fn(async () => {}),
  saveTotalSpendPeriods: vi.fn(async () => {}),
  saveShowProviderBreakdown: vi.fn(async () => {}),
}))

const today = (value: string): PluginOutput => ({
  providerId: "x", displayName: "X", iconUrl: "", lines: [{ type: "text", label: "Today", value }],
})

it("shows cost and tokens together, swaps them on click, and opens a family's accounts", async () => {
  useAppPreferencesStore.setState({ totalSpendMetric: "apiSpend" })
  const user = userEvent.setup()
  render(
    <TotalSpendCard
      providers={[
        { id: "codex", displayName: "Codex — Home" },
        { id: "codex:work", displayName: "Codex — Work" },
        { id: "cursor", displayName: "Cursor" },
      ]}
      outputs={{
        codex: today("$1.00 · 600K tokens"),
        "codex:work": today("$2.00 · 100K tokens"),
        cursor: today("$9.00 · 300K tokens"),
      }}
    />,
  )
  const lines = () => screen.getAllByRole("listitem").map((item) => item.textContent)
  expect(screen.getByRole("heading", { name: "API Cost" })).toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "Show Provider Breakdown" }))
  expect(lines()).toEqual(["Cursor$9.00300K", "Codex$3.00700K"])
  expect(saveShowProviderBreakdown).toHaveBeenCalledWith(true)

  await user.click(screen.getByRole("button", { name: "$12.00 API cost, 1M tokens. Swap Focus to Tokens" }))
  expect(saveTotalSpendMetric).toHaveBeenCalledWith("tokens")
  expect(screen.getByRole("heading", { name: "Tokens" })).toBeInTheDocument()
  expect(lines()).toEqual(["Codex700K$3.00", "Cursor300K$9.00"])

  await user.click(screen.getByRole("button", { name: /^Codex/ }))
  expect(screen.getByText("Codex — Home")).toBeInTheDocument()
  expect(screen.getByText("Codex — Work")).toBeInTheDocument()

  await user.click(screen.getByRole("button", { name: "30 Days" }))
  expect(screen.getByText("No usage data for this period")).toBeInTheDocument()
})

it("starts on three periods and changes the selected one without ever repeating a period", async () => {
  useUsagePresentationStore.getState().reset()
  const user = userEvent.setup()
  render(<TotalSpendCard providers={[{ id: "codex", displayName: "Codex" }]} outputs={{ codex: today("$1.00 · 600K tokens") }} />)
  const periods = () => within(screen.getByRole("group", { name: "Period" })).getAllByRole("button").map((button) => button.textContent)
  expect(periods()).toEqual(["Today", "7 Days", "30 Days"])

  await user.click(screen.getByRole("button", { name: "7 Days" }))
  expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "7 Days. Change Period" }))
  await user.click(within(await screen.findByRole("dialog")).getByRole("button", { name: "Today" }))
  await waitFor(() => expect(periods()).toEqual(["7 Days", "Today", "30 Days"]))
  expect(saveTotalSpendPeriods).toHaveBeenLastCalledWith({ first: "7 Days", middle: "Today", last: "30 Days" })
  useUsagePresentationStore.getState().reset()
})
