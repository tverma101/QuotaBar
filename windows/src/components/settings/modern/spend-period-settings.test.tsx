import { render, screen, waitFor } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { expect, it, vi } from "vitest"
import { SpendPeriodSettings } from "./spend-period-settings"
import { saveTotalSpendPeriods } from "@/lib/settings"
import { useUsagePresentationStore } from "@/stores/usage-presentation-store"

vi.mock("@/lib/settings", async original => ({
  ...(await original<typeof import("@/lib/settings")>()),
  saveTotalSpendPeriods: vi.fn(async () => {}),
}))

it("saves individual spend periods and rejects days outside the supported range", async () => {
  const user = userEvent.setup()
  useUsagePresentationStore.getState().reset()
  render(<SpendPeriodSettings />)
  await user.click(screen.getByRole("switch", { name: "Customize Total Spend Periods" }))
  const middle = await screen.findByRole("combobox", { name: "Middle Spend Period" })
  expect(middle).toHaveValue("7 Days")
  await user.selectOptions(middle, "Custom")
  const days = await screen.findByRole("spinbutton", { name: "Middle Spend Period Days" })
  await user.clear(days)
  await user.type(days, "91")
  await user.tab()
  expect(await screen.findByRole("alert")).toHaveTextContent("between 1 and 90")
  expect(saveTotalSpendPeriods).toHaveBeenLastCalledWith({ first: "Today", middle: "14 Days", last: "30 Days" })

  await user.clear(days)
  await user.type(days, "35{Enter}")
  const stored = { first: "Today", middle: "35 Days", last: "30 Days" } as const
  await waitFor(() => expect(useUsagePresentationStore.getState().spendPeriods).toEqual(stored))
  expect(saveTotalSpendPeriods).toHaveBeenLastCalledWith(stored)
  await user.click(screen.getByRole("switch", { name: "Customize Total Spend Periods" }))
  await waitFor(() => expect(useUsagePresentationStore.getState().spendPeriods).toBeNull())
})
