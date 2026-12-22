import { render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { expect, it, vi } from "vitest"
import { TotalSpendCard } from "./total-spend-card"
import type { PluginOutput } from "@/lib/plugin-types"
import { saveTotalSpendMetric } from "@/lib/settings"

vi.mock("@/lib/settings", async (original) => ({
  ...(await original<typeof import("@/lib/settings")>()),
  saveTotalSpendMetric: vi.fn(async () => {}),
}))

const today = (value: string): PluginOutput => ({
  providerId: "x", displayName: "X", iconUrl: "", lines: [{ type: "text", label: "Today", value }],
})

it("shows cost and tokens together, swaps them on click, and opens a family's accounts", async () => {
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
  expect(lines()).toEqual(["Cursor$9.00300K", "Codex$3.00700K"])

  await user.click(screen.getByRole("button", { name: "$12.00 API cost, 1M tokens. Swap Focus to Tokens" }))
  expect(saveTotalSpendMetric).toHaveBeenCalledWith("tokens")
  expect(screen.getByRole("heading", { name: "Tokens" })).toBeInTheDocument()
  expect(lines()).toEqual(["Codex700K$3.00", "Cursor300K$9.00"])

  await user.click(screen.getByRole("button", { name: /^Codex/ }))
  expect(screen.getByText("Codex — Home")).toBeInTheDocument()
  expect(screen.getByText("Codex — Work")).toBeInTheDocument()

  await user.click(screen.getByRole("button", { name: "Yesterday" }))
  expect(screen.getByText("No usage data for this period")).toBeInTheDocument()
})
