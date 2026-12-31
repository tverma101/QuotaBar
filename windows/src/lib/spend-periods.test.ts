import { expect, it } from "vitest"
import { DEFAULT_CUSTOM_SPEND_PERIODS, normalizeSpendPeriods, withSpendPeriod } from "@/lib/spend-periods"

it("trades places instead of repeating a period", () => {
  expect(withSpendPeriod(DEFAULT_CUSTOM_SPEND_PERIODS, "middle", "Today")).toEqual({ first: "7 Days", middle: "Today", last: "30 Days" })
  expect(withSpendPeriod(DEFAULT_CUSTOM_SPEND_PERIODS, "middle", "14 Days").middle).toBe("14 Days")
})

it("repairs repeated periods from older settings", () => {
  expect(normalizeSpendPeriods({ first: "Today", middle: "Today", last: "30 Days" })).toEqual(DEFAULT_CUSTOM_SPEND_PERIODS)
  expect(normalizeSpendPeriods({ first: "Today", middle: "Today", last: "Today" })).toEqual(DEFAULT_CUSTOM_SPEND_PERIODS)
})
